# goim 单机 Docker Compose 部署工程

统一编排 `goim-all` 下的全部服务及其依赖中间件，部署形态为**单机 docker compose、成本优先、中间件全部容器自建**（详见 [采购与部署建议.md](../采购与部署建议.md)）。

## 1. 包含什么

| 层 | 容器 | 说明 |
|---|---|---|
| 接入 | `nginx` | 托管 `goim-web-chat` 构建产物，反代 `/api/v1`、`/biz-api`、`/ws`，独立 `files` 子域反代 RustFS |
| goim | `im-api`、`msggateway`、`msgtransfer`、`push`、`cron` | 5 个应用进程 |
| goim RPC | `auth-rpc`、`conversation-rpc`、`group-rpc`、`msg-rpc`、`relation-rpc`、`user-rpc`、`third-rpc` | 7 个 zrpc 服务 |
| business | `business-api`、`business-cron`、`business-migrate` | 同镜像三入口；`business-migrate` 为一次性迁移容器 |
| 中间件 | `etcd`、`kafka`、`mongo`、`redis`、`mysql`、`rustfs` | 全部只在容器网络内，仅 Nginx 暴露 80/443 |
| 初始化 | `kafka-init`、`rustfs-init` | 一次性：预建 4 个 topic、2 个 bucket，并开放 `public/` 前缀匿名读 |
| 可观测性 | `jaeger` | Jaeger all-in-one：收 OTLP `4317` 的 span，UI `16686`。**内存存储、重启即丢**；不发布到宿主，需 `ops.sh expose on` 后走 SSH 隧道 |

```
goim-deploy/
├── docker-compose.yml          # 全部 24 个服务（含 3 个一次性任务）
├── .env.example                # 全部环境变量，复制为 .env
├── goim/
│   ├── Dockerfile              # 一次编译 12 个二进制，共享一个镜像
│   ├── docker-entrypoint.sh    # 渲染配置模板后启动对应进程
│   └── config/*.yaml.tpl       # 12 个 go-zero 配置模板（容器名 + 环境变量）
├── business/Dockerfile         # api / cron / migrate 三合一镜像（上下文为仓库根）
├── web/Dockerfile              # goim-sdk-core wasm -> vite 构建 -> nginx 静态托管
├── nginx/
│   ├── templates/default.conf.template
│   └── certs/                  # 放 fullchain.pem / privkey.pem
└── scripts/
    ├── init-env.sh             # 生成 .env 与随机密钥
    ├── deploy.sh               # 校验 -> 构建 -> 启动 -> 等待健康检查
    ├── backup.sh               # MySQL/Mongo/Redis/RustFS/配置 备份 + 保留策略
    ├── restore.sh              # 从备份恢复 MySQL/Mongo/Redis/RustFS（含原地快照 + dry-run）
    └── host-tuning.sh          # sysctl / ulimit / 可选 swap
```

## 2. 前置条件

- 单机 **4C8G 起**（4C4G 会 OOM），SSD/ESSD 系统盘 ≥ 70G。
- Docker Engine 24+、Docker Compose v2（`docker compose version` 可用）。
- 两个域名（或一个主域 + 一个子域）解析到本机公网 IP：
  - `CHAT_DOMAIN`：聊天站点、API、WS
  - `FILES_HOST`：对象存储（预签名 URL 的 Host）
- TLS 证书：`nginx/certs/fullchain.pem`、`nginx/certs/privkey.pem`（免费 DV 或 Let's Encrypt）。
- CA 证书：`nginx/certs/ca.crt`，挂载给 `third-rpc` / `business-api` 用于校验 `FILES_ORIGIN`。自签场景放本地 CA；公有 CA 场景放对应根证书，或移除 compose 中的 `SSL_CERT_FILE` 挂载。
- 安全组/防火墙：公网只开 **80、443**，SSH 22 限制为固定 IP；其余端口一律不开放。
- 大陆服务器需先完成 ICP 备案。

## 3. 首次部署

```bash
cd goim-deploy

# 1) 宿主机调优（root；需要 swap 再加 --swap）
sudo bash scripts/host-tuning.sh --swap

# 2) 生成 .env（自动填充随机密码/密钥）
bash scripts/init-env.sh
vim .env    # 修改 CHAT_DOMAIN / FILES_HOST / CHAT_ORIGIN / FILES_ORIGIN

# 3) 放置证书（ca.crt 用于容器内校验 files 域名）
cp /path/to/fullchain.pem nginx/certs/
cp /path/to/privkey.pem   nginx/certs/
cp /path/to/ca.crt        nginx/certs/

# 4) 部署（构建 + 启动 + 等待健康检查）
bash scripts/deploy.sh
```

