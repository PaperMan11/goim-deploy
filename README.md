# goim-deploy

`goim-all` 的单机部署工程：用一份 docker compose 编排 goim、goim-business、goim-web-chat 及全部依赖中间件。部署形态为单机、中间件自建，仅 Nginx 暴露 80/443。

## 包含什么

| 层 | 容器 | 说明 |
|---|---|---|
| 接入 | `nginx` | 托管 goim-web-chat 构建产物，反代 `/api/v1`、`/biz-api`、`/ws`，独立 `files` 子域反代 RustFS |
| goim | `im-api`、`msggateway`、`msgtransfer`、`push`、`cron` | 5 个应用进程 |
| goim RPC | `auth-rpc`、`conversation-rpc`、`group-rpc`、`msg-rpc`、`relation-rpc`、`user-rpc`、`third-rpc` | 7 个 zrpc 服务 |
| business | `business-api`、`business-cron`、`business-migrate` | 同一镜像三个入口；`business-migrate` 为一次性迁移任务 |
| 中间件 | `etcd`、`kafka`、`mongo`、`redis`、`mysql`、`rustfs` | 仅容器网络内访问 |
| 初始化 | `kafka-init`、`rustfs-init` | 一次性任务：预建 4 个 topic、2 个 bucket，并开放 `public/` 前缀匿名读 |
| 可观测 | `jaeger` | Jaeger all-in-one，接收 OTLP span 并提供 UI；内存存储，重启即丢 |

共 25 个服务（含 3 个一次性任务）。

## 目录结构

```
goim-deploy/
├── docker-compose.yml          # 主编排
├── docker-compose.ops.yml      # 运维端口叠加（仅绑 127.0.0.1）
├── .env.example                # 全部环境变量，复制为 .env
├── goim/
│   ├── Dockerfile              # 一次编译 12 个二进制，共享一个镜像
│   ├── docker-entrypoint.sh    # 渲染配置模板后启动对应进程
│   └── config/*.yaml.tpl       # 12 个 go-zero 配置模板
├── business/Dockerfile         # api / cron / migrate 三合一镜像
├── web/Dockerfile              # wasm -> vite 构建 -> nginx 静态托管
├── nginx/
│   ├── templates/default.conf.template
│   └── certs/                  # fullchain.pem / privkey.pem / ca.crt
├── docs/                       # 部署、备份恢复、压测与发版文档
└── scripts/
    ├── init-env.sh             # 生成 .env 与随机密钥
    ├── deploy.sh               # 校验 -> 构建 -> 启动 -> 等待健康检查
    ├── ops.sh                  # 状态、启停、单服务升级、日志、巡检
    ├── backup.sh               # MySQL / Mongo / Redis / RustFS / 配置备份
    ├── restore.sh              # 从备份恢复（支持 dry-run）
    └── host-tuning.sh          # sysctl / ulimit / 可选 swap
```

## 前置条件

- 单机 4C8G 起，SSD/ESSD 系统盘 ≥ 70G。
- Docker Engine 24+、Docker Compose v2（`docker compose version` 可用）。
- 两个域名（或一个主域 + 一个子域）解析到本机公网 IP：
  - `CHAT_DOMAIN`：聊天站点、API、WebSocket
  - `FILES_HOST`：对象存储（预签名 URL 的 Host）
- TLS 证书：`nginx/certs/fullchain.pem`、`nginx/certs/privkey.pem`。
- CA 证书：`nginx/certs/ca.crt`，挂载给 `third-rpc` / `business-api` 用于校验 `FILES_ORIGIN`。使用公有 CA 时放对应根证书，或移除 compose 中的 `SSL_CERT_FILE` 挂载。
- 安全组 / 防火墙：公网只开 80、443，SSH 22 限制来源 IP。
- 大陆服务器需先完成 ICP 备案。

## 首次部署

```bash
cd goim-deploy

# 1) 宿主机调优（root；需要 swap 再加 --swap）
sudo bash scripts/host-tuning.sh --swap

# 2) 生成 .env（自动填充随机密码 / 密钥）
bash scripts/init-env.sh
vim .env    # 修改 CHAT_DOMAIN / FILES_HOST / CHAT_ORIGIN / FILES_ORIGIN

# 3) 放置证书
cp /path/to/fullchain.pem nginx/certs/
cp /path/to/privkey.pem   nginx/certs/
cp /path/to/ca.crt        nginx/certs/

# 4) 构建并启动，等待健康检查
bash scripts/deploy.sh
```

`deploy.sh` 结束时会打印 `docker compose ps`。

### 验证

```bash
curl -fsS https://chat.example.com/nginx-health          # ok
curl -I https://files.example.com/                       # 403 / 200 均说明反代通
docker compose ps
docker compose logs -f im-api msggateway business-api nginx
```

浏览器打开站点：注册 → 登录 → 建立 WS 长连接 → 发消息 → 上传头像 / 文件（直传 RustFS）。

## 配置注入机制

