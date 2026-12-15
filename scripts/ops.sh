#!/usr/bin/env bash
# goim 单机运维脚本：状态查看、服务启停、单服务升级、日志、健康巡检。
# 用法见 `bash scripts/ops.sh help`；所有操作都在 goim-deploy 目录下执行。
set -euo pipefail

cd "$(dirname "$0")/.."

DC=()
if docker compose version >/dev/null 2>&1; then
  DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  DC=(docker-compose)
fi

require_docker() {
  if [ "${#DC[@]}" -eq 0 ]; then
    echo "未找到 docker compose / docker-compose，请先安装 Docker Compose v2" >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "无法访问 Docker：请确认 Docker 已启动，且当前用户在 docker 组（或改用 sudo 执行）" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# 服务分组（与 docker-compose.yml 保持一致）
# ---------------------------------------------------------------------------
MIDDLEWARE=(etcd redis mongo mysql kafka rustfs)
OBSERVABILITY=(jaeger)
GOIM_RPC=(auth-rpc conversation-rpc group-rpc msg-rpc relation-rpc user-rpc third-rpc)
GOIM_APP=(im-api msggateway msgtransfer push cron)
BUSINESS=(business-api business-cron)
ACCESS=(nginx)
ONESHOT=(kafka-init rustfs-init business-migrate)
ALL_SERVICES=("${MIDDLEWARE[@]}" "${OBSERVABILITY[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}" "${ONESHOT[@]}")

usage() {
  cat <<'EOF'
goim 单机运维脚本

用法：bash scripts/ops.sh <命令> [参数]

命令：
  status                总览：容器状态、异常计数、一次性任务退出码、资源占用
  list                  按分组列出服务名
  start [服务...]       启动全部，或指定服务
  stop [服务...]        停止全部，或指定服务（保留容器）
  restart [服务...]     重启全部，或指定服务
  logs <服务> [参数]    查看日志，默认 --tail=200；附加参数透传（如 -f）
  upgrade <服务...>     单服务升级：重建共享镜像后只替换目标容器，不动依赖
  upgrade-all           全量升级：先备份，再走 deploy.sh
  health                健康巡检，存在异常时返回非 0
  doctor                部署前置自检（.env / 证书 / 磁盘 / ulimit / 内核参数）
  backup                执行一次备份（scripts/backup.sh）
  expose on             临时暴露中间件与 jaeger 端口到宿主机 127.0.0.1
  expose off            收回端口（重建中间件容器，数据不丢；jaeger 历史 trace 会清空）
  connect <中间件>      打印连接参数、隧道命令与 GUI 客户端连法（etcd|redis|mongo|mysql|kafka|rustfs）
  exec <服务> <命令...> 在容器内执行命令
  pull                  拉取中间件镜像
  down [--volumes]      删除容器与网络（保留数据目录）
  help                  显示本帮助

示例：
  bash scripts/ops.sh status
  bash scripts/ops.sh logs business-api -f
  bash scripts/ops.sh restart nginx
  bash scripts/ops.sh upgrade msggateway
EOF
}

die() { echo "$*" >&2; exit 2; }

resolve_services() {
  local svc
  for svc in "$@"; do
    if ! printf '%s\n' "${ALL_SERVICES[@]}" | grep -qx -- "$svc"; then
      echo "未知服务：$svc（可用：bash scripts/ops.sh list）" >&2
      exit 2
    fi
  done
}

# 源码构建出的镜像由哪个服务声明 build（compose 里只声明一次，避免重复编译）
builder_for() {
  case "$1" in
    auth-rpc | conversation-rpc | group-rpc | msg-rpc | relation-rpc | user-rpc | third-rpc | im-api | msggateway | msgtransfer | push | cron)
      echo im-api
      ;;
    business-api | business-cron | business-migrate)
      echo business-api
      ;;
    nginx)
      echo nginx
      ;;
    *)
      echo ""
      ;;
  esac
}

container_state() {
  local cid="$1"
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo unknown
}