`deploy.sh` 结束时会打印 `docker compose ps`。全部 `healthy` 后再做验证。

### 验证

```bash
curl -fsS https://chat.example.com/nginx-health          # ok
curl -I https://files.example.com/                       # RustFS 返回 403/200 均说明反代通
docker compose ps
docker compose logs -f im-api msggateway business-api nginx
```

浏览器打开站点：注册 -> 登录 -> 建立 WS 长连接 -> 发消息 -> 上传头像/文件（直传 RustFS）。

## 4. 配置注入机制

### goim（12 个进程）

`go-zero` 的 `conf.MustLoad` **不会**展开环境变量，因此配置以模板形式构建进镜像：

- `goim/config/<service>.yaml.tpl` 中把地址写成 `redis:6379`、`etcd:2379`、`kafka:9092`、`mongo:27017` 等容器服务名；
- 密码/密钥用 `${REDIS_PASSWORD}`、`${MONGO_URI}`、`${ADMIN_SECRET}` 等占位；
- 容器启动时 `docker-entrypoint.sh` 用 `envsubst` 只替换白名单变量，渲染到 `/app/etc/<service>.yaml` 后再启动二进制。

日志已统一改为 `Mode: console`（交给 Docker 日志轮转），`third.rpc` 已从 `dev` 改为 `pro`。

### goim-business

业务服务原生支持 `GOIM_BIZ_*` 环境变量覆盖（`GOIM_BIZ_MYSQL__DSN` 对应 `mysql.dsn`），因此直接由 compose 注入，不落地任何明文配置；镜像内 `etc/prod.yaml` 只保留 `env: prod` 与安全默认值。

### 密钥一致性

| 变量 | 使用方 | 要求 |
|---|---|---|
| `JWT_ACCESS_SECRET` | `auth.rpc` 签发、`msggateway` 校验 | 同一个值（模板统一注入） |
| `ADMIN_SECRET` | `auth.rpc` ↔ `business` | 必须一致，否则 business 换不到 IM admin token |
| `RUSTFS_ACCESS_KEY/SECRET_KEY` | RustFS ↔ goim third.rpc ↔ business | 同一个 AccessKey/SecretKey |
| `BIZ_JWT_SECRET` | business 登录态 | ≥16 字符 |

> 密码请使用纯字母数字：Mongo URI 与 MySQL DSN 是直接字符串拼接，特殊字符需要自行 URL 编码。

## 5. Nginx 路由与对象存储要点

| 路径 | 目标 | 说明 |
|---|---|---|
| `/` | 静态文件 | Vue history 模式回退 `index.html`；`*.wasm` 指定 `application/wasm` |
| `/api/v1/` | `im-api:18880` | 保留原路径 |
| `/biz-api/` | `business-api:18180` | 保留原路径 |
| `/ws` | `msggateway:50001` | Upgrade/Connection 头 + 3600s 读超时 |
| `files` 子域 `/` | `rustfs:9000` | **保留 Host、不改写路径** |

**预签名 URL 的坑（已按代码核对）**：`goim/pkg/storage/s3` 用 `Endpoint` 生成签名，所以：

1. `S3_ENDPOINT` / `S3_PUBLIC_ENDPOINT` 都设为 `https://<FILES_HOST>`；
2. `files` 子域的 Nginx 必须 `proxy_set_header Host $host;`，并显式透传原始 `$request_uri`（模板里用 `proxy_pass http://$rustfs$request_uri;`，不裁剪路径）；
3. 容器内部若通过该域名访问 RustFS，compose 已为 `third-rpc`、`business-api` 加 `extra_hosts: <FILES_HOST>:host-gateway`，走宿主机 Nginx 回环；两者通过 `SSL_CERT_FILE=/etc/ssl/certs/goim-local-ca.crt` 信任 `nginx/certs/ca.crt`；
4. 浏览器直传的 CORS 由 Nginx 在 `files` 子域统一返回（预检 OPTIONS 直接 204，不再转发给 RustFS）；如需收紧来源，把 `Access-Control-Allow-Origin` 从 `*` 改为聊天域名。

## 6. 启动顺序（compose 自动处理）

