#!/usr/bin/env bash
# 单机恢复：从 backups/<时间戳> 还原 MySQL / MongoDB / Redis / RustFS。
#
# 用法：
#   bash scripts/restore.sh <备份目录>               # 恢复全部 4 项
#   bash scripts/restore.sh <备份目录> --only mysql  # 只恢复 MySQL
#   bash scripts/restore.sh <备份目录> --dry-run     # 只打印要做的事，不执行
#
# 重要：
#   - 恢复脚本本身【不备份】当前 data/，但执行前会先做一次原地备份（data/_pre-restore-<时间戳>/）
#   - MySQL / MongoDB 是【逻辑导入】（从 dump / archive 重放），不是直接覆盖 data/ 目录
#   - Redis 是覆盖 data/redis/dump.rdb + 重启容器
#   - RustFS 是覆盖 data/rustfs/ + 重启容器
#   - etcd / Kafka 当前 backup.sh 未备份，恢复时跳过（输出警告）
#
set -euo pipefail

cd "$(dirname "$0")/.."

# ---------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------
DRY_RUN=0
ONLY=()
BACKUP_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)    DRY_RUN=1; shift ;;
    --only)       shift; while [ $# -gt 0 ] && [[ ! "$1" == --* ]]; do ONLY+=("$1"); shift; done ;;
    *)            BACKUP_DIR="$1"; shift ;;
  esac
done

die() { echo "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：bash scripts/restore.sh <备份目录> [--dry-run] [--only mysql|mongo|redis|rustfs]

示例：
  bash scripts/restore.sh backups/20261210-020000
  bash scripts/restore.sh backups/20261210-020000 --only mysql --only redis
  bash scripts/restore.sh backups/20261210-020000 --dry-run
EOF
}

[ -n "$BACKUP_DIR" ] || { usage; exit 1; }
[ "$BACKUP_DIR" = "-h" ] || [ "$BACKUP_DIR" = "--help" ] && { usage; exit 0; }
[ -d "$BACKUP_DIR" ] || die "备份目录不存在：$BACKUP_DIR"
BACKUP_DIR="$(realpath "$BACKUP_DIR")"

if [ "${#ONLY[@]}" -gt 0 ]; then
  for t in "${ONLY[@]}"; do
    case "$t" in mysql | mongo | redis | rustfs) ;;
      *) die "--only 只接受 mysql | mongo | redis | rustfs，当前：$t" ;;
    esac
  done
fi

echo "==> 备份目录：$BACKUP_DIR"
[ "$DRY_RUN" -eq 1 ] && echo "    （--dry-run 模式，不执行任何写入）"

# ---------------------------------------------------------------
# Docker Compose 探测
# ---------------------------------------------------------------
DC=()
if docker compose version >/dev/null 2>&1; then
  DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  DC=(docker-compose)
fi
if [ "${#DC[@]}" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  die "未找到 docker compose / docker-compose"
elif [ "${#DC[@]}" -eq 0 ] && [ "$DRY_RUN" -eq 1 ]; then
  echo "  ⚠️  dry-run 模式跳过 compose 探测（仅打印命令）"
fi

[ -f .env ] || die "缺少 .env"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

DATA_DIR="${DATA_DIR:-./data}"

# 要停掉的上层业务（防止恢复过程中写入冲突）
GOIM_APPS=(auth-rpc conversation-rpc group-rpc msg-rpc relation-rpc user-rpc third-rpc im-api msggateway msgtransfer push cron)
BUSINESS_APPS=(business-api business-cron)
ACCESS_APPS=(nginx)
ALL_UPSTREAM=("${GOIM_APPS[@]}" "${BUSINESS_APPS[@]}" "${ACCESS_APPS[@]}")

# ---------------------------------------------------------------
# 辅助函数
# ---------------------------------------------------------------
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  [dry-run] $*"
    return 0
  fi
  echo "  $*"
  "$@"
}

pre_snapshot_dir() {
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  echo "${DATA_DIR}/_pre-restore-${stamp}"
}

# 确认要恢复的项目在备份目录里存在；不存在返回非 0（供调用方决定跳过还是失败）
have() { [ -e "$1" ]; }

# ---------------------------------------------------------------
# 1. 前置：停上层业务 + 自身数据快照
# ---------------------------------------------------------------
echo
echo "==> 停掉上层业务（防止恢复过程中写入冲突）"
run "${DC[@]}" stop "${ALL_UPSTREAM[@]}"

echo
if [ "$DRY_RUN" -eq 0 ]; then
  SNAPSHOT_DIR="$(pre_snapshot_dir)"
  echo "==> 对当前 data/ 做一份快照到 $SNAPSHOT_DIR（防止手误）"
  mkdir -p "$SNAPSHOT_DIR"
  for d in etcd mongo mysql redis kafka rustfs; do
    if [ -d "${DATA_DIR}/$d" ]; then
      cp -a "${DATA_DIR}/$d" "${SNAPSHOT_DIR}/$d"
    fi
  done
else
  echo "==> 跳过 data/ 快照（dry-run）"
fi

