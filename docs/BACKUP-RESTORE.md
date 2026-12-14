# 备份与恢复

> 本文说明 goim 单机部署的备份与恢复策略。备份脚本是 `scripts/backup.sh`，恢复脚本是 `scripts/restore.sh`。  
> **上线前必须至少演练一次从备份恢复到另一台机器**——否则备份文件躺在磁盘上就是一堆不可信的文件。

## 1. 备份什么

| 中间件 | 备份方式 | 文件名 | 一致性 |
|---|---|---|---|
| MySQL（business 库） | `mysqldump --single-transaction` 逻辑导出 | `mysql-<MYSQL_DATABASE>.sql.gz` | **严格一致**（单事务快照） |
| MongoDB | `mongodump --archive --gzip` 逻辑导出 | `mongo-goim.archive.gz` | **严格一致**（mongodump 的 archive 模式自带 fsync 锁） |
| Redis | `redis-cli SAVE` → 导出 `/data/dump.rdb` | `redis-dump.rdb` | **严格一致**（SAVE 阻塞写入直到落盘） |
| RustFS 对象存储 | `tar -C data/rustfs -czf` 物理目录快照 | `rustfs-data.tar.gz` | **崩溃一致**（运行中直接打包，极少量正在上传的对象可能不在本次备份内） |
| 部署配置 | 打包 `.env`、`docker-compose.yml`、Dockerfile、脚本、nginx 模板等 | `deploy-config.tar.gz` | 静态文件，随时一致 |

> etcd 和 Kafka **当前 backup.sh 不备份**——这两个中间件的数据恢复请见本文第 4 节。

## 2. 备份

### 2.1 手动执行

```bash
cd /opt/goim-all/goim-deploy
bash scripts/backup.sh
```

输出到 `backups/<YYYYMMDD-HHMMSS>/`，目录权限 `700`。脚本完成后会打印完整路径，例如：

```
==> 备份到 backups/20261214-030000
  - MySQL
  - MongoDB
  - Redis
  - RustFS 数据目录
  - 部署配置
  - 清理超过 14 天的旧备份
==> 备份完成：backups/20261214-030000
```

### 2.2 定时备份

建议加入 crontab（每天凌晨 3:30，业务低峰）：

```bash
sudo crontab -e
```

```cron
30 3 * * * cd /opt/goim-all/goim-deploy && bash scripts/backup.sh >> backups/backup.log 2>&1
```

日志滚动：`logrotate -f /etc/logrotate.d/goim-backup` 或直接用下面的极简配置：

```bash
sudo tee /etc/logrotate.d/goim-backup >/dev/null <<'EOF'
/opt/goim-all/goim-deploy/backups/backup.log {
  daily
  rotate 14
  compress
  missingok
  notifempty
}
EOF
```

### 2.3 异地备份（强烈建议）

单机部署时，**本机备份文件和数据在同一块磁盘上**——磁盘损坏等于全部丢失。配置 rclone 同步到另一台机器或对象存储：

```bash
# 1) 安装 rclone
curl https://rclone.org/install.sh | sudo bash

# 2) 配置远端（示例：S3 兼容的 RustFS 本身、或另一台服务器）
rclone config create rustfs-remote s3 \
  provider=Other \
  endpoint=https://files.yourdomain.com \
  access_key_id=<你的 S3 AccessKey> \
  secret_access_key=<你的 S3 SecretKey> \
  no_check_bucket=true
```

然后在 `.env` 里加：

```bash
BACKUP_RCLONE_REMOTE=rustfs-remote:goim-backups
```

backup.sh 会自动把每次备份上传到 `rustfs-remote:goim-backups/<时间戳>/`。

### 2.4 备份保留策略

`.env` 里可调：

```bash
BACKUP_RETENTION_DAYS=14       # 默认 14 天，超过自动清理
BACKUP_ROOT=./backups         # 默认 backups/
DATA_DIR=./data               # 默认 data/
```

## 3. 恢复

### 3.1 恢复前准备

**1. 确认备份可用**：在 VM 上先跑一次 dry-run

```bash
bash scripts/restore.sh backups/20261214-030000 --dry-run
```

脚本会打印要做的事但不执行——如果输出里有 `⚠️ 未找到 ... 备份`，说明该中间件在这份备份里缺失。

**2. 确认 `.env` 存在**：恢复脚本会读 `.env` 拿到 MySQL root 密码、Mongo 连接串、Redis 密码等。