```
jaeger                                        (独立，无 depends_on：追踪不可用不阻塞业务)
etcd / redis / mysql / mongo / kafka / rustfs  (healthcheck)
  -> kafka-init / rustfs-init                   (completed)
  -> business-migrate                           (completed)
  -> 7 个 RPC                                  (healthcheck = /metrics)
  -> msgtransfer / push / cron                 (healthcheck = /metrics)
  -> im-api / msggateway                       (healthcheck = /metrics)
  -> business-api                              (healthcheck = /readyz)
  -> nginx
```

健康检查依据：中间件用官方探针；goim 各进程用 Prometheus `:110xx` / `:280xx` 的 `/metrics`；`business-api` 用 `:18181/readyz`。`business-cron` 无 HTTP 端点，是否存活用 `docker compose ps` 与日志判断。

## 7. 备份与恢复

### 备份

```bash
bash scripts/backup.sh
```

输出到 `backups/<时间戳>/`：`mysql-*.sql.gz`、`mongo-goim.archive.gz`、`redis-dump.rdb`、`rustfs-data.tar.gz`、`deploy-config.tar.gz`；超过 `BACKUP_RETENTION_DAYS` 自动清理。配置 `BACKUP_RCLONE_REMOTE` 且安装 rclone 后会额外上传异地。

建议加入 crontab：

```cron
30 3 * * * cd /opt/goim-deploy && bash scripts/backup.sh >> backups/backup.log 2>&1
```

> 单机部署必须做异地备份；RustFS 目录是热拷贝（崩溃一致），严格一致性可在低峰用 `rc mirror` 同步到外部存储。

### 恢复

恢复策略、`restore.sh` 用法、etcd/Kafka 的手动恢复、演练建议，详见 [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md)。**务必在上线前演练一次从备份恢复**。

## 8. 升级 / 重建

```bash
# 各子项目是独立仓库，先分别更新（goim-all 根目录本身不是 git 仓库）
for d in goim goim-business goim-web-chat goim-sdk-js goim-sdk-core; do
  git -C "../$d" pull
done
bash scripts/deploy.sh    # 重新构建并滚动重建（单机，短暂中断）
```

- 只改配置模板：`docker compose up -d --force-recreate im-api`（entrypoint 会重新渲染）。
- 只改 Nginx/TLS：`docker compose restart nginx`。
- 迁移文件有新增：`business-migrate` 在每次 `up` 时都会执行 `up`，已执行的版本不会重复。

从旧版 MinIO 编排升级时，需要同步改 `.env` 与数据目录：

```bash
# 1) 旧的 MINIO_* 变量改为 RUSTFS_*（见 .env.example）
# 2) 停止旧栈并迁移数据目录
docker compose down
mv data/minio data/rustfs
# 3) 重新启动，rustfs-init 会补建 bucket 与匿名读策略
bash scripts/deploy.sh
```

## 9. 资源与扩容

compose 已按 4C8G 分配 `mem_limit` / `cpus`（合计约 7G 硬上限，加入 Jaeger 后总量不变：Kafka `1536m -> 1280m`，让出的 256m 给 `jaeger` 的 `256m/96m`），并为每个容器配置 json-file 日志轮转（10m × 3）。达到以下任一阈值就应拆分或升配：

| 信号 | 阈值 | 先做什么 |
|---|---|---|
| 长连接 | 持续 > 5k | 拆 `msggateway` 到独立机器 |
| CPU / 内存 | 持续 > 60% / 85% | 拆数据层（Kafka/Mongo/MySQL） |
| 磁盘 | > 70% | 清理 Kafka/Mongo 留存、RustFS 扩容或迁对象存储 |
| Kafka lag | 持续 > 1000 | Kafka 独立、加分区 |

## 10. 常见问题

| 现象 | 排查 |
|---|---|
| 容器被 OOM Kill | `dmesg -T \| grep -i oom`；确认主机 ≥8G、swap 已开、限额未被改大 |
| `nginx` 起不来 | 证书文件名/路径不对；`docker compose logs nginx` |
| 文件上传 403（SignatureDoesNotMatch） | `FILES_ORIGIN` 与访问域名不一致，或反代改写了 Host/路径 |
| 浏览器上传被 CORS 拦截 | 检查 `files` 子域是否返回了 `Access-Control-Allow-*` 头；确认请求确实走 `https://<FILES_HOST>` 而非直连 9000 |
| `im-api` unhealthy | 看 `docker compose logs im-api`；多为 Etcd/Mongo/Redis 未就绪或模板变量为空 |
| `business-api` unhealthy | `readyz` 依赖 MySQL+Redis；检查 `GOIM_BIZ_MYSQL__DSN` |
| WS 连不上 | 确认 `/ws` 的 Upgrade 头与 3600s 超时；确认安全组只开 443 而非直连 50001 |
| Mongo 启动失败 | 宿主机未设置 `vm.max_map_count=262144`，执行 `scripts/host-tuning.sh` |
| Jaeger 里查不到 trace / 只有单服务 span | ① `docker compose ps jaeger` 是否 healthy；② 该服务模板里是否带 `Telemetry`（12 个服务模板均已带）；③ 采样率是概率采样，`OTEL_SAMPLER_ENTRY=0.1` 时 10 次请求才落 1 条，压测时先临时调到 1.0；④ WS 消息级 span 默认关闭（`WS_MSG_TRACE_SAMPLE=0`），排障时再临时调高 |

