# goim-all 在 Ubuntu 24.04 上的完整部署手册

> 适用系统：Ubuntu Server 24.04.x LTS（noble），单机 Docker Compose 部署。
> 目标：照着本文从上到下执行，第一次就能把 goim-all 全栈跑起来。
> 部署工程位于 `goim-deploy/`，其余子项目（`goim`、`goim-business`、`goim-web-chat`、`goim-sdk-js`、`goim-sdk-core`）必须与它保持**同级目录**。
> 本文是唯一的操作正文（通用步骤 + 占位符）；某次实机的实测数据、已知缺陷与环境差异见 `OPERATIONS-192.168.241.132.md`，两份文档不重复描述同一步骤。

---

## 0. 先读这一段：路径与占位符约定

本文所有命令都基于以下约定，请先按你的实际情况替换：

| 占位符 | 含义 | 示例 |
|---|---|---|
| `<你的域名>` | 聊天站点主域（API / WS / 前端） | `chat.example.com` |
| `<文件域名>` | 对象存储子域（预签名 URL 的 Host） | `files.example.com` |
| `<VM_IP>` | 虚拟机 IP（桥接模式下是局域网 IP） | `192.168.1.50` |
| `<你的邮箱>` | 申请证书用的邮箱 | `you@example.com` |

代码统一放在 `/opt/goim-all`，最终目录必须是：

```
/opt/goim-all/
├── goim/
├── goim-business/
├── goim-sdk-core/
├── goim-sdk-js/
├── goim-web-chat/
└── goim-deploy/          # 所有命令都在这里执行
```

> **为什么强调同级目录**：三个 Dockerfile 的构建上下文都是 `..`（即 `/opt/goim-all`）；
> `web/Dockerfile` 里 `vite.config.ts` 通过 `../goim-sdk-js/src/index.ts` 引用 SDK，
> 少一个目录或目录层级不对，镜像一定构建失败。

以下命令默认用普通用户（如 `ubuntu`）执行，需要 root 的地方已写 `sudo`。
登录后先 `cd /opt/goim-all/goim-deploy`，后文不再重复。

---

## 1. 动手前自检

### 1.1 一条命令看全

```bash
echo "=== CPU ==="; nproc
echo "=== 内存 ==="; free -h
echo "=== 磁盘 ==="; df -h /
echo "=== 磁盘布局 ==="; lsblk -o NAME,SIZE,TYPE,MOUNTPOINT
echo "=== 内核 ==="; uname -r
echo "=== 系统 ==="; . /etc/os-release && echo "$PRETTY_NAME"
echo "=== Swap ==="; swapon --show
echo "=== Docker ==="; docker --version 2>/dev/null || echo "docker 未安装"
echo "=== Compose ==="; docker compose version 2>/dev/null || echo "compose 插件缺失"
echo "=== 80/443 占用 ==="; sudo ss -lntp | grep -E ':(80|443)\s' || echo "80/443 空闲"
```

### 1.2 最低规格与不达标的后果

| 项目 | 最低 | 建议 | 不达标会怎样 |
|---|---|---|---|
| CPU | 4 vCPU | 6 vCPU | 12 个 goim 进程 + 6 个中间件抢核，`im-api` 延迟升高、WS 建连慢；构建镜像时更明显 |
| 内存 | **8 GB** | 12 GB | compose 的 `mem_limit` 合计约 7 GB，4 GB 必 OOM Kill；Go 编译单个包峰值可达 1–2 GB |
| 磁盘 | 70 GB SSD | 120 GB | 基础镜像（3 个 golang 镜像各约 700 MB）+ 构建缓存 + Kafka 72h 日志 + Mongo + RustFS + 备份，50 GB 很快满；磁盘满会导致 MySQL/Mongo 崩溃、构建失败 |
| Swap | 2 GB | 4–8 GB | 没有 swap，内存峰值时内核直接杀进程（通常先杀 Kafka/Mongo），表现为容器反复重启 |
| 内核 | ≥ 5.15 | 24.04 自带 6.8 | 过老内核 cgroup v2、`vm.max_map_count` 行为不一致，Kafka/Mongo 可能起不来 |

> 24.04 默认内核 6.8，满足要求。只要 CPU/内存/磁盘达标即可继续。

### 1.3 端口占用

只允许 Nginx 占用宿主机的 **80、443**。如果 `ss -lntp` 显示被 `apache2`、`nginx`、`caddy` 等占用，先停掉：

```bash
sudo systemctl stop apache2 2>/dev/null || true
sudo systemctl disable apache2 2>/dev/null || true
```

---

## 2. 系统准备

### 2.1 apt 换国内源（可选，但强烈建议）

Ubuntu 24.04 的源文件是 deb822 格式 `/etc/apt/sources.list.d/ubuntu.sources`。先备份再替换为阿里云：

```bash
sudo cp /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/ubuntu.sources.bak.$(date +%F)
sudo sed -i \
  -e 's|http://archive.ubuntu.com/ubuntu/|https://mirrors.aliyun.com/ubuntu/|g' \
  -e 's|http://security.ubuntu.com/ubuntu/|https://mirrors.aliyun.com/ubuntu/|g' \
  -e 's|http://cn.archive.ubuntu.com/ubuntu/|https://mirrors.aliyun.com/ubuntu/|g' \
  /etc/apt/sources.list.d/ubuntu.sources
sudo apt-get update
sudo apt-get -y upgrade
```

想用清华源就把上面的 `mirrors.aliyun.com` 换成 `mirrors.tuna.tsinghua.edu.cn`。

### 2.2 基础工具

```bash
sudo apt-get install -y \
  ca-certificates curl gnupg lsb-release \
  git make tar unzip openssl rsync \
  vim htop jq net-tools dnsutils
```

说明：`init-env.sh` 优先用 `openssl rand` 生成密钥；`deploy.sh` / 排查命令会用到 `curl`、`jq`、`dig`。

### 2.3 时区与时间同步

时间不准会直接导致 RustFS 预签名 URL 报 `SignatureDoesNotMatch`（签名带时间戳）。

```bash
sudo timedatectl set-timezone Asia/Shanghai
sudo timedatectl set-ntp true
timedatectl status
```

确认输出里 `System clock synchronized: yes`。

### 2.4 防火墙与端口规划

**必须对公网开放：**

| 端口 | 用途 |
|---|---|
| 22/tcp | SSH（建议限制来源 IP） |
| 80/tcp | HTTP，仅用于 301 跳转 HTTPS |
| 443/tcp | HTTPS / WSS / 预签名文件下载 |

**绝对不能对公网开放**（compose 里本来就没有映射，不要额外加 `ports`）：

| 端口 | 服务 |
|---|---|
| 2379/2380 | Etcd |
| 9092/9093 | Kafka |
| 27017 | MongoDB |
| 3306 | MySQL |
| 6379 | Redis |
| 9000/9001 | RustFS API / 控制台（控制台只绑 `127.0.0.1:9001`） |
| 18010–18070 | 7 个 goim RPC |
| 11010–11050 / 28010–28070 | Prometheus 指标 |
| 18880 / 50001 / 18180 / 18181 | im-api / WS 网关 / business-api / business 探针 |
| 16686 / 4317 | Jaeger UI / OTLP（仅在 `docker-compose.ops.yml` 里绑 `127.0.0.1`，主文件不发布） |

