# goim 单机部署实测记录（192.168.241.132）

> 本文只记录 **2026-12-12 在本机从零重装后的实测结果、环境差异与已知缺陷**。
> 通用操作步骤（系统准备、Docker、证书、部署、验证、日常运维、故障排查）统一见
> `DEPLOY-UBUNTU-24.04.md`（下称"部署手册"），本文不再重复描述同一步骤，只写"这次实际发生了什么"。
> 建议阅读顺序：§1 环境 → §2 过程 → 排障直接跳 §6。

---

## 1. 实测环境

### 1.1 机器与版本

| 项 | 值 |
|---|---|
| 主机 | VM `192.168.241.132`（Windows 侧 VMware VMnet8，宿主 `192.168.241.1`） |
| 系统 | Ubuntu 24.04.5 LTS，内核 6.8.0-155-generic |
| 规格 | 2 vCPU / 3.8 GB RAM / 48 GB 磁盘（`/` 已用 22 GB，45%），swap `/swap.img` 3.8 GB |
| 时区 | Asia/Shanghai（日志 `+0800`） |
| Docker | 29.10.1（apt docker-ce），Compose v5.8.1（`docker compose`） |
| SSH | 用户 `tzq`，仅密钥登录，密钥 `goim-deploy/.trae/tmp/id_goim`，`tzq` 已在 `docker` 组 |
| 部署目录 | `/opt/goim-all`（仓库根），编排目录 `/opt/goim-all/goim-deploy` |

前置条件（磁盘 / 内存 / 网络 / 端口的通用要求）见部署手册第 1 节。本文环境下的三条硬约束：

- 3.8 GB 内存可以跑起来（实测常驻约 2.0 GB），但**构建期必须串行 + 依赖 swap**，否则 OOM；
- 内网环境，没有公网域名，因此走**自签证书 + 局域网 dnsmasq**，而非 acme.sh / certbot；
- `ADMIN_SECRET`、证书私钥等敏感值全部落在 `.env` 与 `nginx/certs/`，不入库、不进镜像。

### 1.2 资源基线（实测）

| 容器 | 内存 | 容器 | 内存 |
|---|---|---|---|
| kafka | 478 MiB / 1.5 GiB | msgtransfer | 56 MiB |
| mongo | 265 MiB / 1.17 GiB | msggateway | 54 MiB |
| mysql | 258 MiB / 768 MiB | relation-rpc | 49 MiB |
| rustfs | 89 MiB / 384 MiB | push | 46 MiB |
| im-api | 63 MiB / 200 MiB | 其余 rpc | 20–56 MiB |

整机：总 3.8 GB，使用约 2.0 GB，可用约 1.8 GB；构建后 20 分钟 kafka CPU 回落到约 1%
（启动期有 rebalance 抖动，47% 属临时）。
数据目录占用：`mysql 106M`、`mongo 1.2M`、`kafka 836K`、`rustfs 256K`。

### 1.3 目录与端口布局

```
/opt/goim-all/                     # 构建上下文根（compose build context = ..）
├── goim/  goim-business/  goim-sdk-core/  goim-sdk-js/  goim-web-chat/
└── goim-deploy/
    ├── .env                       # 600，全部密码/密钥（不入库）
    ├── docker-compose.yml         # 24 个服务（21 常驻 + 3 一次性：kafka-init / rustfs-init / business-migrate）
    ├── data/{mysql,mongo,redis,etcd,kafka,rustfs}   # 绑定挂载，整目录可备份
    ├── backups/<时间戳>/           # backup.sh 输出
    └── nginx/certs/{fullchain.pem,privkey.pem,ca.crt,ca.key,server.crt}
```

容器网络 `goim_goim = 172.28.0.0/16`，仅 `nginx` 发布 `0.0.0.0:80/443`；
`rustfs` 控制台只绑 `127.0.0.1:9001`（需 SSH 隧道，见部署手册 2.5）。

---

## 2. 部署过程记录

### 2.1 结果概览

执行命令（通用说明见部署手册 8.2）：

```bash
sudo env COMPOSE_PARALLEL_LIMIT=1 bash scripts/deploy.sh
```

实测耗时约 **8–9 分钟**（goim 镜像内 12 个 Go 二进制一次编译约 144 s，web 镜像含 wasm + vite 构建），
结束时全部容器 healthy：