# ---------------------------------------------------------------------------
# 命令实现
# ---------------------------------------------------------------------------
cmd_status() {
  echo "==> 容器状态"
  "${DC[@]}" ps
  echo
  echo "==> 异常汇总"
  local bad=0 svc cid state
  for svc in "${MIDDLEWARE[@]}" "${OBSERVABILITY[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}"; do
    cid="$("${DC[@]}" ps -q "$svc" 2>/dev/null | head -n1 || true)"
    if [ -z "$cid" ]; then
      printf '  [--] %-20s 未运行\n' "$svc"
      bad=$((bad + 1))
      continue
    fi
    state="$(container_state "$cid")"
    case "$state" in
      healthy | running) ;;
      *)
        printf '  [!!] %-20s %s\n' "$svc" "$state"
        bad=$((bad + 1))
        ;;
    esac
  done
  if [ "$bad" -eq 0 ]; then
    echo "  全部正常（healthy/running）"
  fi
  echo
  echo "==> 一次性任务退出码"
  local cid2
  for svc in "${ONESHOT[@]}"; do
    cid2="$("${DC[@]}" ps -a -q "$svc" 2>/dev/null | head -n1 || true)"
    [ -n "$cid2" ] || {
      printf '  %-20s 未创建\n' "$svc"
      continue
    }
    printf '  %-20s %s\n' "$svc" "$(docker inspect -f 'exit={{.State.ExitCode}}' "$cid2")"
  done
  echo
  echo "==> 资源占用"
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' \
    $("${DC[@]}" ps -q) 2>/dev/null || echo "  （无运行中的容器）"
}

cmd_list() {
  printf '中间件      : %s\n' "${MIDDLEWARE[*]}"
  printf '可观测性    : %s\n' "${OBSERVABILITY[*]}"
  printf 'goim RPC    : %s\n' "${GOIM_RPC[*]}"
  printf 'goim 应用   : %s\n' "${GOIM_APP[*]}"
  printf 'business    : %s\n' "${BUSINESS[*]}"
  printf '接入层      : %s\n' "${ACCESS[*]}"
  printf '一次性任务  : %s\n' "${ONESHOT[*]}"
}