启用 ufw：

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw --force enable
sudo ufw status verbose
```

**容器回访宿主 80/443 必须额外放行**：`third-rpc`、`business-api` 通过
`extra_hosts: <文件域名>:host-gateway` 反查 `https://<文件域名>`（走宿主机 Nginx）。
默认 `deny incoming` 会把这些来自 `172.28.0.0/16` 的包静默丢弃，表现为上传 `complete` 接口 60 s 后 504、日志报 `s3: HeadObject ... context canceled`（见 10.3）：

```bash
sudo ufw allow from 172.28.0.0/16 to any port 80  proto tcp comment 'goim containers -> nginx 80'
sudo ufw allow from 172.28.0.0/16 to any port 443 proto tcp comment 'goim containers -> nginx 443'
```

> 若改过 compose 的网络子网，这里的网段要同步修改。重装系统后这两条规则需要重新添加。

> **重要**：Docker 发布端口时会直接写 iptables，**绕过 ufw**。所以不要指望 ufw 保护中间件——
> 真正的保护是 compose 里只映射了 `80/443`（以及只绑回环的 `9001`）。
> 如果这台 VM 没有公网 IP、只在局域网测试，ufw 可以不开。

### 2.5 SSH 隧道看 RustFS 控制台（可选）

RustFS 控制台只监听 `127.0.0.1:9001`，需要时从你的电脑建立隧道：

```bash
ssh -L 9001:127.0.0.1:9001 ubuntu@<VM_IP>
# 然后浏览器打开 http://127.0.0.1:9001
```

---

## 3. Docker 核对与补齐（不重装）

Docker 已经装好，这一节只做**检查 → 缺什么补什么**。

### 3.1 版本与运行状态

```bash
docker --version
docker compose version
docker info --format 'server={{.ServerVersion}} cgroup={{.CgroupVersion}} root={{.DockerRootDir}} driver={{.Driver}}'
systemctl is-active docker
```

判定标准：

| 检查项 | 合格标准 | 不合格怎么办 |
|---|---|---|
| Docker Engine | ≥ 24.0，`systemctl is-active docker` 为 `active` | `sudo systemctl enable --now docker` |
| Compose | 有 `docker compose version` 输出（v2.x） | 见 3.3 |
| cgroup | `cgroup=2` | 24.04 默认就是 v2，一般无需处理 |
| Docker 程序路径 | `which docker` 是 `/usr/bin/docker` | 若是 `/snap/bin/docker`，见 3.2 |

### 3.2 如果是 snap 版 Docker

```bash
which docker
```

输出 `/snap/bin/docker` 时，snap 版对 bind mount 路径有限制，容易和 `./data` 挂载冲突。建议换成 apt 版（这是唯一需要"重装"的例外）：

```bash
sudo snap remove docker
# 然后按官方 apt 源安装（命令见 3.3 的"补装"部分，把 docker-compose-plugin 一起装上）
```

### 3.3 补 compose 插件

```bash
docker compose version >/dev/null 2>&1 || sudo apt-get install -y docker-compose-plugin
```

若 apt 提示找不到 `docker-compose-plugin`，说明当前 apt 源里没有 Docker 官方仓库。只**添加源并安装插件**，不会重装引擎：

```bash
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update
sudo apt-get install -y docker-compose-plugin
```

### 3.4 docker 组权限

```bash
id -nG
```

输出里没有 `docker` 就执行：

```bash
sudo groupadd docker 2>/dev/null || true
sudo usermod -aG docker $USER
newgrp docker          # 当前终端立即生效；之后重新登录也会生效
docker ps               # 不需要 sudo 即为成功
```

### 3.5 daemon.json：日志轮转 + 镜像加速 + data-root

先看现状：

```bash
sudo cat /etc/docker/daemon.json 2>/dev/null || echo "无 daemon.json"
docker info --format 'data-root={{.DockerRootDir}}'
```

- **data-root**：默认 `/var/lib/docker`。如果根分区 ≥ 70 GB，保持默认即可，不要乱改（改 data-root 等于换一个空仓库，已有镜像/容器会"消失"）。
- 只有挂载了独立数据盘（如 `/data`）时，才需要迁移，步骤见本节末尾。

**合并写入配置**（保留你已有的其他键，不会覆盖）：

```bash
sudo mkdir -p /etc/docker
sudo cp /etc/docker/daemon.json /etc/docker/daemon.json.bak.$(date +%s) 2>/dev/null || true

sudo python3 - <<'PY'
import json, os
p = "/etc/docker/daemon.json"
cfg = {}
if os.path.exists(p):
    try:
        cfg = json.load(open(p))
    except Exception:
        cfg = {}
cfg.setdefault("log-driver", "json-file")
cfg.setdefault("log-opts", {"max-size": "10m", "max-file": "3"})
# 国内加速地址，按需增删；失效的镜像站会在 pull 时自动回退到下一个
cfg.setdefault("registry-mirrors", [
    "https://docker.m.daocloud.io",
    "https://docker.1ms.run",
    "https://dockerproxy.net",
])
json.dump(cfg, open(p, "w"), indent=2, ensure_ascii=False)
print(open(p).read())
PY

sudo systemctl daemon-reload
sudo systemctl restart docker
```

验证：

```bash
docker info | grep -A5 "Registry Mirrors"
docker pull alpine:3.20
```

> 镜像站地址会随时间失效。如果 `docker pull` 卡住或报 `toomanyrequests`，换一个镜像站，
> 或者给 Docker 配置 HTTP 代理（`/etc/systemd/system/docker.service.d/proxy.conf`），不要死磕同一个地址。
> compose 里每个服务已单独配置 `json-file 10m×3` 日志轮转，daemon 层再配一份作为兜底。

### 3.6 迁移 data-root（仅当有独立数据盘）

以数据盘挂载在 `/data` 为例：

```bash
sudo systemctl stop docker
sudo mkdir -p /data/docker
sudo rsync -aHAX /var/lib/docker/ /data/docker/
# 在 /etc/docker/daemon.json 中加 "data-root": "/data/docker"
sudo python3 - <<'PY'
import json
p="/etc/docker/daemon.json"; cfg=json.load(open(p)); cfg["data-root"]="/data/docker"
json.dump(cfg, open(p,"w"), indent=2)
PY
sudo systemctl start docker
docker info --format '{{.DockerRootDir}}'
```

---

## 4. 内核与主机调优

工程自带的 `scripts/host-tuning.sh` 会写入 `vm.max_map_count`、`fs.file-max`、TCP 参数和 nofile 限制。

### 4.1 直接执行（附带 2G swap）

```bash
sudo bash scripts/host-tuning.sh --swap
```

### 4.2 想要 4G swap 就手动做