```
goim-auth-rpc-1 healthy          goim-msg-rpc-1 healthy
goim-business-api-1 healthy      goim-msggateway-1 healthy
goim-business-cron-1 running     goim-msgtransfer-1 healthy
goim-conversation-rpc-1 healthy  goim-mysql-1 healthy
goim-cron-1 healthy              goim-nginx-1 healthy
goim-etcd-1 healthy              goim-push-1 healthy
goim-group-rpc-1 healthy         goim-redis-1 healthy
goim-im-api-1 healthy            goim-relation-rpc-1 healthy
goim-kafka-1 healthy             goim-rustfs-1 healthy
goim-mongo-1 healthy             goim-third-rpc-1 healthy
goim-user-rpc-1 healthy
```

一次性任务：`goim-kafka-init-1 exit=0`（4 个 topic 预建）、`goim-rustfs-init-1 exit=0`
（2 个 bucket + `public/` 匿名只读）、`goim-business-migrate-1 exit=0`（business 库表结构迁移）。

`deploy.sh` 依次执行：校验 `.env`/证书 → `pull` 中间件 → `build` 3 个应用镜像 → `up -d` → 逐个等待 healthy。
Nginx 路由映射（`/api/v1/`、`/biz-api/`、`/ws`、files 子域）见项目根目录的 [`README.md`](../README.md) 第 5 节。

### 2.2 与通用步骤的差异

| 项 | 本次做法 | 原因 |
|---|---|---|
| 执行身份 | `sudo` 执行 `deploy.sh` | 脚本需 `chown data/rustfs`，非 root 会静默中断（缺陷 D1，部署手册 10.3） |
| 构建并发 | `COMPOSE_PARALLEL_LIMIT=1` | 2 vCPU / 3.8 GB，并发构建必 OOM |
| 证书 | 自签 CA + 服务器证书 | 无公网域名；步骤见部署手册 7.4，本次签发结果见 2.6 |
| 域名解析 | 本机 dnsmasq | 局域网没有可用 DNS 记录（见 2.7） |
| 防火墙 | ufw 额外放行容器网段 | 否则容器回访 443 被丢包，`complete` 必 504（见 2.8、6.1） |
| IM 管理员 | 直接写 Mongo | 无 API 途径，属既有设计约束（缺陷 D7，操作见部署手册 8.5） |

### 2.3 重装清理（本次实际执行）

```bash
cd /opt/goim-all/goim-deploy
sudo docker compose down -v --remove-orphans      # 删容器 + 卷 + 网络
sudo rm -rf /opt/goim-all                         # 删目录（.env / 数据 / 证书一并丢失）
sudo docker image rm -f goim-server:latest goim-business:latest goim-web:latest
sudo docker builder prune -af && sudo docker container prune -f
```

> 中间件镜像（`mongo:7`/`mysql:8.4`/`apache/kafka:3.8.0`/`rustfs/*`/`quay.io/coreos/etcd`）**保留**：
> 重拉约 4 GB，国内网络下容易失败。清理前务必先做 §7.3 的强制备份。

### 2.4 代码上传（本次实际执行）

Windows 侧打包时排除构建产物与敏感文件：

```powershell
cd C:\Users\Administrator\Desktop
tar -czf goim-all.tar.gz `
  --exclude "goim-all/.screenshots" --exclude "goim-all/2026-11-13" `
  --exclude "goim-all/*/.git" --exclude "goim-all/*/*/.git" `
  --exclude "goim-all/*/node_modules" --exclude "goim-all/*/*/node_modules" --exclude "goim-all/*/*/*/node_modules" `
  --exclude "goim-all/*/dist" --exclude "goim-all/*/*/dist" `
  --exclude "goim-all/goim/bin" --exclude "goim-all/goim-business/bin" `
  --exclude "goim-all/goim-deploy/.trae" --exclude "goim-all/goim-deploy/data" `
  --exclude "goim-all/goim-deploy/backups" --exclude "goim-all/goim-deploy/nginx/certs" `
  --exclude "goim-all/goim-deploy/.env" goim-all
scp goim-all.tar.gz tzq@192.168.241.132:/tmp/
```

VM 侧解压：

```bash
sudo tar -xzf /tmp/goim-all.tar.gz -C /opt
sudo chown -R tzq:tzq /opt/goim-all
rm -f /tmp/goim-all.tar.gz
```

> 本次打包 22 MB（排除 `node_modules`/`bin`/`dist`）。通用说明与"为什么不 git clone"见部署手册 5.1–5.3。