# ---------------------------------------------------------------
# 2. 恢复项 逐个处理
# ---------------------------------------------------------------
restore_mysql() {
  local target="$BACKUP_DIR/mysql-${MYSQL_DATABASE}.sql.gz"
  if ! have "$target"; then
    echo "  ⚠️  未找到 MySQL 备份：$target（跳过）"
    return 0
  fi
  echo
  echo "==> 恢复 MySQL：$target"
  # 逻辑导入：不停 mysql 容器本身，但需要先清库（避免主键冲突）
  run "${DC[@]}" exec -T mysql sh -c \
    'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS \`$MYSQL_DATABASE\`; CREATE DATABASE \`$MYSQL_DATABASE\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;"'
  # 管道导入，避免宿主机 gunzip 写临时文件
  if [ "$DRY_RUN" -eq 0 ]; then
    gunzip -c "$target" | "${DC[@]}" exec -T mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"'
  else
    echo "  [dry-run] gunzip -c $target | docker compose exec -T mysql mysql ..."
  fi
}

restore_mongo() {
  local target="$BACKUP_DIR/mongo-goim.archive.gz"
  if ! have "$target"; then
    echo "  ⚠️  未找到 MongoDB 备份：$target（跳过）"
    return 0
  fi
  echo
  echo "==> 恢复 MongoDB：$target"
  # mongorestore 在线导入（--drop 先清现有集合）
  if [ "$DRY_RUN" -eq 0 ]; then
    "${DC[@]}" exec -T mongo mongorestore \
      --uri "mongodb://${MONGO_USER}:${MONGO_PASSWORD}@127.0.0.1:27017/?authSource=admin" \
      --archive --gzip --drop \
      < "$target"
  else
    echo "  [dry-run] mongorestore ... < $target"
  fi
}

restore_redis() {
  local target="$BACKUP_DIR/redis-dump.rdb"
  if ! have "$target"; then
    echo "  ⚠️  未找到 Redis 备份：$target（跳过）"
    return 0
  fi
  echo
  echo "==> 恢复 Redis：$target"
  run "${DC[@]}" stop redis
  # 覆盖容器内 /data/dump.rdb 最稳（跟 backup.sh 里拿的位置完全一致）
  # 先把旧 rdb（如果有）改名备份
  if [ "$DRY_RUN" -eq 0 ]; then
    "${DC[@]}" cp "$target" redis:/data/dump.rdb
    run "${DC[@]}" start redis
  else
    echo "  [dry-run] docker compose cp $target redis:/data/dump.rdb"
    run "${DC[@]}" start redis
  fi
}

restore_rustfs() {
  local target="$BACKUP_DIR/rustfs-data.tar.gz"
  if ! have "$target"; then
    echo "  ⚠️  未找到 RustFS 备份：$target（跳过）"
    return 0
  fi
  echo
  echo "==> 恢复 RustFS 数据目录：$target"
  run "${DC[@]}" stop rustfs
  if [ "$DRY_RUN" -eq 0 ]; then
    # 清空旧目录（保留目录本身和权限），再把 tar 解进去
    # RustFS 镜像内以 uid 10001 运行，目录属主要对齐
    find "${DATA_DIR}/rustfs" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    tar -xzf "$target" -C "${DATA_DIR}/rustfs"
    chown -R 10001:10001 "${DATA_DIR}/rustfs"
  else
    echo "  [dry-run] rm -rf ${DATA_DIR}/rustfs/*; tar -xzf $target -C ${DATA_DIR}/rustfs; chown 10001"
  fi
  run "${DC[@]}" start rustfs
}

echo
echo "========================================="
echo "开始恢复"
echo "========================================="

if [ "${#ONLY[@]}" -eq 0 ]; then
  echo "（未指定 --only，恢复全部 4 项）"
  restore_mysql
  restore_mongo
  restore_redis
  restore_rustfs
  echo
  echo "⚠️  etcd / Kafka 当前 backup.sh 未备份，本次跳过。若需恢复请另行处理："
  echo "    etcd ：etcdctl snapshot save/restore"
  echo "    Kafka：停止后 tar data/kafka 整体目录"
else
  for t in "${ONLY[@]}"; do
    case "$t" in
      mysql)  restore_mysql ;;
      mongo)  restore_mongo ;;
      redis)  restore_redis ;;
      rustfs) restore_rustfs ;;
    esac
  done
fi

# ---------------------------------------------------------------
# 3. 收尾：等中间件起来 + 启上层业务 + 健康检查
# ---------------------------------------------------------------
echo
echo "==> 拉起上层业务"
run "${DC[@]}" start "${ALL_UPSTREAM[@]}"

echo
if [ "$DRY_RUN" -eq 0 ]; then
  echo "==> 等待健康检查（120s 内所有服务 healthy）"
  if "${DC[@]}" up -d --wait --timeout 120 \
       etcd redis mongo mysql kafka rustfs \
       "${ALL_UPSTREAM[@]}" >/dev/null 2>&1; then
    echo "全部健康"
  else
    echo "⚠️  部分服务 120s 内未 healthy，检查日志：bash scripts/ops.sh logs <服务>" >&2
  fi
  echo
  echo "==> 恢复完成；若回退想撤销本次恢复，可："
  echo "    bash scripts/ops.sh stop etcd redis mongo mysql kafka rustfs"
  echo "    rm -rf data/etcd data/mongo data/mysql data/redis data/kafka data/rustfs"
  echo "    cp -a data/_pre-restore-*/etcd data/"   # 按实际快照目录替换
  echo "    bash scripts/ops.sh start etcd redis mongo mysql kafka rustfs"
else
  echo "==> dry-run 结束，未执行任何写入"
fi