脚本里的 swap 固定 2G。如果内存只有 8G，建议 4G：

```bash
# 如果脚本已经创建了 2G 的 /swapfile，先关掉再重建
sudo swapoff /swapfile 2>/dev/null || true
sudo rm -f /swapfile

sudo fallocate -l 4G /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count=4096
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

降低 swap 使用倾向（内存够时优先用内存，避免频繁换页拖慢 Kafka/Mongo）：

```bash
echo 'vm.swappiness = 10' | sudo tee /etc/sysctl.d/99-goim-swap.conf
sudo sysctl --system
```

### 4.3 验证

```bash
sysctl vm.max_map_count fs.file-max net.core.somaxconn net.ipv4.tcp_max_syn_backlog
swapon --show
ulimit -n
```

- `vm.max_map_count` 必须是 `262144`（MongoDB、Kafka 都依赖；不设置 Mongo 会启动失败）。
- `ulimit -n` 需要在**新登录的 shell** 里看才是 65535；当前终端可能还是旧值，重新登录即可。

> `scripts/deploy.sh` 会检查 `ulimit -n`，低于 65535 只提示不阻断；生产环境请确保生效。

---

## 5. 代码上传

### 5.1 为什么不用 git clone

`goim-all` 根目录本身**不是 git 仓库**，各子项目才是独立仓库，且构建需要 `goim-sdk-js`、`goim-sdk-core` 源码保持同级。最省事、最不容易出错的方式是 **打包 + scp**。

### 5.2 在 Windows 本机打包并上传

Windows 10/11 自带 `tar.exe`（bsdtar），支持 `--exclude`。打开 PowerShell：

```powershell
cd C:\Users\Administrator\Desktop

tar --exclude=goim-all/goim-web-chat/node_modules `
    --exclude=goim-all/goim-sdk-js/node_modules `
    --exclude=goim-all/goim/bin `
    --exclude=goim-all/goim-business/bin `
    --exclude=goim-all/goim-sdk-core/dist `
    --exclude=goim-all/goim-sdk-js/dist `
    --exclude=goim-all/goim-web-chat/dist `
    --exclude=goim-all/goim-deploy/data `
    --exclude=goim-all/goim-deploy/backups `
    --exclude=goim-all/goim-deploy/nginx/certs `
    --exclude=goim-all/goim/.idea `
    --exclude=goim-all/goim-web-chat/.trae-html-share-packages `
    -czf goim-all.tar.gz goim-all

scp goim-all.tar.gz ubuntu@<VM_IP>:/tmp/
```

排除项说明：

| 排除目录 | 原因 |
|---|---|
| `*/node_modules` | 镜像内会 `npm ci` 重新安装，上传只会拖慢几十倍 |
| `goim/bin`、`goim-business/bin` | Windows 编译的 `.exe`，Linux 镜像里会在容器内重新编译 |
| `*/dist` | 前端产物、wasm 产物都在镜像构建阶段重新生成 |
| `goim-deploy/data`、`backups` | 运行时数据，首次部署不需要 |
| `goim-deploy/nginx/certs` | 证书单独上传（见第 7 节），避免打进压缩包 |
| `.idea`、`.trae-*` | IDE / 临时分享包，与构建无关 |

> 如果你在 Linux/macOS 或 Git Bash 下，也可以用 rsync：
>
> ```bash
> rsync -avz \
>   --exclude 'goim-web-chat/node_modules' --exclude 'goim-sdk-js/node_modules' \
>   --exclude 'goim/bin' --exclude 'goim-business/bin' \
>   --exclude '*/dist' --exclude 'goim-deploy/data' \
>   --exclude 'goim-deploy/backups' --exclude 'goim-deploy/nginx/certs' \
>   ./ ubuntu@<VM_IP>:/opt/goim-all/
> ```

### 5.3 在 VM 上解压

```bash
sudo mkdir -p /opt/goim-all
sudo tar -C /opt -xzf /tmp/goim-all.tar.gz
sudo chown -R $USER:$USER /opt/goim-all
cd /opt/goim-all/goim-deploy
ls -la
```

确认能看到 `docker-compose.yml`、`.env.example`、`scripts/`、`goim/`、`business/`、`web/`、`nginx/`，以及上一级目录里的 5 个子项目：

```bash
ls /opt/goim-all
# 期望：goim  goim-business  goim-deploy  goim-sdk-core  goim-sdk-js  goim-web-chat
```

---

## 6. 配置与密钥

### 6.1 生成 .env

```bash
cd /opt/goim-all/goim-deploy
bash scripts/init-env.sh
```

它做了什么：

1. 复制 `.env.example` 为 `.env`；
2. 把所有 `CHANGE_ME_*` 值替换成 `openssl rand -hex 24` 生成的随机串；
3. `chmod 600 .env`（只有属主可读）。

如果 `.env` 已存在，脚本会拒绝执行；确实要重新生成时加 `--force`（**会重置所有密码，已部署的数据将无法连接**）。

### 6.2 必须手改的 4 个值

```bash
vim .env
```

```dotenv
CHAT_DOMAIN=<你的域名>
FILES_HOST=<文件域名>
CHAT_ORIGIN=https://<你的域名>
FILES_ORIGIN=https://<文件域名>
```

规则：

- `CHAT_ORIGIN` 必须等于 `https://` + `CHAT_DOMAIN`，`FILES_ORIGIN` 必须等于 `https://` + `FILES_HOST`；
- **不要以 `/` 结尾**；
- 预签名 URL 的签名用的就是 `FILES_ORIGIN` 这个 Host，写错一个字母就会出现上传 403。

### 6.3 .env 全部变量含义