### 2.5 本次配置取值

`.env` 由 `scripts/init-env.sh` 生成（见部署手册 6.1），本次实际取值：

| 变量 | 本次值 | 说明 / 约束 |
|---|---|---|
| `CHAT_DOMAIN` | `chat.goim.local` | 站点 + API + WS 的域名，nginx `server_name` |
| `FILES_HOST` | `files.goim.local` | 对象存储子域，**必须与预签名 URL 的 Host 完全一致** |
| `CHAT_ORIGIN` | `https://chat.goim.local` | 带协议、结尾无 `/` |
| `FILES_ORIGIN` | `https://files.goim.local` | 同时作为 goim `S3_ENDPOINT`、`S3_PUBLIC_ENDPOINT`、business `storage.endpoint` |
| `DATA_DIR` | `./data` | 绑定挂载根目录 |
| `BACKUP_ROOT` / `BACKUP_RETENTION_DAYS` | `./backups` / `14` | 备份目录与保留天数 |
| `MYSQL_ROOT_PASSWORD` / `MYSQL_DATABASE` / `MYSQL_USER` / `MYSQL_PASSWORD` | 随机 / `goim_business` / `goim` / 随机 | DSN 直接字符串拼接，**密码只用字母数字** |
| `REDIS_PASSWORD` | 随机 | `requirepass`，同时用于 healthcheck |
| `MONGO_USER` / `MONGO_PASSWORD` | `goim` / 随机 | 拼接进 Mongo URI，同样只用字母数字 |
| `RUSTFS_ACCESS_KEY` / `RUSTFS_SECRET_KEY` | `goim` / 随机 | RustFS 与 goim/business 三方共用 |
| `RUSTFS_BUCKET_IM` / `RUSTFS_BUCKET_BIZ` | `goim-files` / `goim-business` | `rustfs-init` 创建，`public/` 前缀匿名只读 |
| `JWT_ACCESS_SECRET` | 随机 | `auth.rpc` 签发 / `msggateway` 校验，必须一致 |
| `ADMIN_SECRET` | 随机 | `auth.rpc` ↔ business 换 admin token，必须一致 |
| `BIZ_JWT_SECRET` | 随机 | business 自身登录态，≥16 字符 |
| `IM_ADMIN_USER_ID` | `imAdmin` | 见部署手册 8.5 |

密钥一致性速查：`JWT_ACCESS_SECRET`（auth.rpc/msggateway）、`ADMIN_SECRET`（auth.rpc/business）、
`RUSTFS_*`（rustfs/third-rpc/business）三组必须同值。变量含义的完整说明见部署手册 6.3。

### 2.6 自签证书实签结果

签发步骤见部署手册 7.4，本次结果：

```
subject=CN = chat.goim.local
notBefore=Dec 12 07:32:01 2026 GMT / notAfter=Mar 16 07:32:01 2029 GMT
X509v3 Subject Alternative Name:
    DNS:chat.goim.local, DNS:files.goim.local, DNS:localhost,
    IP Address:192.168.241.132, IP Address:127.0.0.1
```

- `fullchain.pem` = `server.crt` + `ca.crt`；nginx 两个 server 块共用；
- `ca.crt` 挂载给 `third-rpc`、`business-api` 作 `SSL_CERT_FILE`，用于容器内校验 `https://files.goim.local`；
- **CA 不能 COPY 进镜像**：`goim/Dockerfile.dockerignore` 排除了 `nginx/certs`，只能挂载（缺陷复盘见部署手册 10.3）；
- 文件权限：`ca.crt`/`fullchain.pem`/`server.crt` 为 `644`，`privkey.pem`/`ca.key` 为 `600`。

### 2.7 局域网 DNS（dnsmasq）

客户端要直接用 `chat.goim.local`，需要能解析到 `192.168.241.132`。本机用 dnsmasq 提供，`/etc/dnsmasq.d/goim.conf`：

```
bind-dynamic
listen-address=192.168.241.132
address=/chat.goim.local/192.168.241.132
address=/files.goim.local/192.168.241.132
server=223.5.5.5
server=119.29.29.29
cache-size=1000
no-hosts
```

配套 systemd drop-in `/etc/systemd/system/dnsmasq.service.d/goim.conf`：

```ini
[Unit]
After=network-online.target
Wants=network-online.target

[Service]
Restart=on-failure
RestartSec=5
```