cmd_start() {
  if [ $# -eq 0 ]; then
    echo "==> 启动全部服务"
    "${DC[@]}" start
    return
  fi
  resolve_services "$@"
  echo "==> 启动：$*"
  "${DC[@]}" start "$@"
}

cmd_stop() {
  if [ $# -eq 0 ]; then
    echo "==> 停止全部服务（保留容器与数据）"
    "${DC[@]}" stop
    return
  fi
  resolve_services "$@"
  echo "==> 停止：$*"
  "${DC[@]}" stop "$@"
}

cmd_restart() {
  if [ $# -eq 0 ]; then
    echo "==> 重启全部服务"
    "${DC[@]}" restart
    return
  fi
  resolve_services "$@"
  echo "==> 重启：$*"
  "${DC[@]}" restart "$@"
}

cmd_logs() {
  local svc="${1:-}"
  [ -n "$svc" ] || die "用法：bash scripts/ops.sh logs <服务> [-f] [--tail=N]"
  shift
  resolve_services "$svc"
  if [ $# -eq 0 ]; then
    "${DC[@]}" logs --tail=200 "$svc"
  else
    "${DC[@]}" logs "$@" "$svc"
  fi
}

cmd_upgrade() {
  [ $# -gt 0 ] || die "用法：bash scripts/ops.sh upgrade <服务>..."
  resolve_services "$@"

  local built=" " targets=() svc builder
  for svc in "$@"; do
    if printf '%s\n' "${ONESHOT[@]}" | grep -qx -- "$svc"; then
      echo "跳过 $svc：一次性任务不参与容器替换（需要时用 docker compose run --rm $svc）" >&2
      continue
    fi
    builder="$(builder_for "$svc")"
    if [ -z "$builder" ]; then
      echo "跳过 $svc：中间件/一次性任务不通过源码构建升级" >&2
      continue
    fi
    if [[ "$built" == *" $builder "* ]]; then
      continue
    fi
    echo "==> 构建镜像（$builder 的 build 定义，产出供同类服务共用）"
    COMPOSE_PARALLEL_LIMIT=1 "${DC[@]}" build "$builder"
    built+="$builder "
    targets+=("$svc")
  done

  [ "${#targets[@]}" -gt 0 ] || die "没有可升级的服务（目标全部是中间件或一次性任务）"

  echo "==> 仅替换目标容器：${targets[*]}"
  "${DC[@]}" up -d --no-deps --force-recreate "${targets[@]}"
  echo "==> 等待就绪"
  sleep 3
  "${DC[@]}" ps "${targets[@]}"
}

cmd_upgrade_all() {
  echo "==> 升级前备份"
  bash scripts/backup.sh
  echo "==> 全量重建并启动（2 vCPU 串行构建）"
  COMPOSE_PARALLEL_LIMIT=1 bash scripts/deploy.sh
}

cmd_health() {
  local fail=0 svc cid state
  echo "==> 健康巡检"
  for svc in "${MIDDLEWARE[@]}" "${OBSERVABILITY[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}"; do
    cid="$("${DC[@]}" ps -q "$svc" 2>/dev/null | head -n1 || true)"
    if [ -z "$cid" ]; then
      printf '  [--] %-20s 未运行\n' "$svc"
      fail=1
      continue
    fi
    state="$(container_state "$cid")"
    case "$state" in
      healthy | running) printf '  [ok] %-20s %s\n' "$svc" "$state" ;;
      *)
        printf '  [!!] %-20s %s\n' "$svc" "$state"
        fail=1
        ;;
    esac
  done

  for svc in "${ONESHOT[@]}"; do
    cid="$("${DC[@]}" ps -a -q "$svc" 2>/dev/null | head -n1 || true)"
    [ -n "$cid" ] || continue
    local code
    code="$(docker inspect -f '{{.State.ExitCode}}' "$cid" 2>/dev/null || echo 1)"
    if [ "$code" != "0" ]; then
      printf '  [!!] %-20s 一次性任务 exit=%s\n' "$svc" "$code"
      fail=1
    fi
  done

  if [ "$fail" -ne 0 ]; then
    echo "存在异常：用 'bash scripts/ops.sh logs <服务>' 查看原因" >&2
    return 1
  fi
  echo "全部正常"
}

cmd_doctor() {
  local problems=0
  check_ok() { printf '  [ok] %s\n' "$1"; }
  check_bad() {
    printf '  [!!] %s\n' "$1"
    problems=$((problems + 1))
  }

  echo "==> 运行环境"
  if docker info >/dev/null 2>&1; then check_ok "Docker 可访问"; else check_bad "Docker 不可访问"; fi
  if [ "${#DC[@]}" -gt 0 ]; then check_ok "Compose：${DC[*]}"; else check_bad "缺少 docker compose"; fi

  echo "==> 配置文件"
  if [ -f .env ]; then
    check_ok ".env 存在"
    if grep -qE '^[A-Z_]+=CHANGE_ME_' .env; then
      check_bad ".env 中仍有 CHANGE_ME_* 占位符"
    else
      check_ok ".env 无占位符残留"
    fi
  else
    check_bad "缺少 .env，先执行 scripts/init-env.sh"
  fi

  echo "==> 证书"
  local f
  for f in nginx/certs/fullchain.pem nginx/certs/privkey.pem nginx/certs/ca.crt; do
    if [ -f "$f" ]; then check_ok "$f"; else check_bad "缺少 $f"; fi
  done

  echo "==> 主机参数"
  local ulimit_n
  ulimit_n="$(ulimit -n)"
  if [ "$ulimit_n" = "unlimited" ] || [ "$ulimit_n" -ge 65535 ]; then
    check_ok "ulimit -n=$ulimit_n"
  else
    printf '  [??] ulimit -n=%s，建议 scripts/host-tuning.sh 调到 65535\n' "$ulimit_n"
  fi
  if [ "$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)" -ge 262144 ] 2>/dev/null; then
    check_ok "vm.max_map_count 已达标"
  else
    printf '  [??] vm.max_map_count 偏低，Mongo 可能起不来（scripts/host-tuning.sh）\n'
  fi

  echo "==> 磁盘"
  df -h . | tail -n 1

  if [ "$problems" -ne 0 ]; then
    echo "自检未通过：$problems 项问题" >&2
    return 1
  fi
  echo "自检通过"
}

cmd_pull() {
  echo "==> 拉取中间件镜像"
  "${DC[@]}" pull "${MIDDLEWARE[@]}"
}

cmd_exec() {
  [ $# -ge 2 ] || die "用法：bash scripts/ops.sh exec <服务> <命令...>"
  local svc="$1"
  shift
  resolve_services "$svc"
  "${DC[@]}" exec "$svc" "$@"
}

cmd_down() {
  if [ "${1:-}" = "--volumes" ] || [ "${1:-}" = "-v" ]; then
    echo "==> 删除容器、网络与卷（data/ 目录仍需手工删除）"
    "${DC[@]}" down --volumes --remove-orphans
  else
    echo "==> 删除容器与网络（保留卷与 data/）"
    "${DC[@]}" down --remove-orphans
  fi
}

# ---------------------------------------------------------------------------
# 运维端口暴露：叠加 docker-compose.ops.yml，所有端口仅绑 127.0.0.1
# ---------------------------------------------------------------------------
cmd_expose() {
  local action="${1:-}"
  case "$action" in
    on)
      echo "==> 临时暴露中间件与 jaeger 端口（仅绑 127.0.0.1）"
      "${DC[@]}" -f docker-compose.yml -f docker-compose.ops.yml up -d \
        etcd redis mongo mysql kafka rustfs jaeger
      echo
      echo "暴露端口一览："
      echo "  etcd   → 127.0.0.1:12379   容器 2379"
      echo "  redis  → 127.0.0.1:16379   容器 6379"
      echo "  mongo  → 127.0.0.1:27017   容器 27017"
      echo "  mysql  → 127.0.0.1:13306   容器 3306"
      echo "  kafka  → 127.0.0.1:9092    容器 9092"
      echo "  rustfs S3 → 127.0.0.1:19000  容器 9000"
      echo "  rustfs 控制台 → 127.0.0.1:9001  容器 9001"
      echo "  jaeger UI    → 127.0.0.1:16686 容器 16686"
      echo "  jaeger OTLP  → 127.0.0.1:4317  容器 4317（本地程序直发 span 用）"
      echo
      echo "Jaeger UI 隧道：ssh -N -L 16686:127.0.0.1:16686 <user>@<VM_IP>"
      echo "用完收回：bash scripts/ops.sh expose off"
      ;;
    off)
      echo "==> 收回暴露端口（重建中间件与 jaeger 容器，data/ 不丢；jaeger 是内存存储，历史 trace 会清空）"
      # --wait / --timeout 用于等所有目标容器变成 healthy，避免 Kafka 等慢启动被 health 误报
      # Compose v2.20+ 才支持；用 shim 探测，不支持就降级为固定 sleep
      local up_args=(-d --force-recreate etcd redis mongo mysql kafka rustfs jaeger)
      if "${DC[@]}" up --help 2>&1 | grep -q -- '--wait'; then
        up_args+=(--wait --timeout 120)
        if "${DC[@]}" up "${up_args[@]}"; then
          echo "全部中间件已回到 healthy"
        else
          echo "⚠️  等待健康检查超时（某服务 120s 内未变 healthy）；容器已重建完成，稍后 bash scripts/ops.sh health 再确认" >&2
        fi
      else
        "${DC[@]}" up -d --force-recreate etcd redis mongo mysql kafka rustfs jaeger
        echo "⚠️  当前 compose 不支持 --wait，sleep 10s 后再 bash scripts/ops.sh health 确认" >&2
        sleep 10
      fi
      ;;
    *)
      die "用法：bash scripts/ops.sh expose on|off"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 打印中间件连接参数、隧道命令与 GUI 客户端连法
# ---------------------------------------------------------------------------
cmd_connect() {
  local svc="${1:-}"
  [ -n "$svc" ] || die "用法：bash scripts/ops.sh connect <中间件>（etcd|redis|mongo|mysql|kafka|rustfs）"
  case "$svc" in
    etcd | redis | mongo | mysql | kafka | rustfs) ;;
    *) die "不支持的中间件：$svc（可用：etcd redis mongo mysql kafka rustfs）" ;;
  esac

  # 加载 .env 变量
  if [ -f .env ]; then
    set -a; # shellcheck disable=SC1091
    . ./.env; set +a
  fi

  local container=""
  if [ "${#DC[@]}" -gt 0 ]; then
    container="$("${DC[@]}" ps -q "$svc" 2>/dev/null | head -n1 || true)"
  fi
  if [ -z "$container" ]; then
    echo "⚠️  $svc 容器未运行（或未找到 docker compose）；先 bash scripts/ops.sh start $svc" >&2
  fi

  local ops_file="docker-compose.ops.yml"
  local tunnel_hint="（需先 bash scripts/ops.sh expose on，再从本地建隧道）"

  echo "====  $svc  ===="
  echo

  case "$svc" in
    mysql)
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec mysql sh -c 'mysql -u\"\$MYSQL_USER\" -p\"\$MYSQL_PASSWORD\" \"\$MYSQL_DATABASE\"'"
      echo "  bash scripts/ops.sh exec mysql sh -c 'mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -e \"SHOW DATABASES\"'"
      echo
      echo "宿主回环端口：127.0.0.1:13306"
      echo "SSH 隧道（本地 → 宿主）：$tunnel_hint"
      echo "  ssh -N -L 13306:127.0.0.1:13306 <user>@<VM_IP>"
      echo
      echo "GUI 客户端（Navicat / DataGrip / DBeaver）："
      echo "  Host       : 127.0.0.1"
      echo "  Port       : 13306"
      echo "  Username   : ${MYSQL_USER:-<MYSQL_USER>}"
      echo "  Password   : ${MYSQL_PASSWORD:-<MYSQL_PASSWORD>}"
      echo "  Database   : ${MYSQL_DATABASE:-<MYSQL_DATABASE>}"
      ;;

    mongo)
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec mongo sh -c 'mongosh -u\"\$MONGO_INITDB_ROOT_USERNAME\" -p\"\$MONGO_INITDB_ROOT_PASSWORD\" --authenticationDatabase admin'"
      echo
      echo "宿主回环端口：127.0.0.1:27017"
      echo "SSH 隧道（本地 → 宿主）：$tunnel_hint"
      echo "  ssh -N -L 27017:127.0.0.1:27017 <user>@<VM_IP>"
      echo
      echo "GUI 客户端（Studio 3T / Compass）："
      echo "  Host               : 127.0.0.1"
      echo "  Port               : 27017"
      echo "  Username           : ${MONGO_USER:-<MONGO_USER>}"
      echo "  Password           : ${MONGO_PASSWORD:-<MONGO_PASSWORD>}"
      echo "  Authentication DB  : admin  ← 必须填 admin"
      ;;

    redis)
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a \"\$REDIS_PASSWORD\"'"
      echo
      echo "宿主回环端口：127.0.0.1:16379"
      echo "SSH 隧道（本地 → 宿主）：$tunnel_hint"
      echo "  ssh -N -L 16379:127.0.0.1:16379 <user>@<VM_IP>"
      echo
      echo "GUI 客户端（Redis Insight / Another Redis Desktop Manager）："
      echo "  Host    : 127.0.0.1"
      echo "  Port    : 16379"
      echo "  Password: ${REDIS_PASSWORD:-<REDIS_PASSWORD>}"
      echo "  Username: （留空）"
      ;;

    etcd)
      echo "（无认证，仅内部使用）"
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec etcd etcdctl --endpoints=http://127.0.0.1:2379 endpoint health"
      echo "  bash scripts/ops.sh exec etcd etcdctl --endpoints=http://127.0.0.1:2379 get --prefix / --keys-only"
      echo
      echo "宿主回环端口：127.0.0.1:12379"
      echo "SSH 隧道（本地 → 宿主）：$tunnel_hint"
      echo "  ssh -N -L 12379:127.0.0.1:12379 <user>@<VM_IP>"
      echo
      echo "GUI 客户端（etcdkeeper / etcd explorer）："
      echo "  Endpoint: http://127.0.0.1:12379"
      ;;

    kafka)
      echo "（无认证，PLAINTEXT 监听器）"
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list"
      echo "  bash scripts/ops.sh exec kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --all-groups --describe"
      echo
      echo "宿主回环端口：127.0.0.1:9092"
      echo "SSH 隧道（本地 → 宿主）：$tunnel_hint"
      echo "  ssh -N -L 9092:127.0.0.1:9092 <user>@<VM_IP>"
      echo
      echo "⚠️  连接前必须在【本地】加 hosts（advertised.listeners 固定为 kafka:9092）："
      echo "    127.0.0.1  kafka"
      echo "  Windows：编辑 C:\\Windows\\System32\\drivers\\etc\\hosts（需管理员）"
      echo "  Linux  ：sudo sh -c 'echo 127.0.0.1 kafka >> /etc/hosts'"
      echo
      echo "GUI 客户端（Offset Explorer / AKHQ / UI for Apache Kafka）："
      echo "  Bootstrap server: kafka:9092   ← 主机名 kafka（靠 hosts 落到隧道）"
      ;;

    rustfs)
      echo "容器内操作："
      echo "  bash scripts/ops.sh exec rustfs sh -c 'curl -s http://127.0.0.1:9000/health/ready'"
      echo "  bash scripts/ops.sh exec rustfs sh -c 'mc alias set local http://127.0.0.1:9000 \"\$RUSTFS_ACCESS_KEY\" \"\$RUSTFS_SECRET_KEY\" && mc ls local'"
      echo
      echo "宿主回环端口："
      echo "  S3 API      : 127.0.0.1:19000"
      echo "  Web 控制台  : 127.0.0.1:9001   （主文件已只绑 127.0.0.1，隧道可选）"
      echo
      echo "SSH 隧道（本地 → 宿主）："
      echo "  ssh -N -L 19000:127.0.0.1:19000 -L 9001:127.0.0.1:9001 <user>@<VM_IP>"
      echo
      echo "GUI 客户端："
      echo "  控制台浏览器  : http://127.0.0.1:9001  登录用 RUSTFS_ACCESS_KEY / RUSTFS_SECRET_KEY"
      echo "  S3 客户端(mc) : mc alias set ops http://127.0.0.1:19000 ${RUSTFS_ACCESS_KEY:-<RUSTFS_ACCESS_KEY>} ${RUSTFS_SECRET_KEY:-<RUSTFS_SECRET_KEY>}"
      echo "  S3 客户端(aws): aws s3 --endpoint-url=http://127.0.0.1:19000 ls s3://"
      echo "  预签名 URL 验证不要走这个端口（Host 会变），直接用线上 https://files.<域名>/"
      ;;
  esac

  echo
  echo "ops 文件：$ops_file（叠加它只影响中间件端口，不动应用）"
}

