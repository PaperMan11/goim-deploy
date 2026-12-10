#!/usr/bin/env bash
# 生成 .env：复制 .env.example，并把 CHANGE_ME_* 占位符替换为随机密钥。
set -euo pipefail

cd "$(dirname "$0")/.."

if [ -f .env ] && [ "${1:-}" != "--force" ]; then
  echo ".env 已存在；如需重新生成请加 --force" >&2
  exit 1
fi

cp .env.example .env

gen_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

while IFS='=' read -r key value; do
  case "$key" in
    "" | \#*) continue ;;
  esac
  case "$value" in
    CHANGE_ME_*)
      secret="$(gen_secret)"
      sed -i.bak "s|^${key}=.*|${key}=${secret}|" .env
      ;;
  esac
done < .env.example
rm -f .env.bak

chmod 600 .env
echo ".env 已生成。请先修改 CHAT_DOMAIN / FILES_HOST / CHAT_ORIGIN / FILES_ORIGIN，再执行 scripts/deploy.sh"