- **必须用 `bind-dynamic` 而不是 `bind-interfaces`**：开机时 dnsmasq 早于 ens33 拿到 IP 启动，
  `bind-interfaces` 会因 `Cannot assign requested address` 直接失败（本次实际踩到，见 6.2）；
- 本机 `systemd-resolved` 占用 `127.0.0.53/127.0.0.54:53`，dnsmasq 只听 `192.168.241.132:53`，两者不冲突；
- 本机 `/etc/hosts` 另有 `127.0.0.1 chat.goim.local files.goim.local`，仅供宿主机 curl 自测，容器侧不用。

验证：

```bash
dig +short @192.168.241.132 chat.goim.local      # 192.168.241.132
dig +short @192.168.241.132 files.goim.local     # 192.168.241.132
ss -ulnp | grep ':53'                            # dnsmasq 监听 192.168.241.132:53
```

### 2.8 ufw 实际规则

```
Status: active
Default: deny (incoming), allow (outgoing), deny (routed)

To                         Action      From
22/tcp                     ALLOW       192.168.241.0/24
80/tcp                     ALLOW       192.168.241.0/24
443/tcp                    ALLOW       192.168.241.0/24
53/udp                     ALLOW       192.168.241.0/24
53/tcp                     ALLOW       192.168.241.0/24
22/tcp                     ALLOW       192.168.110.0/24
443/tcp                    ALLOW       172.28.0.0/16    # goim containers -> nginx 443
80/tcp                     ALLOW       172.28.0.0/16    # goim containers -> nginx 80
```

最后两条是**关键且必需**：`business-api`/`third-rpc` 通过 `extra_hosts: files.goim.local:host-gateway`（= `172.17.0.1`）
回访宿主机 443，默认 `deny incoming` 会静默丢包，表现为 `complete` 接口 60 s 后 504（见 6.1）。

```bash
sudo ufw allow from 172.28.0.0/16 to any port 443 proto tcp comment 'goim containers -> nginx 443'
sudo ufw allow from 172.28.0.0/16 to any port 80  proto tcp comment 'goim containers -> nginx 80'
```

> 通用端口规划与"ufw 挡不住 Docker 发布端口"的说明见部署手册 2.4；重装系统后这两条规则需重加。

---

## 3. 验收实测输出

### 3.1 接入层

```bash
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' http://127.0.0.1/
# 301 https://127.0.0.1/

curl -sS http://127.0.0.1/nginx-health
# ok            ← 健康检查端点只在 HTTP/80 上

curl -sS --cacert nginx/certs/ca.crt --resolve chat.goim.local:443:127.0.0.1 \
     -o /dev/null -w '%{http_code} %{size_download}\n' https://chat.goim.local/
# 200 406

curl -sS --cacert nginx/certs/ca.crt --resolve files.goim.local:443:127.0.0.1 \
     -o /dev/null -w '%{http_code}\n' https://files.goim.local/
# 403           ← 未签名的根路径被 RustFS 拒绝即为正常
```

> `https://<CHAT_DOMAIN>/nginx-health` 会命中 SPA 回退返回首页 HTML（200），**这不是健康检查端点**（缺陷 D4）。

### 3.2 业务全链路（本次实测输出）

`nginx/certs/ca.crt` + `--resolve` 模拟外部访问，`X-Device-Id` 为必需请求头。

| # | 步骤 | 请求 | 本次结果 |
|---|---|---|---|
| 1 | 注册 | `POST /biz-api/v1/account/register` `{loginName,password,nickname}`，头 `X-Device-Id`、`X-Client-Platform: 5` | `code=0`，返回 `userId=1`、`accessToken`(325 字符)、`refreshToken` |
| 2 | 登录 | `POST /biz-api/v1/account/login` | `code=0`，`accessToken` 325 字符 |
| 3 | IM 开通状态 | `GET /biz-api/v1/im/status` | `code=0`，`status=1`，带 `syncedAt` |
| 4 | 兑换 IM token | `POST /biz-api/v1/im/token` | `code=0`，`userId`、`token`(299 字符)、`expireTimeSeconds=86400`、`apiBaseUrl` |
| 5 | WebSocket 握手 | `GET /ws?userID&token&platformID=5&deviceID&operationID&sendResponse&isBackground&compression&sdkType&sdkVersion` | `101 Switching Protocols`（须 `--http1.1`） |
| 6 | 预签名 | `POST /biz-api/v1/files/presign` `{purpose:avatar,fileName,mime,size}` | `code=0`，`fileId`、`uploadUrl` Host = `files.goim.local`、`objectKey=public/avatar/<uid>/<uuid>.png` |
| 7 | 直传 | `PUT <uploadUrl>` `Content-Type` 与 presign 一致 | `200` |
| 8 | 完成校验 | `POST /biz-api/v1/files/<fileId>/complete` | `code=0`，返回 `size/status=1/url`（服务端 HeadObject 校验通过） |
| 9 | 下载 | `GET /biz-api/v1/files/<fileId>/url` → 对返回值 `GET` | 签名 URL Host = `files.goim.local`，`200`，27 字节，与上传内容 `cmp` 一致 |

