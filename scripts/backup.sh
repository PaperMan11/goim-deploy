#!/usr/bin/env bash
# 单机备份：MySQL dump + MongoDB archive + Redis RDB + RustFS 数据目录 + 部署配置。
# 建议由 cron 每日执行，并把备份目录同步到另一台机器/对象存储（异地备份）。
set -euo pipefail

cd "$(dirname "$0")/.."

if docker compose version >/dev/null 2>&1; then
  DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  DC=(docker-compose)
else
  echo "未找到 docker compose / docker-compose" >&2
  exit 1
fi

if [ ! -f .env ]; then
  echo "缺少 .env" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

BACKUP_ROOT="${BACKUP_ROOT:-./backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
DATA_DIR="${DATA_DIR:-./data}"
STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="${BACKUP_ROOT}/${STAMP}"

mkdir -p "$DEST"
chmod 700 "$DEST"

echo "==> 备份到 $DEST"

echo "  - MySQL"
"${DC[@]}" exec -T mysql sh -c \
  'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers --events --databases "$MYSQL_DATABASE"' \
  | gzip > "$DEST/mysql-${MYSQL_DATABASE}.sql.gz"

echo "  - MongoDB"
"${DC[@]}" exec -T mongo mongodump \
  --uri "mongodb://${MONGO_USER}:${MONGO_PASSWORD}@127.0.0.1:27017/?authSource=admin" \
  --archive --gzip > "$DEST/mongo-goim.archive.gz"

echo "  - Redis"
"${DC[@]}" exec -T redis sh -c \
  'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" SAVE >/dev/null && cat /data/dump.rdb' \
  > "$DEST/redis-dump.rdb"

echo "  - RustFS 数据目录"
if [ -d "${DATA_DIR}/rustfs" ]; then
  # 直接打包是崩溃一致快照；RustFS 运行中写入的极少量对象可能不在本次备份内。
  # 需要严格一致性时请改用 rc mirror（见 README「备份与恢复」）。
  tar -C "${DATA_DIR}/rustfs" -czf "$DEST/rustfs-data.tar.gz" .
fi

echo "  - 部署配置"
tar -czf "$DEST/deploy-config.tar.gz" \
  .env docker-compose.yml .env.example \
  goim business web nginx init scripts \
  --exclude='nginx/certs/*.pem' 2>/dev/null || true

echo "  - 清理超过 ${RETENTION_DAYS} 天的旧备份"
if [ -d "$BACKUP_ROOT" ]; then
  find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +"$RETENTION_DAYS" -exec rm -rf {} +
fi

if [ -n "${BACKUP_RCLONE_REMOTE:-}" ] && command -v rclone >/dev/null 2>&1; then
  echo "  - 上传到 ${BACKUP_RCLONE_REMOTE}"
  rclone copy "$DEST" "${BACKUP_RCLONE_REMOTE}/${STAMP}" --transfers 4
fi

echo "==> 备份完成：$DEST"