| 变量 | 作用 | 是否手改 |
|---|---|---|
| `CHAT_DOMAIN` | 聊天站点域名，Nginx 的 `server_name` | **必改** |
| `FILES_HOST` | 对象存储子域，预签名 URL 的 Host | **必改** |
| `CHAT_ORIGIN` | 完整站点 origin，business 生成 IM 回调/WS 地址用 | **必改** |
| `FILES_ORIGIN` | 完整文件域 origin，即 S3 `endpoint`/`public_endpoint` | **必改** |
| `DATA_DIR` | 中间件数据目录（默认 `./data`），绑定挂载到宿主机 | 一般不改 |
| `BACKUP_ROOT` | 备份输出目录（默认 `./backups`） | 可选 |
| `BACKUP_RETENTION_DAYS` | 备份保留天数（默认 14） | 可选 |
| `MYSQL_ROOT_PASSWORD` | MySQL root 密码（仅内部使用） | 自动生成 |
| `MYSQL_DATABASE` | business 库名，默认 `goim_business` | 一般不改 |
| `MYSQL_USER` / `MYSQL_PASSWORD` | business 连接 MySQL 的账号 | 自动生成 |
| `REDIS_PASSWORD` | Redis 密码，goim 与 business 共用 | 自动生成 |
| `MONGO_USER` / `MONGO_PASSWORD` | Mongo 账号（同时是 root） | 自动生成 |
| `RUSTFS_ACCESS_KEY` / `RUSTFS_SECRET_KEY` | RustFS 账号，同时作为 S3 AccessKey/SecretKey 给 goim 与 business | 自动生成 |
| `RUSTFS_BUCKET_IM` | goim third.rpc 的 bucket（默认 `goim-files`） | 一般不改 |
| `RUSTFS_BUCKET_BIZ` | business 文件能力的 bucket（默认 `goim-business`） | 一般不改 |
| `JWT_ACCESS_SECRET` | goim auth.rpc 签发、msggateway 校验的 JWT 密钥 | 自动生成 |
| `ADMIN_SECRET` | auth.rpc 与 business 之间的管理员共享密钥，**两边必须一致** | 自动生成 |
| `BIZ_JWT_SECRET` | business 自己签发的登录 JWT（≥16 字符） | 自动生成 |
| `IM_ADMIN_USER_ID` | business 调 im-api 时用的 IM 管理员账号 ID（默认 `imAdmin`） | 保持默认或记住它 |
| `OTEL_ENDPOINT` | span 上报地址，OTLP/gRPC，默认 `jaeger:4317`（容器网络内） | 一般不改 |
| `OTEL_SAMPLER_ENTRY` | im-api 采样率，默认 `0.1`；决定整条链路的采样量 | 压测/排障时临时调 `1.0` |
| `OTEL_SAMPLER_GATEWAY` | im-msggateway 采样率，默认 `0.05`（WS 消息量最大） | 一般不改 |
| `OTEL_SAMPLER_RPC` | msg.rpc 等 RPC 采样率，默认 `1.0`（`ParentBased` 实际跟随上游） | 一般不改 |
| `JAEGER_MEMORY_MAX_TRACES` | Jaeger 内存存储最多保留的 trace 条数，默认 `5000` | 内存紧张时调小 |
| `BACKUP_RCLONE_REMOTE` | 可选，配置后备份会额外上传异地 | 可选 |

> **密码只能用字母数字**：`MONGO_URI` 和 MySQL DSN 是字符串直接拼接，带 `@ : / ? #` 等字符需要 URL 编码，容易踩坑。`init-env.sh` 生成的是纯十六进制，天然安全。

### 6.4 自检

```bash
grep -E '^(CHAT_DOMAIN|FILES_HOST|CHAT_ORIGIN|FILES_ORIGIN)=' .env
grep -c 'CHANGE_ME_' .env || true     # 期望 0
```

`deploy.sh` 也会检查这两项，有残留会直接退出。

---

## 7. 域名与证书

### 7.1 DNS 解析

在你的域名服务商添加两条 A 记录：

| 主机记录 | 类型 | 值 |
|---|---|---|
| `<你的域名>` | A | `<VM_IP>` |
| `<文件域名>` | A | `<VM_IP>` |

在 VM 上验证：

```bash
dig +short <你的域名>
dig +short <文件域名>
# 两条都应返回 <VM_IP>
```

> 本机模拟时，A 记录可以指向 VM 的**局域网 IP**（如 `192.168.1.50`）。
> 只要 Windows 宿主机也用同一个 DNS，浏览器就能访问到 VM。
> 证书走 DNS-01 校验（见 7.2），不需要公网可达，所以这种方式完全可行。

### 7.2 申请证书（推荐 acme.sh + DNS-01）

优点：不需要 80 端口被公网访问，续期也不中断服务，特别适合 VM/内网模拟。

以阿里云 DNS 为例（其他厂商把 `dns_ali` 换成 `dns_dp`/`dns_cf` 等，并换成对应 API 变量）：

```bash
curl https://get.acme.sh | sh -s email=<你的邮箱>
source ~/.bashrc

export Ali_Key="你的AccessKeyId"
export Ali_Secret="你的AccessKeySecret"

# 一张证书同时包含主域和文件子域（SAN）
~/.acme.sh/acme.sh --issue --dns dns_ali \
  -d <你的域名> -d <文件域名>

mkdir -p /opt/goim-all/goim-deploy/nginx/certs
~/.acme.sh/acme.sh --install-cert -d <你的域名> -d <文件域名> \
  --key-file       /opt/goim-all/goim-deploy/nginx/certs/privkey.pem \
  --fullchain-file /opt/goim-all/goim-deploy/nginx/certs/fullchain.pem \
  --ca-file        /opt/goim-all/goim-deploy/nginx/certs/ca.crt \
  --reloadcmd      "cd /opt/goim-all/goim-deploy && docker compose exec nginx nginx -s reload 2>/dev/null || true"
```

`acme.sh` 会自动写入 crontab 定期续期，并用 `--reloadcmd` 让 Nginx 重载新证书，无需手工干预。

### 7.3 备选：Let's Encrypt + certbot（需 80 端口可达）

必须在**首次部署前**做，因为此时 80 端口还空着：

```bash
sudo apt-get install -y certbot

sudo certbot certonly --standalone \
  -d <你的域名> -d <文件域名> \
  --agree-tos -m <你的邮箱> --non-interactive

sudo cp /etc/letsencrypt/live/<你的域名>/fullchain.pem /opt/goim-all/goim-deploy/nginx/certs/
sudo cp /etc/letsencrypt/live/<你的域名>/privkey.pem   /opt/goim-all/goim-deploy/nginx/certs/
sudo cp /etc/letsencrypt/live/<你的域名>/chain.pem     /opt/goim-all/goim-deploy/nginx/certs/ca.crt
sudo chown $USER:$USER /opt/goim-all/goim-deploy/nginx/certs/*.pem /opt/goim-all/goim-deploy/nginx/certs/ca.crt
```

续期时 Nginx 占着 80 端口，需要短暂停启：

```bash
sudo certbot renew --pre-hook "cd /opt/goim-all/goim-deploy && docker compose stop nginx" \
                   --post-hook "cd /opt/goim-all/goim-deploy && docker compose start nginx"
```

写入 root 的 crontab 即可自动续期。

### 7.4 自签证书（仅内网验证）

没有域名时可以自签，但浏览器和容器必须信任同一张 CA。在 `nginx/certs/` 下执行：

```bash
cd /opt/goim-all/goim-deploy/nginx/certs

# 1) 自建 CA（ca.key 是私钥，勿外传、勿入库）
openssl genrsa -out ca.key 4096
openssl req -x509 -new -nodes -key ca.key -sha256 -days 3650 \
  -subj "/C=CN/O=Goim Local/CN=goim-local-ca" -out ca.crt

# 2) 服务器证书：SAN 必须覆盖两个域名和常用 IP，否则 WSS/预签名会因主机名不匹配被拒
cat > san.cnf <<'CNF'
[req]
distinguished_name=dn
req_extensions=v3_req
prompt=no
[dn]
CN=<你的域名>
[v3_req]
subjectAltName=@alt
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
basicConstraints=CA:FALSE
[alt]
DNS.1=<你的域名>
DNS.2=<文件域名>
DNS.3=localhost
IP.1=<VM_IP>
IP.2=127.0.0.1
CNF

openssl genrsa -out privkey.pem 2048
openssl req -new -key privkey.pem -out server.csr -config san.cnf
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out server.crt -days 825 -sha256 -extfile san.cnf -extensions v3_req
cat server.crt ca.crt > fullchain.pem

chmod 644 ca.crt fullchain.pem server.crt
chmod 600 privkey.pem ca.key
rm -f server.csr san.cnf ca.srl
```