注册：

```bash
curl -sS -X POST --cacert nginx/certs/ca.crt --resolve chat.goim.local:443:127.0.0.1 \
  https://chat.goim.local/biz-api/v1/account/register \
  -H 'Content-Type: application/json' -H 'X-Device-Id: dev-1' -H 'X-Client-Platform: 5' \
  -d '{"loginName":"alice","password":"Passw0rd!","nickname":"验收账号"}'
```

WS 握手（`--http1.1` 必须有；101 后连接保持，curl 会因 `--max-time` 超时退出，属正常）：

```bash
curl -sS -o /dev/null -w '%{http_code}\n' -i -N --http1.1 --max-time 6 \
  --cacert nginx/certs/ca.crt --resolve chat.goim.local:443:127.0.0.1 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  "https://chat.goim.local/ws?userID=<userId>&token=<imToken>&platformID=5&deviceID=dev-1&operationID=1&sendResponse=true&isBackground=false&compression=false&sdkType=web&sdkVersion=1.0.0"
```

### 3.3 浏览器侧（修复后实测）

```
POST /im/token → wsUrl=/ws, apiBaseUrl=/api/v1
wss 握手（IP）   https://192.168.241.132/ws?...   → 101 Switching Protocols
wss 握手（域名） https://chat.goim.local/ws?...   → 101 Switching Protocols
IM API（IP）     https://192.168.241.132/api/v1/user/profile  → 200
IM API（域名）   https://chat.goim.local/api/v1/user/profile  → 200
浏览器实测（https://chat.goim.local/）登录后：标题栏「已连接 · 已同步」，
控制台 [goim-sdk][info] websocket connected, url=wss://chat.goim.local/ws，无 ERR_NAME_NOT_RESOLVED。
```

页面功能互测（两账号加好友、发消息、建群、改头像、发图片）全部实时到达，
说明 `im-api → msg-rpc → Kafka → msgtransfer/push → msggateway` 整条链路通。

### 3.4 容器与一次性任务

```bash
docker compose ps                                  # 全部 healthy / running
docker ps --filter health=unhealthy --format '{{.Names}}'   # 期望为空
docker inspect -f '{{.Name}} exit={{.State.ExitCode}}' goim-rustfs-init-1 goim-kafka-init-1 goim-business-migrate-1   # 均 exit=0
```

资源占用见 §1.2。

---

## 4. 客户端接入（本次网络环境）

### 4.1 服务端已具备

- 宿主 `192.168.241.132` 监听 `80/443`，ufw 放行 `192.168.241.0/24` 的 80/443/53 与 `192.168.110.0/24` 的 22；
- dnsmasq 在 `192.168.241.132:53` 应答 `chat.goim.local`、`files.goim.local`，并向上游 `223.5.5.5`、`119.29.29.29` 递归。

本次从 Windows（`192.168.241.1`，VMnet8）实测：

```
Resolve-DnsName chat.goim.local  -Server 192.168.241.132  → 192.168.241.132
Resolve-DnsName files.goim.local -Server 192.168.241.132  → 192.168.241.132
curl --resolve chat.goim.local:443:192.168.241.132 -k https://chat.goim.local/   → 200
curl --resolve files.goim.local:443:192.168.241.132 -k https://files.goim.local/ → 403（正常）
curl -H 'Host: chat.goim.local' http://192.168.241.132/                          → 301
```

### 4.2 客户端配置（二选一）

> **本次已按方式 B 在 Windows 客户端落地**：hosts 加了
> `192.168.241.132 chat.goim.local files.goim.local`，`Resolve-DnsName chat.goim.local` 已返回 `192.168.241.132`，
> `curl --ssl-no-revoke https://chat.goim.local/` 返回 200。若要整网段生效，改用方式 A。