**3. 原地快照会自动做**：restore.sh 会在动手之前，把当前 `data/` 下各中间件目录完整复制到 `data/_pre-restore-<时间戳>/`——万一恢复错了还能 `cp -a` 回去。**快照目录要占磁盘空间**，至少预留一份 data/ 的空间。

### 3.2 一键恢复全部四项

```bash
bash scripts/restore.sh backups/20261214-030000
```

脚本自动做这些事：

```
停掉 12 个 goim 业务进程（防止写入冲突）
对当前 data/ 做原地快照 data/_pre-restore-<时间戳>/
MySQL    → 先 DROP DATABASE 再 CREATE DATABASE 再管道导入 .sql.gz
MongoDB  → mongorestore --drop --gzip --archive < .archive.gz
Redis    → 停 redis → docker compose cp 覆盖 /data/dump.rdb → 启动
RustFS   → 停 rustfs → 清空 data/rustfs → tar 解包 → chown 10001 → 启动
（跳过 etcd / Kafka，输出警告）
拉起所有业务进程
等待 120s 内全部 healthy
```

**关键**：恢复 MySQL / MongoDB 时**不会停中间件本身**，只停业务进程；Redis / RustFS 因为要覆盖数据目录需要短暂停机（秒级）。

### 3.3 只恢复某一项（单挑）

```bash
# 只恢复 MySQL（业务代码改坏了数据，想保留 Redis / 对象存储）
bash scripts/restore.sh backups/20261214-030000 --only mysql

# 同时恢复 Redis 和 RustFS（例如这两个被误清）
bash scripts/restore.sh backups/20261214-030000 --only redis --only rustfs
```

只恢复 MySQL 时，MongoDB / Redis / RustFS 容器本身不会被触碰，原地快照仍然会做（只为被恢复的那一项）。

### 3.4 restore.sh 内部策略表

| 中间件 | 恢复方式 | 停什么 | 回滚方式（如果恢复后还不行） |
|---|---|---|---|
| MySQL | `DROP DATABASE` → `CREATE DATABASE` → `gunzip -c <sql.gz> \| mysql` | 业务进程（12 个 goim + nginx） | `docker compose exec mysql mysql -e "DROP DATABASE ...; CREATE DATABASE ..."` 后手动导入新备份 |
| MongoDB | `mongorestore --archive --gzip --drop` | 业务进程 | `mongorestore --archive --gzip --drop < 另一份备份` |
| Redis | `stop redis` → `compose cp <rdb> redis:/data/dump.rdb` → `start redis` | redis 容器 | `compose cp` 回退快照目录里的 rdb |
| RustFS | `stop rustfs` → 清空目录 → 解 tar → `chown 10001` → `start rustfs` | rustfs 容器 | 从快照目录 cp 回去 |

### 3.5 恢复后验证

```bash
# 1. 健康检查
bash scripts/ops.sh health

# 2. MySQL：表数量 + 关键表数据量
bash scripts/ops.sh exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE" -e "SHOW TABLES; SELECT COUNT(*) FROM users;"'

# 3. MongoDB：集合列表
bash scripts/ops.sh exec mongo sh -c 'mongosh --quiet -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --eval "db.getMongo().getDBNames()"'

# 4. Redis：ping + 关键 key 存在
bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" ping'

# 5. RustFS：列出 bucket
bash scripts/ops.sh exec rustfs sh -c 'mc alias set local http://127.0.0.1:9000 "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" && mc ls local'

# 6. 全链路冒烟（发一条消息）
# 用 goim-web-chat 发一条消息，再拉回来
```

## 4. etcd / Kafka 的手动恢复（backup.sh 未覆盖）

这两个中间件当前没有纳入 backup.sh，但数据丢失会导致服务异常。恢复靠各自的官方工具。

### 4.1 etcd

备份（在 etcd 运行时执行，**不要停服务**）：

```bash
ETCD_DATA_DIR=/opt/goim-all/goim-deploy/data/etcd
SNAPSHOT=/tmp/etcd-snapshot.db

docker compose exec etcd etcdctl \
  --endpoints=http://127.0.0.1:2379 \
  snapshot save /tmp/etcd-snapshot.db

# 把快照拷出来
docker cp goim-deploy-etcd-1:/tmp/etcd-snapshot.db backups/<时间戳>/etcd-snapshot.db
```

恢复（**必须停 etcd**）：