- `third-rpc` / `business-api` 通过 `SSL_CERT_FILE=/etc/ssl/certs/goim-local-ca.crt` 信任 `ca.crt`，容器内访问 `https://<文件域名>` 才不会报 `x509`；
- 客户端必须导入同一张 `ca.crt`，否则浏览器报警告、`wss://` 可能被直接拒绝：
  - Windows：`certutil -addstore -f Root ca.crt`（管理员）
  - Linux：`sudo cp ca.crt /usr/local/share/ca-certificates/goim-local-ca.crt && sudo update-ca-certificates`
- 命令行自测可用 `--cacert nginx/certs/ca.crt` 或 `-k`（仅测试）。

正式环境请使用 7.2 或 7.3 的真实证书，并把对应根证书放入 `ca.crt`（或移除 compose 中的 `SSL_CERT_FILE` 挂载）。

> Windows 的 `curl.exe` 对自签 CA 会因缺少 CRL 报 `CRYPT_E_NO_REVOCATION_CHECK`，加 `--ssl-no-revoke` 即可，不代表证书装错。

### 7.5 证书文件要求

Nginx 容器固定读取：

```
goim-deploy/nginx/certs/fullchain.pem
goim-deploy/nginx/certs/privkey.pem
```

`third-rpc` / `business-api` 还固定读取 `nginx/certs/ca.crt`。文件名不能变，权限建议 `644`（容器内以非 root 读取）：

```bash
ls -l nginx/certs/
```

---

## 8. 首次构建与启动

### 8.1 预拉构建用基础镜像

构建阶段需要从 Docker Hub 拉这些镜像（中间件由 `deploy.sh` 自动拉）。先手动拉一遍，失败能早发现：

```bash
docker pull golang:1.25-alpine     # goim 12 个进程
docker pull golang:1.24-alpine     # business
docker pull golang:1.26-alpine     # sdk-core wasm
docker pull node:22-alpine         # 前端
docker pull nginx:1.27-alpine      # 静态站点
docker pull alpine:3.20            # 运行镜像
```

### 8.2 一键部署

```bash
cd /opt/goim-all/goim-deploy
bash scripts/deploy.sh
```

它会按顺序做：

1. 检查 `.env`、`CHANGE_ME_`、证书、`ulimit`；
2. `docker compose pull` 拉 6 个中间件；
3. `docker compose build` 构建 3 个镜像（goim / business / web）；
4. `docker compose up -d` 启动全部 24 个服务；
5. 依次等待 `etcd redis mysql mongo kafka rustfs` 和 `im-api msggateway business-api nginx` 健康。

首次构建大约需要 10–30 分钟（取决于网络与 CPU），其中：

- goim 镜像会一次编译 12 个二进制；
- web 镜像会先交叉编译 Go wasm，再 `npm ci` + `vite build`。

### 8.3 构建失败最常见的原因

| 报错关键词 | 原因 | 处理 |
|---|---|---|
| `go mod download` 超时 / `dial tcp ... proxy.golang.org` | 容器内拉不到 Go 模块 | 三个 Dockerfile 已内置 `ENV GOPROXY=https://goproxy.cn,direct` 与 `GOSUMDB=off`；仍失败时检查宿主机到 goproxy.cn 的网络 |
| `npm ci` 卡住 / `ETIMEDOUT registry.npmjs.org` | npm 源慢 | `web/Dockerfile` 已内置 `npm config set registry https://registry.npmmirror.com`；仍失败时检查镜像加速 |
| `failed to solve: golang:1.26-alpine: not found` | 镜像没拉到 | 先 `docker pull golang:1.26-alpine`；仍失败就检查 3.5 的镜像加速 |
| `no space left on device` | 磁盘不足 | `docker system df` 查看占用，清理后重试；确保磁盘 ≥ 70G |

> `GOPROXY` / `GOSUMDB` / npm registry 只影响构建阶段，不改变运行逻辑。

### 8.4 看健康状态

```bash
docker compose ps
```

期望结果：

| 类型 | 服务 | 状态 |
|---|---|---|
| 中间件 | etcd / redis / mysql / mongo / kafka / rustfs | `Up (healthy)` |
| 一次性任务 | kafka-init、rustfs-init、business-migrate | `Exited (0)` —— **正常**，不要当成故障 |
| 应用 | 12 个 goim 进程、business-api、business-cron | `Up (healthy)`（business-cron 无探针，`Up` 即可） |
| 接入 | nginx | `Up (healthy)` |

如果某个服务一直 `starting` 或 `unhealthy`：

```bash
docker compose logs --tail=200 <服务名>
docker compose logs -f im-api msggateway business-api nginx
```

### 8.5 引导 IM 管理员（必做）

`business-api` 需要用 `IM_ADMIN_USER_ID`（默认 `imAdmin`）去 `auth.rpc` 换管理员 token，而管理员身份存在 Mongo 的 `im_users.app_manager_level` 里，必须 `>= 9999`。首次部署时这个账号不存在，business 的注册/建群会报 `1002 无权限`。

手动写入（幂等，可重复执行）：

```bash
cd /opt/goim-all/goim-deploy
set -a; . ./.env; set +a

docker compose exec -T mongo mongosh --quiet \
  "mongodb://${MONGO_USER}:${MONGO_PASSWORD}@127.0.0.1:27017/?authSource=admin" \
  --eval '
    const d = db.getSiblingDB("goim");
    d.im_users.updateOne(
      { user_id: "imAdmin" },
      {
        $set: { nickname: "IM Admin", app_manager_level: 9999, global_recv_msg_opt: 0, updated_at: new Date() },
        $setOnInsert: { face_url: "", extra: "", created_at: new Date() }
      },
      { upsert: true }
    );
    printjson(d.im_users.findOne({ user_id: "imAdmin" }));
  '

docker compose restart business-api
```

如果你在 `.env` 里改过 `IM_ADMIN_USER_ID`，把上面命令里的 `imAdmin` 同步替换。

验证：

```bash
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9001 2>/dev/null || true
docker compose logs --tail=50 business-api | grep -i -E 'im|token' || true
```

---

## 9. 验证清单

按顺序做，前一项不通不要急着做下一项。

### 9.1 接入层

```bash
# 1) HTTP 强制跳 HTTPS
curl -sS -o /dev/null -w '%{http_code} -> %{redirect_url}\n' http://<你的域名>/
# 期望：301 -> https://<你的域名>/

# 2) HTTPS 首页
curl -sS -o /dev/null -w '%{http_code}\n' https://<你的域名>/
# 期望：200

# 3) Nginx 健康检查
curl -sS http://<你的域名>/nginx-health
# 期望：ok

# 4) 证书有效期
echo | openssl s_client -connect <你的域名>:443 -servername <你的域名> 2>/dev/null \
  | openssl x509 -noout -subject -dates
```