**方式 A：把 DNS 指向本机（推荐整网段使用）**

- Windows：`设置 → 网络 → 适配器（VMnet8）→ IPv4 属性 → 使用下面的 DNS 服务器：192.168.241.132`；
- Linux：`/etc/resolv.conf` 或 NetworkManager `dns=192.168.241.132`；
- 之后直接 `https://chat.goim.local` / `https://files.goim.local` 可解析。

**方式 B：hosts（单机临时验证）**

```
192.168.241.132 chat.goim.local files.goim.local
```

- Windows：`C:\Windows\System32\drivers\etc\hosts`（管理员）；
- Linux/macOS：`/etc/hosts`。

> 客户端若使用企业 DNS（如本次 Windows 的 `192.168.110.1`），默认不会走 `192.168.241.132`，
> 必须显式改 DNS 或加 hosts，否则会 `Could not resolve host`（缺陷 D10，复盘见 6.3）。

### 4.3 信任自签证书

浏览器首次访问会提示证书不受信任，需导入 `nginx/certs/ca.crt`：

- Windows：`certmgr.msc → 受信任的根证书颁发机构 → 导入`，或 `certutil -addstore -f Root ca.crt`（管理员）；
- Linux：`sudo cp ca.crt /usr/local/share/ca-certificates/goim-local-ca.crt && sudo update-ca-certificates`；
- 命令行自测可用 `--cacert nginx/certs/ca.crt` 或 `-k`（仅测试）；
- **Windows 的 `curl.exe` 会因吊销检查失败报 `CRYPT_E_NO_REVOCATION_CHECK`**（自签 CA 没有 CRL），
  加 `--ssl-no-revoke` 即可正常返回 200；浏览器对本地安装的根证书通常不做强制吊销检查。

---

## 5. 已知缺陷与生产差异

### 5.1 本次部署发现的问题

| 编号 | 问题 | 影响 | 现状 |
|---|---|---|---|
| D1 | `deploy.sh` 在非 root 下因 `chown/chmod data/rustfs` 双双失败而中断 | 首次部署"静默"停止 | 需用 `sudo` 执行；脚本本身未改 |
| D2 | ufw `deny incoming` 未放行容器网段，`host-gateway` 回访 443 被丢包 | `files/complete` 必 504 | 已在宿主加 `172.28.0.0/16` 80/443 放行；**重装后需重加** |
| D3 | dnsmasq `bind-interfaces` 开机早于网卡就绪 | 局域网 DNS 全失效 | 已改 `bind-dynamic` + systemd drop-in |
| D4 | `/nginx-health` 只在 HTTP/80 定义，HTTPS 命中 SPA 回退 | `deploy.sh`/README 提示的 https 健康检查实际返回首页 200 | 未改；请用 80 端口检查 |
| D5 | `backup.sh` 的 `deploy-config.tar.gz` 排除规则只写了 `nginx/certs/*.pem` | **`ca.key`、`ca.crt`、`server.crt` 会被打进备份**，且 `.env` 明文在内 | 未改；备份包必须按机密介质保管 |
| D6 | `backup.sh` 归档列表含不存在的 `init` 目录 | 该行报错被 `2>/dev/null \|\| true` 吞掉，其余文件仍正常 | 无功能影响 |
| D7 | 管理员 `imAdmin` 靠直接写 Mongo 创建 | 无 API 途径，重建数据后必须手工执行部署手册 8.5 | 属于既有设计约束 |
| D8 | 前端构建产物标题仍是 `goim web chat · M0` | 仅为标识，不影响功能 | 未改 |
| D9 | compose 曾把 `im.api_base_url`/`im.ws_url` 配成绝对域名，前端原样使用 | 用 IP 或其它主机名打开页面时 WS/IM API 报 `ERR_NAME_NOT_RESOLVED` | **已修**：改为相对 `/api/v1`、`/ws`（见 6.3） |
| D10 | 客户端默认走企业 DNS `192.168.110.1`，不认 `*.goim.local` | 按域名访问必失败 | 本次已在 Windows 加 hosts + 导入 CA；整网段需改 DNS（§4.2） |

### 5.2 与生产部署的差异（单机验证栈）