### goim（12 个进程）

go-zero 的 `conf.MustLoad` 不展开环境变量，因此配置以模板形式构建进镜像：

- `goim/config/<service>.yaml.tpl` 中地址写为容器服务名（`redis:6379`、`etcd:2379`、`kafka:9092`、`mongo:27017` 等）；
- 密码 / 密钥使用 `${REDIS_PASSWORD}`、`${MONGO_URI}`、`${ADMIN_SECRET}` 等占位；
- 容器启动时 `docker-entrypoint.sh` 用 `envsubst` 替换白名单变量，渲染到 `/app/etc/<service>.yaml` 后启动二进制。

### goim-business

业务服务支持 `GOIM_BIZ_*` 环境变量覆盖（如 `GOIM_BIZ_MYSQL__DSN` 对应 `mysql.dsn`），由 compose 直接注入；镜像内 `etc/prod.yaml` 只保留 `env: prod` 与安全默认值。

### 密钥一致性

| 变量 | 使用方 | 要求 |
|---|---|---|
| `JWT_ACCESS_SECRET` | `auth.rpc` 签发、`msggateway` 校验 | 同一个值 |
| `ADMIN_SECRET` | `auth.rpc` ↔ `business` | 必须一致，否则 business 无法换发 IM admin token |
| `RUSTFS_ACCESS_KEY` / `RUSTFS_SECRET_KEY` | RustFS ↔ `third.rpc` ↔ business | 同一个 AccessKey / SecretKey |
| `BIZ_JWT_SECRET` | business 登录态 | ≥16 字符 |

> 密码建议使用纯字母数字：Mongo URI 与 MySQL DSN 为字符串拼接，特殊字符需自行 URL 编码。

## Nginx 路由与对象存储

| 路径 | 目标 | 说明 |
|---|---|---|
| `/` | 静态文件 | Vue history 模式回退 `index.html`；`*.wasm` 指定 `application/wasm` |
| `/api/v1/` | `im-api:18880` | 保留原路径 |
| `/biz-api/` | `business-api:18180` | 保留原路径 |
| `/ws` | `msggateway:50001` | Upgrade / Connection 头 + 3600s 读超时 |
| `files` 子域 `/` | `rustfs:9000` | 保留 Host，不改写路径 |

预签名 URL 由 `goim/pkg/storage/s3` 按 `Endpoint` 生成，需要满足：

1. `S3_ENDPOINT` / `S3_PUBLIC_ENDPOINT` 都设为 `https://<FILES_HOST>`；
2. `files` 子域的 Nginx 必须 `proxy_set_header Host $host;` 并透传原始 `$request_uri`（模板使用 `proxy_pass http://$rustfs$request_uri;`）；
3. 容器内部通过该域名访问 RustFS 时，compose 已为 `third-rpc`、`business-api` 加 `extra_hosts: <FILES_HOST>:host-gateway`，并通过 `SSL_CERT_FILE` 信任 `nginx/certs/ca.crt`；
4. 浏览器直传的 CORS 由 Nginx 在 `files` 子域统一返回（预检 OPTIONS 直接 204）；如需收紧来源，把 `Access-Control-Allow-Origin` 从 `*` 改为聊天域名。

## 启动顺序

```
jaeger                                        (独立，无 depends_on)
etcd / redis / mysql / mongo / kafka / rustfs  (healthcheck)
  -> kafka-init / rustfs-init                   (completed)
  -> business-migrate                           (completed)
  -> 7 个 RPC                                  (healthcheck = /metrics)
  -> msgtransfer / push / cron                 (healthcheck = /metrics)
  -> im-api / msggateway                       (healthcheck = /metrics)
  -> business-api                              (healthcheck = /readyz)
  -> nginx
```

健康检查依据：中间件用官方探针；goim 进程用 `:110xx` / `:280xx` 的 `/metrics`；`business-api` 用 `:18181/readyz`。`business-cron` 无 HTTP 端点，用 `docker compose ps` 与日志判断。

## 备份与恢复

```bash
bash scripts/backup.sh
```

输出到 `backups/<时间戳>/`：`mysql-*.sql.gz`、`mongo-goim.archive.gz`、`redis-dump.rdb`、`rustfs-data.tar.gz`、`deploy-config.tar.gz`；超过 `BACKUP_RETENTION_DAYS` 自动清理。配置 `BACKUP_RCLONE_REMOTE` 并安装 rclone 后会额外上传异地。

建议加入 crontab：

```cron
30 3 * * * cd /opt/goim-deploy && bash scripts/backup.sh >> backups/backup.log 2>&1
```

单机部署必须做异地备份；RustFS 目录为热拷贝（崩溃一致），需要严格一致性时在低峰用 rclone 同步到外部存储。

恢复策略、`restore.sh` 用法、etcd / Kafka 的手动恢复与演练建议见 [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md)。

## 升级与运维

各子项目是独立仓库（goim-all 根目录不是 git 仓库），先分别更新：