### 9.2 业务 API（经 Nginx）

注册（business 返回体是 `{code,msg,data}`，HTTP 恒 200）：

```bash
curl -sS -X POST https://<你的域名>/biz-api/v1/account/register \
  -H 'Content-Type: application/json' \
  -H 'X-Device-Id: test-device-1' \
  -H 'X-Client-Platform: 5' \
  -d '{"loginName":"alice","password":"Passw0rd!","nickname":"Alice"}'
```

期望 `"code":0`；若报 `缺少或非法的 X-Device-Id`，检查请求头。

登录并拿到 access token：

```bash
TOKEN=$(curl -sS -X POST https://<你的域名>/biz-api/v1/account/login \
  -H 'Content-Type: application/json' \
  -H 'X-Device-Id: test-device-1' \
  -H 'X-Client-Platform: 5' \
  -d '{"loginName":"alice","password":"Passw0rd!"}' | jq -r '.data.accessToken')

echo "$TOKEN" | cut -c1-30
```

兑换 IM 凭证（验证 admin 引导是否成功）：

```bash
curl -sS -X POST https://<你的域名>/biz-api/v1/im/token \
  -H "Authorization: Bearer $TOKEN" \
  -H 'X-Device-Id: test-device-1'
```

期望返回 IM token；如果出现 `1002` 或 `无权限`，回到 8.5 检查 `im_users` 里的 `app_manager_level`。
注册后 IM 开通是异步的（outbox），如果第一次 `im/token` 报"用户不存在"，等 5–10 秒重试，并看：

```bash
docker compose logs --tail=100 business-cron | grep -i im
```

### 9.3 WebSocket

浏览器打开 `https://<你的域名>`，登录后按 F12 → Network → WS，应看到：

```
wss://<你的域名>/ws?...   101 Switching Protocols
```

若一直 400/502：确认安全组已放行 443、Nginx 有 `Upgrade`/`Connection` 头、`msggateway` 是 healthy。

### 9.4 页面功能（两个账号互测）

1. 用正常窗口注册/登录 `alice`，用无痕窗口注册/登录 `bob`；
2. 搜索用户、加好友、互相发消息（文字）；
3. 建群、拉人、群发消息；
4. 修改头像（走 RustFS 直传）；
5. 在聊天里发送图片/文件。

每一项都能看到实时到达，说明 `im-api → msg-rpc → Kafka → msgtransfer/push → msggateway` 整条链路通了。

### 9.5 对象存储与预签名直传

```bash
# RustFS 反代是否通：返回 403 AccessDenied 就是通的（根路径不允许列目录）
curl -sS -o /dev/null -w '%{http_code}\n' https://<文件域名>/

# 预检请求：期望 204
curl -sS -o /dev/null -w '%{http_code}\n' -X OPTIONS https://<文件域名>/goim-files/public/ \
  -H 'Origin: https://<你的域名>' \
  -H 'Access-Control-Request-Method: PUT'
```

上传头像后，在 DevTools Network 里找到发往 `https://<文件域名>/...` 的 `PUT`（URL 带 `X-Amz-Signature`）：

- 状态 `200` / `201`：直传成功；
- `403 SignatureDoesNotMatch`：`FILES_ORIGIN` 与实际访问域名不一致，或宿主机时间不准（见 2.3）；
- CORS 报错：确认请求确实发往 `<文件域名>`，而不是 `:9000`。

再打开头像地址（形如 `https://<文件域名>/goim-files/public/...`），能直接显示即为匿名读策略生效。

### 9.6 容器内探针（可选）

```bash
docker compose exec im-api wget -qO- http://127.0.0.1:11010/metrics | head -n 3
docker compose exec business-api wget -qO- http://127.0.0.1:18181/readyz
docker compose exec msggateway wget -qO- http://127.0.0.1:11030/metrics | head -n 3
```

### 9.7 链路追踪（Jaeger）

```bash
# 1) 后端与模板渲染是否生效（容器内配置里应能看到已渲染的 Endpoint/采样率）
docker compose ps jaeger
docker compose exec im-api sh -c 'grep -A5 "^Telemetry" /app/etc/im-api.yaml'
docker compose exec msg-rpc sh -c 'grep -A5 "^Telemetry" /app/etc/msg-rpc.yaml'

# 2) 入口层必须已起 HTTP span：发一次业务请求
curl -fsS -X POST https://<CHAT_DOMAIN>/api/v1/... -H 'operationID: trace-verify' ...

# 3) 日志里应带 trace 字段，值即 Jaeger 的 traceID
docker compose logs --tail=100 im-api | grep -m1 'trace='

# 4) 看链路（先 expose on，再建隧道）
bash scripts/ops.sh expose on
ssh -N -L 16686:127.0.0.1:16686 <user>@<VM_IP>
# 浏览器 http://127.0.0.1:16686 → Service 选 im-api → Find Traces
```

> 12 个服务模板均已带 `Telemetry`，链路可贯穿 `im-api -> RPC -> kafka -> im-msgtransfer / im-push`；若某一段断掉，优先查该服务容器的 `/app/etc/*.yaml` 里 `Telemetry.Endpoint` 是否渲染成了空值（entrypoint 白名单漏变量时会出现）。
> WS 网关的消息级 span 默认关闭（`WS_MSG_TRACE_SAMPLE=0`），排障时临时调到 `1.0` 并与 `OTEL_SAMPLER_GATEWAY` 一起调高。

---

## 10. 日常运维

### 10.1 定时备份

```bash
cd /opt/goim-all/goim-deploy
bash scripts/backup.sh          # 先手动跑一次，确认能生成 backups/<时间戳>/
```

加入 crontab（注意用有 docker 权限的用户，不要用 root 之外的路径混用）：

```bash
crontab -e
```

```cron
30 3 * * * cd /opt/goim-all/goim-deploy && bash scripts/backup.sh >> backups/backup.log 2>&1
```

备份内容：MySQL dump、Mongo archive、Redis RDB、RustFS 数据目录、部署配置；超过 `BACKUP_RETENTION_DAYS` 自动清理。配置 `BACKUP_RCLONE_REMOTE` 且安装 rclone 后会额外上传异地。

> 单机部署**必须**做异地备份。`.env`、证书、`data/`、`backups/` 都已在 `.gitignore` 中，不要提交仓库。
> 恢复流程详见同目录下的 [`BACKUP-RESTORE.md`](BACKUP-RESTORE.md)（含 `restore.sh` 用法、etcd/Kafka 手动恢复、演练建议），**上线前务必演练一次**。

### 10.2 启停、升级与重装

日常操作统一走 `scripts/ops.sh`，只有脚本未覆盖的特殊场景才需要本节末尾的原生命令。

