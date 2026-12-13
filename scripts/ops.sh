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
GOIM_RPC=(auth-rpc conversation-rpc group-rpc msg-rpc relation-rpc user-rpc third-rpc)
GOIM_APP=(im-api msggateway msgtransfer push cron)
BUSINESS=(business-api business-cron)
ACCESS=(nginx)
ONESHOT=(kafka-init rustfs-init business-migrate)
ALL_SERVICES=("${MIDDLEWARE[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}" "${ONESHOT[@]}")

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
  for svc in "${MIDDLEWARE[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}"; do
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
  for svc in "${MIDDLEWARE[@]}" "${GOIM_RPC[@]}" "${GOIM_APP[@]}" "${BUSINESS[@]}" "${ACCESS[@]}"; do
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
main() {
  local cmd="${1:-help}"
  if [ $# -gt 0 ]; then
    shift
  fi

  case "$cmd" in
    help | -h | --help) usage; return 0 ;;
    list | ls) cmd_list; return 0 ;;
    doctor) cmd_doctor; return 0 ;;
    status | start | stop | restart | logs | upgrade | upgrade-all | health | backup | exec | pull | down) ;;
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
    exec) cmd_exec "$@" ;;
    pull) cmd_pull ;;
    down) cmd_down "$@" ;;
  esac
}

main "$@"