# ---------------------------------------------------------------------------
main() {
  local cmd="${1:-help}"
  if [ $# -gt 0 ]; then
    shift
  fi

  case "$cmd" in
    help | -h | --help) usage; return 0 ;;
    list | ls) cmd_list; return 0 ;;
    doctor) cmd_doctor; return 0 ;;
    # connect 不强制要求 Docker（容器没跑也能打印静态连接参数）
    connect)
      cmd_connect "$@"
      return 0
      ;;
    status | start | stop | restart | logs | upgrade | upgrade-all | health | backup | expose | exec | pull | down) ;;
    *)
      echo "未知命令：$cmd" >&2
      echo >&2
      usage >&2
      exit 2
      ;;
  esac

  require_docker

  case "$cmd" in
    status) cmd_status "$@" ;;
    start) cmd_start "$@" ;;
    stop) cmd_stop "$@" ;;
    restart) cmd_restart "$@" ;;
    logs) cmd_logs "$@" ;;
    upgrade) cmd_upgrade "$@" ;;
    upgrade-all) cmd_upgrade_all ;;
    health) cmd_health ;;
    backup) bash scripts/backup.sh ;;
    expose) cmd_expose "$@" ;;
    exec) cmd_exec "$@" ;;
    pull) cmd_pull ;;
    down) cmd_down "$@" ;;
  esac
}

main "$@"