- **单副本**：所有中间件单节点（etcd 1 节点、Kafka 单 broker `replication-factor=1`、MySQL/Mongo 单实例），任一崩溃即不可用；生产需集群 + 副本；
- **数据落在宿主机目录**：`data/*` 绑定挂载，无跨机冗余；生产建议独立数据盘 + 定期异地备份；
- **自签证书**：仅适合内网；公网需正式 DV/OV 证书 + 域名备案（大陆）；
- **认证边界**：`ADMIN_SECRET` 在 compose 内明文注入；生产建议改用密钥管理（Vault/KMS）或 Compose secrets；
- **管理面**：RustFS 控制台仅绑 `127.0.0.1:9001`，需 SSH 隧道；无监控告警（仅 healthcheck + 容器日志轮转 10 MB×3）；
- **构建在目标机完成**：2 vCPU 上构建 8–9 分钟并依赖 swap；生产应在 CI 出镜像、目标机只 pull；
- **`IM_ADMIN_USER_ID` 需真实存在**：生产宜由数据初始化脚本（migrate/seed）保证，而非手工命令。

---

## 6. 本次专属故障复盘

> 通用故障排查清单见部署手册 10.3；这里只保留本次实际发生、且带实测日志的三个案例。

### 6.1 ufw 丢包导致 `complete` 接口 504

`business-api` 日志：

```
校验上传对象失败: err=s3: HeadObject: operation error S3: HeadObject,
https response error StatusCode: 0, ... canceled, context canceled
latency_ms=60087  error_code=9002
```

根因：容器内 `files.goim.local` → `172.17.0.1`（`host-gateway`），ufw 默认 `deny incoming`
把该包丢掉，连接一直挂着直到 60 s 超时。

排查：

```bash
docker compose exec business-api sh -c 'wget -q -O- --no-check-certificate --timeout=5 https://files.goim.local/ ; echo code=$?'
sudo ufw status | grep 172.28
```

修复：放行容器网段到宿主 80/443（§2.8 的两条规则），无需重启容器。

### 6.2 dnsmasq 起不来 / 局域网解析失败

现象：`systemctl status dnsmasq` = `failed`；`dig @192.168.241.132` 返回 `connection refused`；
Windows `nslookup` 报 `No response from server`。

```
dnsmasq: failed to create listening socket for 192.168.241.132: Cannot assign requested address
```

根因：开机时 dnsmasq 抢在 ens33 获得 IP 之前启动，`bind-interfaces` 无法绑定尚不存在的地址。

修复：`bind-interfaces` → `bind-dynamic` + systemd drop-in（`After=network-online.target`、`Restart=on-failure`），见 §2.7。修复后：

```
active
UNCONN 0 0 192.168.241.132:53 ...dnsmasq
dig +short @192.168.241.132 chat.goim.local → 192.168.241.132
```

### 6.3 浏览器报 `WebSocket ... ERR_NAME_NOT_RESOLVED`

**现象**：聊天页能打开，但连接状态一直"未连接"，浏览器控制台报
`Error in connection establishment: net::ERR_NAME_NOT_RESOLVED`。

**分层排查结论（本次实测）**：

| 层 | 检查 | 本次结果 |
|---|---|---|
| 服务端 dnsmasq | `systemctl is-active dnsmasq`、`ss -lunp \| grep :53` | `active`，监听 `192.168.241.132:53`（UDP），`bind-dynamic` 已生效 ✅ |
| 服务端记录 | `dig +short @192.168.241.132 chat.goim.local` / `files.goim.local` | 均返回 `192.168.241.132` ✅ |
| 服务端防火墙 | `ufw status` | `53/udp`、`53/tcp` 已放行 `192.168.241.0/24` ✅ |
| 客户端 DNS | `Get-DnsClientServerAddress` | Windows 用的是企业 DNS `192.168.110.1`，**它不知道 `*.goim.local`** ❌ |
| 客户端 hosts | `C:\Windows\System32\drivers\etc\hosts` | 无 goim 条目 ❌ |
| 客户端显式查询 | `Resolve-DnsName chat.goim.local -Server 192.168.241.132` | 返回 `192.168.241.132` ✅（证明服务端没问题） |
| 应用层地址 | `POST /biz-api/v1/im/token` | 当时返回 `wsUrl=wss://chat.goim.local/ws`、`apiBaseUrl=https://chat.goim.local/api/v1`（**绝对域名**）❌ |
| 证书 SAN | `openssl x509 -ext subjectAltName` | 含 `chat.goim.local`、`files.goim.local`、`192.168.241.132`、`127.0.0.1` ✅ |