```bash
bash scripts/ops.sh stop etcd
# 清空旧数据
sudo rm -rf data/etcd/*
# 用快照重建数据目录
docker compose run --rm etcd etcdctl snapshot restore \
  --data-dir /etcd-data \
  --name goim-deploy \
  --initial-cluster goim-deploy=http://127.0.0.1:2380 \
  --initial-cluster-token goim-deploy-etcd \
  --initial-advertise-peer-urls http://127.0.0.1:2380 \
  backups/<时间戳>/etcd-snapshot.db
# 把恢复出来的文件拷到宿主机 data/etcd
docker cp goim-deploy-etcd-run-*/etcd-data/. data/etcd/
# 修正属主
sudo chown -R $(whoami):$(whoami) data/etcd
bash scripts/ops.sh start etcd
bash scripts/ops.sh exec etcd etcdctl --endpoints=http://127.0.0.1:2379 endpoint health
```

> compose 里 etcd 的 `--name`、`--initial-cluster-token` 是固定的（`docker-compose.yml` 第 89-95 行），恢复时必须**完全一致**，否则 peer 校验失败。

### 4.2 Kafka（KRaft 模式）

备份（**停 Kafka**，因为 KRaft 元数据和日志要一起打包）：

```bash
bash scripts/ops.sh stop kafka
tar -C data/kafka -czf backups/<时间戳>/kafka-data.tar.gz .
bash scripts/ops.sh start kafka
```

恢复（**停 Kafka**）：

```bash
bash scripts/ops.sh stop kafka
sudo rm -rf data/kafka/*
tar -C data/kafka -xzf backups/<时间戳>/kafka-data.tar.gz
# KRaft 集群 ID 固定为 compose 里的 KAFKA_CLUSTER_ID（见 docker-compose.yml 第 188 行）
# 确认 data/kafka/meta.properties 里的 cluster.id 与 compose 中一致：
grep cluster.id data/kafka/meta.properties
sudo chown -R $(whoami):$(whoami) data/kafka
bash scripts/ops.sh start kafka
sleep 30
bash scripts/ops.sh exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list
```

## 5. 演练建议

| 演练项 | 频率 | 做法 |
|---|---|---|
| 从一份旧备份恢复到**另一台 VM**（全新机器） | 上线前 + 每季度一次 | 拉一份 7 天前的备份 + `.env` + 证书，在新机器上 `restore.sh`，然后跑全链路冒烟 |
| 单机恢复（同 VM） | 每月一次 | 找一个低峰时刻，先手动 `backup.sh`，再用**那份新备份** `restore.sh`，验证业务正常后再继续日常 |
| 异地备份可用性 | 每两个月一次 | `rclone ls rustfs-remote:goim-backups` 能看到最新一份备份 + 能单独下载某一个文件 |

> **演练失败的常见原因**：备份文件在远端拿不回来（权限/网络）、`.env` 密码和备份里 dump 出来的不匹配、MySQL 版本差太大导致逻辑导入报错。演练一次能提前暴露这些问题。

## 6. 常见问题

| 问题 | 解 |
|---|---|
| 备份文件很大（RustFS 对象多） | 正常，RustFS 是物理目录快照，存了多少就占多少；要严格一致性可在低峰跑 `rc mirror` 到外部存储再备份 |
| `mysqldump` 报 `Lock wait timeout` | dump 期间有大事务占锁；改到业务低峰或把 `--single-transaction` 换成大 `--lock-wait-timeout` |
| MongoDB `mongorestore` 报 `Authentication failed` | 恢复时 `.env` 里的 `MONGO_USER` / `MONGO_PASSWORD` 跟备份当时的不匹配——备份是逻辑导出，里面**不含凭据**，恢复用的是当前 `.env` 里的账号 |
| Redis 恢复后 `key` 数量少了 | 备份当时 Redis 内存里就是这个状态（RDB 只包含当时的快照）；或恢复前没停业务导致写入冲突 |
| RustFS 恢复后访问报 `SignatureDoesNotMatch` | 可能 `chown` 没做对，或容器内的 `RUSTFS_ACCESS_KEY` 跟签名时不一致 |
| `restore.sh` 报 `缺少 .env` | 从备份里的 `deploy-config.tar.gz` 解出来：`tar -xzf backups/<时间戳>/deploy-config.tar.gz -C . -- .env` |
| 恢复想撤销 | `data/_pre-restore-<时间戳>/` 里有恢复前的快照，手动 cp 回去 + 重启中间件即可 |