## 11. 安全清单

- `nginx/certs`、`.env`、`data/`、`backups/` 均不入库（见 `.gitignore`）。
- 中间件不映射公网端口；RustFS 控制台只绑 `127.0.0.1:9001`，用 SSH 隧道访问。
- Jaeger 的 UI(`16686`) 与 OTLP(`4317`) 同样只在 `docker-compose.ops.yml` 里绑 `127.0.0.1`，主文件不发布任何端口。
- 首次上线后轮换 `.env` 中所有 `CHANGE_ME_*`（`init-env.sh` 已自动生成随机值）。
- 对象存储 AccessKey 目前复用 RustFS 根账号，规模化后应为 goim/business 各建最小权限用户。
- 定期执行 `docker compose pull` 更新中间件镜像，并做好备份后再升级。

## 12. 链路追踪（Jaeger all-in-one）

### 12.1 现状与范围

| 项 | 值 |
|---|---|
| 后端 | `jaegertracing/all-in-one`（collector + query + UI 单进程），OTLP/gRPC `jaeger:4317`，UI `16686` |
| 存储 | `SPAN_STORAGE_TYPE=memory` + `MEMORY_MAX_TRACES`（默认 5000）：**只进内存、重启即丢**，超限淘汰最旧 |
| 已接入 | 全部 12 个进程（`im-api`、`im-msggateway`、7 个 RPC、`im-msgtransfer`、`im-push`、`im-cron`）的配置模板都带 `Telemetry` 块；`im-api -> auth/msg/user.rpc -> mongo` 与 `msg.rpc -> kafka -> im-msgtransfer -> im-push` 均为同一条 trace |
| 采样 | `OTEL_SAMPLER_ENTRY=0.1`（im-api）/ `OTEL_SAMPLER_GATEWAY=0.05`（WS 网关）/ `OTEL_SAMPLER_RPC=1.0`（RPC 与后台消费者，`ParentBased` 实际跟随上游）；WS 消息级 span 另有 `WS_MSG_TRACE_SAMPLE`（默认 0=关闭），只保留握手/鉴权/上线/断连/心跳超时等连接级事件 |
| 注入方式 | `Telemetry` 块由 go-zero 的 `service.ServiceConf.SetUp()` 自动拉起，**不需要任何 interceptor 代码** |

### 12.2 存储取舍（什么时候该换）

| 场景 | 存储 | 代价 |
|---|---|---|
| 单机演示 / 单次排障回溯 | **memory（当前）** | 重启或 `expose off` 重建即清空；最多留 5000 条 trace |
| 需要跨重启保留 1–3 天 | badger（`SPAN_STORAGE_TYPE=badger` + volume） | 多一份磁盘 IO，`mem_limit` 建议提到 512m |
| 周级保留 / 大体量检索 | ES / Cassandra | 单机编排不再适用，需独立机器 |

### 12.3 怎么看链路

```bash
bash scripts/ops.sh expose on                     # 端口绑定到 127.0.0.1
ssh -N -L 16686:127.0.0.1:16686 <user>@<VM_IP>    # 本地建隧道
# 浏览器打开 http://127.0.0.1:16686 ，Service 选 im-api / msg.rpc
```

验证一条链路是否连通：

```bash
docker compose logs --tail=50 im-api | grep trace=     # 日志里的 trace= 就是 Jaeger 的 traceID
```

### 12.4 注意事项

- Jaeger 不可用时**不影响业务启动**（OTLP 是 lazy dial），各服务只会持续打 `[otel] error` 日志；
- 改 `.env` 里的 `OTEL_*` 后必须重建对应容器（entrypoint 才会重新渲染模板）：`docker compose up -d --force-recreate im-api msg-rpc msggateway`；
- 新增服务接入：在 `goim/config/<service>.yaml.tpl` 里照抄 `Telemetry` 块，改 `Name` 与采样变量即可，**无需改代码**。