| 命令 | 作用 |
|---|---|
| `bash scripts/ops.sh status` | 总览：容器状态、异常汇总、一次性任务退出码、资源占用 |
| `bash scripts/ops.sh list` | 按分组列出全部服务名 |
| `bash scripts/ops.sh start [服务...]` | 启动全部或指定服务 |
| `bash scripts/ops.sh stop [服务...]` | 停止全部或指定服务（保留容器与数据） |
| `bash scripts/ops.sh restart [服务...]` | 重启全部或指定服务 |
| `bash scripts/ops.sh logs <服务> [-f]` | 查看日志，默认 `--tail=200`，附加参数透传 |
| `bash scripts/ops.sh upgrade <服务...>` | 单服务升级：重建共享镜像后只替换目标容器（`--no-deps`） |
| `bash scripts/ops.sh upgrade-all` | 全量升级：先备份，再执行 `deploy.sh` |
| `bash scripts/ops.sh health` | 健康巡检，存在异常返回非 0，可直接接监控或定时任务 |
| `bash scripts/ops.sh doctor` | 部署前置自检：Docker、`.env`、证书、ulimit、`vm.max_map_count`、磁盘 |
| `bash scripts/ops.sh backup` | 执行一次备份（等同 10.1 的 `scripts/backup.sh`） |
| `bash scripts/ops.sh exec <服务> <命令...>` | 在容器内执行命令 |
| `bash scripts/ops.sh pull` | 拉取中间件镜像 |
| `bash scripts/ops.sh down [--volumes]` | 删除容器与网络；`--volumes` 额外删卷，`data/` 仍需手工删除 |

**单服务升级的镜像归属**：12 个 goim 进程共用 `goim-server` 镜像，但 compose 里只有 `im-api` 声明了 `build`。
脚本按目标服务自动选择构建者（`im-api` / `business-api` / `nginx`），同类服务一次命令只构建一次镜像，
再用 `up -d --no-deps --force-recreate` 只替换目标容器，不会连带重启 etcd/MySQL 等依赖。
`kafka-init`、`rustfs-init`、`business-migrate` 属于一次性任务，`upgrade` 会跳过，需要时用 `docker compose run --rm <服务>`。

排障或脚本不适用时，仍可直接使用原生命令：

```bash
cd /opt/goim-all/goim-deploy

docker compose ps                                             # 状态
docker stats --no-stream                                      # 资源占用
docker compose stop                                           # 停止全部（保留容器）
docker compose start                                          # 启动全部
docker compose restart im-api msggateway business-api nginx    # 只重启应用层
docker compose logs -f --tail=200 business-api                 # 单服务排障

docker compose down                                           # 删容器与网络，保留 data/
docker compose down -v                                        # 额外删卷，data/ 仍需手工删除
```

升级（代码变更）：

```bash
# 1) 更新代码（各子项目独立仓库；或重新打包 scp 覆盖 /opt/goim-all）
for d in goim goim-business goim-web-chat goim-sdk-js goim-sdk-core; do
  git -C /opt/goim-all/$d pull
done

# 2) 升级前必须先备份（见 10.1）
bash scripts/backup.sh

# 3) 重新构建并启动（单机，会短暂中断；2 vCPU 用串行构建避免 OOM）
cd /opt/goim-all/goim-deploy
sudo env COMPOSE_PARALLEL_LIMIT=1 bash scripts/deploy.sh
```

不同改动对应的操作：

| 改动内容 | 需要的操作 | 原因 |
|---|---|---|
| `.env` 里的值 | `docker compose up -d --force-recreate <服务名>` | 变量在容器启动时由 entrypoint 渲染 |
| `goim/config/*.yaml.tpl`、`nginx/templates/*`、前端代码 | `docker compose build <服务>` 再 `up -d` | 模板与静态产物打进镜像，不是挂载 |
| 仅换证书（文件名不变） | `docker compose restart nginx` | 证书是挂载进容器的 |
| `docker-compose.yml` | `docker compose up -d` | 受影响容器需要重建 |

数据库迁移：`business-migrate` 每次 `up` 都会执行 `up`，已执行过的版本不会重复执行。

销毁式重装前至少确认两件事：`bash scripts/backup.sh` 已成功、`.env` 与 `nginx/certs/` 已另存。

### 10.3 常见故障排查

#### 容器被 OOM Kill（反复重启）

```bash
dmesg -T | grep -i -E 'oom|killed process' | tail -n 20
docker stats --no-stream
free -h
swapon --show
```

处理：确认主机 ≥8G、swap 已开；必要时继续下调 `docker-compose.yml` 中 Kafka（当前 1280m）/Mongo（1200m）的 `mem_limit`，或升配。
注意：加入 Jaeger 时已经从 Kafka 让出 256m（`1536m -> 1280m`），整机 `mem_limit` 合计没有增加；
若 OOM 的是 `jaeger` 自身，先把 `JAEGER_MEMORY_MAX_TRACES` 调小、把采样率降到 `0.01`，再考虑提 `mem_limit`。

#### 容器起不来 / 一直 restarting

```bash
docker compose ps
docker compose logs --tail=200 <服务名>
docker inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' $(docker compose ps -q <服务名>)
```

- 配置渲染失败：日志里会提示模板变量为空，检查 `.env` 与 `docker-entrypoint.sh` 白名单；
- 端口/依赖未就绪：看 `depends_on` 对应的中间件是否 healthy。

#### 访问站点 502

```bash
docker compose ps im-api msggateway business-api
docker compose logs --tail=100 nginx
curl -sS http://127.0.0.1/nginx-health
```

- 后端 unhealthy：先修后端；
- 后端 healthy 仍 502：确认 Nginx 用的是 `resolver 127.0.0.11` 动态解析（模板已内置），容器重建后无需重启 Nginx；
- 路径不对：`/api/v1/` → im-api，`/biz-api/` → business-api，`/ws` → msggateway。

#### 文件上传 403 SignatureDoesNotMatch

1. `grep FILES_ORIGIN .env` 是否与浏览器地址栏域名完全一致（协议、端口、无尾斜杠）；
2. `timedatectl status` 时间是否同步；
3. Nginx `files` 子域是否 `proxy_set_header Host $host;` 且 `proxy_pass http://$rustfs$request_uri;`（不要改写路径）；
4. `docker compose logs third-rpc business-api | grep -i -E 's3|signature|403'`。

#### 浏览器上传被 CORS 拦截

```bash
curl -i -X OPTIONS https://<文件域名>/goim-files/public/ \
  -H 'Origin: https://<你的域名>' \
  -H 'Access-Control-Request-Method: PUT'
```

期望 `204` 且带 `Access-Control-Allow-*`。若没有，检查 `nginx/templates/default.conf.template` 是否挂载生效，以及请求是否直连了 `:9000`。

#### Kafka 连不上 / 消息不流转

```bash
docker compose ps kafka
docker compose logs --tail=200 kafka
docker compose exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list
```

期望看到 4 个 topic：`msg-transfer-topic`、`msg-persist-topic`、`msg-push-topic`、`msg-offline-push-topic`。
若没有，手动跑一次初始化：

```bash
docker compose run --rm kafka-init
```

消费积压：