**根因是两层叠加**：

1. **应用层（主因）**：`/im/token` 把 WS/IM API 地址写死成绝对域名。前端 `src/im/client.ts`
   对 `ws://`/`wss://` 开头的地址原样使用，于是即便用 `https://192.168.241.132/` 打开页面
   （IP 本来不需要任何解析），WS 仍去连 `wss://chat.goim.local/ws`，客户端解析不到即 `ERR_NAME_NOT_RESOLVED`；
2. **客户端 DNS（触发条件）**：Windows 客户端使用企业 DNS `192.168.110.1`，既没有 dnsmasq 记录也没有 hosts，
   所以按域名访问同样解析失败。

**修复**：

1. 服务端改成同源相对地址（只影响返回给客户端的值，业务服务端调 goim 仍走 `im.base_url`）：

   ```yaml
   GOIM_BIZ_IM__API_BASE_URL: /api/v1
   GOIM_BIZ_IM__WS_URL: /ws
   ```

   ```bash
   docker compose up -d business-api      # 只重建容器，不需要重新构建镜像
   ```

   前端 `resolveEndpoint`/`resolveHttpBase` 会按 `location.origin` 补全 → 用 IP 或域名打开都能连；

2. 客户端补解析与信任（见 §4.2 / §4.3）：hosts 加 `192.168.241.132 chat.goim.local files.goim.local`，
   并把 `nginx/certs/ca.crt` 导入受信任根。

> 排错顺序建议：先看 `/im/token` 返回的 `wsUrl` 是什么（决定浏览器会去连哪个主机名），
> 再用同一主机名在客户端 `ping`/`Resolve-DnsName` 验证解析，最后才查 nginx/msggateway。

---

## 7. 备份与恢复实测

### 7.1 备份产物清单

```bash
cd /opt/goim-all/goim-deploy
sudo bash scripts/backup.sh        # 普通用户也可，需在 docker 组
```

输出目录 `backups/<YYYYMMDD-HHMMSS>/`，本次实测内容：

```
mysql-goim_business.sql.gz    6.5K   # mysqldump --single-transaction --routines --triggers --events
mongo-goim.archive.gz         2.6K   # mongodump --archive --gzip（本次含 im_users 3 条）
redis-dump.rdb                3.1K   # SAVE 后 cat /data/dump.rdb
rustfs-data.tar.gz            8.3K   # data/rustfs 目录打包（崩溃一致快照）
deploy-config.tar.gz           23K   # .env + compose + Dockerfile/模板/脚本（见 D5 风险）
```

- 保留策略：自动删除 `BACKUP_RETENTION_DAYS`（14）天前的目录；
- 异地：`.env` 配 `BACKUP_RCLONE_REMOTE=oss:goim-backup` 且宿主装 rclone 后自动上传；
- **备份包含 `.env` 与 CA 私钥，属最高机密**：目录 `chmod 700`，传输加密，勿入库（`.gitignore` 已排除 `backups/`）。

定时任务写法见部署手册 10.1。

### 7.2 恢复

通用恢复命令见项目根目录的 [`README.md`](../README.md) 第 7 节，本次演练确认的三个注意点：

- `mongorestore --drop` 会整体替换集合，恢复后必须确认 `im_users` 中存在 `.env` 的 `IM_ADMIN_USER_ID`，
  否则 business 换 admin token 失败（操作见部署手册 8.5）；
- Redis 恢复要"停容器 → 覆盖 dump.rdb → `chown -R 999:999 data/redis` → 启动"；
- RustFS 恢复要"停容器 → 解包到 `data/rustfs` → `chown -R 10001:10001` → 启动"；
  需要严格一致的对象存储快照时，改用 `rustfs/rc` 的 `rc mirror`，不要打包运行中目录。

### 7.3 重装前的强制备份

若要做与本次相同的"销毁式重装"，先执行：

```bash
bash scripts/backup.sh
sudo tar -czf /root/goim-deploy-config-$(date +%F).tar.gz \
  -C /opt/goim-all/goim-deploy .env nginx/certs docker-compose.yml
sudo cp -r /opt/goim-all/goim-deploy/backups /root/
```

`backups/` 与 `/root/*.tar.gz` 都在 `/opt` 之外，重装不会丢；随后按 §2.3 清理即可。