```bash
for d in goim goim-business goim-web-chat goim-sdk-js goim-sdk-core; do
  git -C "../$d" pull
done
bash scripts/deploy.sh    # 重新构建并滚动重建（单机，短暂中断）
```

- 只改配置模板：`docker compose up -d --force-recreate im-api`（entrypoint 会重新渲染配置）。
- 只改 Nginx / TLS：`docker compose restart nginx`。
- 迁移文件新增：`business-migrate` 每次 `up` 都会执行，已执行的版本不会重复。
- 日常状态、启停、单服务升级与日志：`bash scripts/ops.sh help`。

## 资源与扩容

compose 为各容器设置了 `mem_limit` / `cpus`，并配置 json-file 日志轮转（10m × 3）。出现以下信号时应拆分或升配：

| 信号 | 阈值 | 先做什么 |
|---|---|---|
| 长连接 | 持续 > 5k | 拆 `msggateway` 到独立机器 |
| CPU / 内存 | 持续 > 60% / 85% | 拆数据层（Kafka / Mongo / MySQL） |
| 磁盘 | > 70% | 清理 Kafka / Mongo 留存、RustFS 扩容或迁对象存储 |
| Kafka lag | 持续 > 1000 | Kafka 独立部署、加分区 |

## 常见问题

| 现象 | 排查 |
|---|---|
| 容器被 OOM Kill | `dmesg -T \| grep -i oom`；确认主机 ≥8G、swap 已开、限额未被改大 |
| `nginx` 起不来 | 证书文件名 / 路径不对；`docker compose logs nginx` |
| 文件上传 403（SignatureDoesNotMatch） | `FILES_ORIGIN` 与访问域名不一致，或反代改写了 Host / 路径 |
| 浏览器上传被 CORS 拦截 | 检查 `files` 子域是否返回 `Access-Control-Allow-*`；确认请求走 `https://<FILES_HOST>` 而非直连 9000 |
| `im-api` unhealthy | `docker compose logs im-api`；多为 Etcd / Mongo / Redis 未就绪或模板变量为空 |
| `business-api` unhealthy | `readyz` 依赖 MySQL + Redis；检查 `GOIM_BIZ_MYSQL__DSN` |
| WS 连不上 | 确认 `/ws` 的 Upgrade 头与 3600s 超时；安全组只开 443，不要直连 50001 |
| Mongo 启动失败 | 宿主机未设置 `vm.max_map_count=262144`，执行 `scripts/host-tuning.sh` |
| Jaeger 查不到 trace | 确认 `jaeger` healthy、服务模板带 `Telemetry`、采样率未过低；WS 消息级 span 由 `WS_MSG_TRACE_SAMPLE` 控制 |

## 安全清单

- `nginx/certs`、`.env`、`data/`、`backups/` 不入库（见 `.gitignore`）。
- 中间件不映射公网端口；RustFS 控制台仅绑 `127.0.0.1:9001`，通过 SSH 隧道访问。
- Jaeger 的 UI（16686）与 OTLP（4317）只在 `docker-compose.ops.yml` 中绑 `127.0.0.1`，主文件不发布端口。
- 首次上线后轮换 `.env` 中所有 `CHANGE_ME_*`（`init-env.sh` 已自动生成随机值）。
- 对象存储 AccessKey 复用 RustFS 根账号；规模化部署应为 goim / business 各建最小权限用户。
- 定期执行 `docker compose pull` 更新中间件镜像，升级前先备份。

## 链路追踪

Jaeger all-in-one 接收 OTLP/gRPC `jaeger:4317`，UI 在 `16686`，span 存内存（`MEMORY_MAX_TRACES` 默认 5000，重启清空）。

```bash
bash scripts/ops.sh expose on                     # 端口绑定到 127.0.0.1
ssh -N -L 16686:127.0.0.1:16686 <user>@<VM_IP>    # 本地建隧道
# 浏览器打开 http://127.0.0.1:16686，Service 选 im-api / msg.rpc
```

- 12 个 goim 进程的配置模板都带 `Telemetry` 块，由 go-zero `ServiceConf.SetUp()` 自动拉起，无需额外代码。
- 采样率由 `OTEL_SAMPLER_ENTRY`、`OTEL_SAMPLER_GATEWAY`、`OTEL_SAMPLER_RPC` 控制；WS 消息级 span 由 `WS_MSG_TRACE_SAMPLE` 控制。
- 验证链路：`docker compose logs --tail=50 im-api | grep trace=`。
- Jaeger 不可用不影响业务启动（OTLP 为 lazy dial）；修改 `OTEL_*` 后需重建对应容器才能重新渲染模板。

## 相关文档

- [备份与恢复](docs/BACKUP-RESTORE.md)
- [Ubuntu 24.04 部署](docs/DEPLOY-UBUNTU-24.04.md)
- [压测方案](docs/LOAD-TEST-PLAN.md)
- [发布 tag](docs/RELEASE-TAGGING.md)