```bash
docker compose exec kafka /opt/kafka/bin/kafka-consumer-groups.sh \
  --bootstrap-server kafka:9092 --describe --all-groups
```

#### Mongo 启动失败

```bash
sysctl vm.max_map_count        # 必须是 262144
docker compose logs --tail=100 mongo
```

没生效就重新执行 `sudo bash scripts/host-tuning.sh` 并重启 Mongo。

#### business-api 报 1002 / 无权限

- 8.5 的管理员是否写入成功（`app_manager_level=9999`）；
- `ADMIN_SECRET` 在 auth-rpc 与 business 之间是否一致（都来自 `.env`，一般不会错，除非手工改过）；
- `docker compose logs --tail=100 business-api auth-rpc | grep -i -E 'admin|secret'`。

#### 磁盘写满

```bash
df -h /
docker system df
docker image prune -f
docker builder prune -f
```

Kafka 日志保留 72h，Mongo/RustFS 持续增长，长期运行请监控磁盘 > 70% 告警。

#### `deploy.sh` 卡在 `chmod: changing permissions of 'data/rustfs': Operation not permitted`

`deploy.sh` 里有 `chown 10001:10001 data/rustfs 2>/dev/null || chmod 0777 data/rustfs`——RustFS 镜像以 uid 10001 运行，绑定挂载目录必须对它可写。
普通用户执行时 `chown` 和 `chmod` 双双失败，`set -e` 直接中断，日志只有这一行，看起来像"没反应"。用 root 执行即可：

```bash
sudo env COMPOSE_PARALLEL_LIMIT=1 bash scripts/deploy.sh
```

#### 上传成功但 `complete` 接口 504 / `s3: HeadObject ... context canceled`

`business-api` 日志出现 `context canceled`、`latency_ms=60087`、`error_code=9002`，根因基本都是容器内访问不到 `https://<文件域名>`。按顺序查：

```bash
docker compose exec business-api sh -c 'wget -q -O- --no-check-certificate --timeout=5 https://<文件域名>/ ; echo code=$?'
sudo ufw status | grep 172.28
```

- 超时且 ufw 没有 `172.28.0.0/16` 的 80/443 放行 → 见 2.4，补规则即可生效，无需重启容器；
- 报 `x509` → 见下一条；
- `--resolve` 正常、容器内不正常 → 检查 `extra_hosts` 是否仍指向 `host-gateway`。

#### 容器内报 `x509: certificate signed by unknown authority`

```bash
docker compose exec business-api ls -l /etc/ssl/certs/goim-local-ca.crt
docker compose exec business-api env | grep SSL_CERT_FILE
```

- `ca.crt` 必须存在于 `nginx/certs/` 并挂载进去（`deploy.sh` 会硬校验）；
- 公有 CA 场景换成对应根证书，或移除 compose 中的 `SSL_CERT_FILE` 与挂载；
- **CA 无法 COPY 进镜像**：`goim/Dockerfile.dockerignore` 排除了 `nginx/certs`，只能挂载，改 Dockerfile 无效。

#### 浏览器 WebSocket 报 `ERR_NAME_NOT_RESOLVED`

页面能打开但一直"未连接"，说明前端去连了一个解析不到的主机名。先看 `/biz-api/v1/im/token` 返回的 `wsUrl` / `apiBaseUrl`：

- 必须是相对路径 `/ws`、`/api/v1`（前端按 `location.origin` 补全），不能是写死的 `wss://<你的域名>/ws`，否则用 IP 打开页面时必然解析失败；
- 若配置成了绝对域名，改 `.env`/compose 后 `docker compose up -d business-api` 重建容器即可，不需要重新构建镜像；
- 用自签证书时，客户端还需导入 `ca.crt`，否则握手会被拒绝（见 7.4）。

#### 中间件镜像拉不下来

- `docker.io` 超时：确认 3.5 的镜像加速仍生效，`sudo systemctl restart docker` 后重试；
- `quay.io/coreos/etcd` 偶发 401/超时：重试，或用 `docker images` 确认已有本地缓存；
- **不要回退 MinIO 镜像**：`minio/minio` 已不可用，本栈固定使用 `rustfs/rustfs` + `rustfs/rc`；
- `docker compose pull` 失败不会阻断 `deploy.sh`，首次部署建议单独确认：

```bash
docker compose pull etcd redis mongo mysql kafka rustfs rustfs-init
```

#### WebSocket 手工自测注意

```bash
curl -i -N --http1.1 --max-time 6 \
  --cacert nginx/certs/ca.crt --resolve <你的域名>:443:127.0.0.1 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  'https://<你的域名>/ws?userID=<userId>&token=<imToken>&platformID=5&deviceID=dev-1&operationID=1&sendResponse=true&isBackground=false&compression=false&sdkType=web&sdkVersion=1.0.0'
```

- 必须 `--http1.1`（HTTP/2 不支持该 Upgrade 语义）；
- 必须用 `/im/token` 返回的 **IM token**，不是业务 `accessToken`；`platformID` 要与 token 中一致（Web 约定 5）；
- 返回 `101` 后连接保持，curl 会因 `--max-time` 超时退出并打印 `0 bytes received`，**这不是失败**；
- `502` 时确认 `/ws` 上游是 `msggateway:50001`。

### 10.4 安全清单

- 公网只开 22 / 80 / 443；RustFS 控制台只走 SSH 隧道；Jaeger UI(16686) 与 OTLP(4317) 同样只在 ops 文件里绑 `127.0.0.1`；
- `.env`、`nginx/certs`、`data/`、`backups/` 权限收紧（`.env` 已是 `600`）；
- 首次上线后不要保留任何 `CHANGE_ME_*`；
- SSH 建议禁用密码登录、改用密钥，并用 `ufw limit 22/tcp` 或安全组限制来源；
- 对象存储目前复用 RustFS 根账号，规模化后应为 goim / business 各建最小权限用户；
- 升级中间件前先备份，再 `docker compose pull` + `bash scripts/deploy.sh`。

---

## 附：从零到可用的最短路径（速查）

```bash
# 1. 自检
nproc; free -h; df -h /; docker --version; docker compose version

# 2. 系统准备
sudo timedatectl set-timezone Asia/Shanghai
sudo apt-get update && sudo apt-get install -y curl jq vim rsync dnsutils

# 3. Docker 组 + 日志轮转（见第 3 节完整命令）
sudo usermod -aG docker $USER && newgrp docker

# 4. 主机调优
cd /opt/goim-all/goim-deploy
sudo bash scripts/host-tuning.sh --swap

# 5. 配置
bash scripts/init-env.sh
vim .env        # 改 CHAT_DOMAIN / FILES_HOST / CHAT_ORIGIN / FILES_ORIGIN

# 6. 证书（acme.sh 或 certbot，见第 7 节）
ls nginx/certs/fullchain.pem nginx/certs/privkey.pem nginx/certs/ca.crt

# 7. 部署
bash scripts/deploy.sh

# 8. 引导管理员（见 8.5）
# 9. 验证（见第 9 节）
```
