#!/usr/bin/env bash
# 一键部署：校验环境 -> 预拉中间件 -> 构建应用镜像 -> 启动 -> 等待健康检查。
set -euo pipefail

cd "$(dirname "$0")/.."

if docker compose version >/dev/null 2>&1; then
  DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  DC=(docker-compose)
else
  echo "未找到 docker compose / docker-compose，请先安装 Docker Compose v2" >&2
  exit 1
fi

if [ ! -f .env ]; then
  echo "缺少 .env，请先执行：bash scripts/init-env.sh" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

for key in CHAT_DOMAIN FILES_HOST CHAT_ORIGIN FILES_ORIGIN; do
  value="${!key:-}"
  case "$value" in
    "" | *example.com)
      echo "警告：$key 仍是示例值或为空（$value），上线前请修改 .env" >&2
      ;;
  esac
done

if grep -qE '^[A-Z_]+=CHANGE_ME_' .env; then
  echo ".env 中仍有 CHANGE_ME_* 占位符，请先执行 scripts/init-env.sh 或手动设置密码" >&2
  exit 1
fi

if [ ! -f nginx/certs/fullchain.pem ] || [ ! -f nginx/certs/privkey.pem ]; then
  echo "缺少 TLS 证书：请把 fullchain.pem / privkey.pem 放到 nginx/certs/ 后重试" >&2
  exit 1
fi

if [ ! -f nginx/certs/ca.crt ]; then
  echo "缺少 nginx/certs/ca.crt：third-rpc / business-api 需要它信任 files 域名。" >&2
  echo "自签场景请放入本地 CA；公有 CA 场景请放入对应根证书，或移除 compose 中的 SSL_CERT_FILE 挂载。" >&2
  exit 1
fi

mkdir -p data/mysql data/redis data/mongo data/etcd data/kafka data/rustfs backups nginx/certs

# RustFS 镜像以 uid 10001 运行，绑定挂载目录必须对它可写。
# root 执行时直接 chown；普通用户执行时退化为 0777（本地单机场景）。
chown 10001:10001 data/rustfs 2>/dev/null || chmod 0777 data/rustfs

NOFILE="$(ulimit -n)"
if [ "$NOFILE" != "unlimited" ] && [ "$NOFILE" -lt 65535 ]; then
  echo "提示：当前 ulimit -n=$NOFILE，建议执行 scripts/host-tuning.sh 调整到 65535" >&2
fi

echo "==> 拉取中间件镜像"
"${DC[@]}" pull etcd redis mongo mysql kafka rustfs rustfs-init 2>/dev/null || echo "部分镜像拉取失败，继续使用本地缓存" >&2

echo "==> 构建应用镜像（goim / business / web）"
"${DC[@]}" build

echo "==> 启动全部容器"
"${DC[@]}" up -d

wait_healthy() {
  local svc="$1" timeout="${2:-240}" waited=0 cid state
  while [ "$waited" -lt "$timeout" ]; do
    cid="$("${DC[@]}" ps -q "$svc" 2>/dev/null | head -n1 || true)"
    if [ -n "$cid" ]; then
      state="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo unknown)"
      case "$state" in
        healthy | running) echo "  [ok] $svc"; return 0 ;;
        unhealthy) echo "  [!!] $svc unhealthy，请查看：${DC[*]} logs $svc" >&2; return 1 ;;
      esac
    fi
    sleep 5
    waited=$((waited + 5))
  done
  echo "  [!!] 等待 $svc 健康超时（${timeout}s）" >&2
  return 1
}

echo "==> 等待中间件就绪"
for svc in etcd redis mysql mongo kafka rustfs; do
  wait_healthy "$svc" 360
done

echo "==> 等待应用就绪"
for svc in im-api msggateway business-api nginx; do
  wait_healthy "$svc" 300
done

echo "==> 当前状态"
"${DC[@]}" ps

cat <<EOF

部署完成。
  站点：   https://${CHAT_DOMAIN}
  文件域： https://${FILES_HOST}
  验证：   curl -fsS https://${CHAT_DOMAIN}/nginx-health
           curl -fsS https://${CHAT_DOMAIN}/biz-api/v1/... （业务接口）
EOF
