#!/usr/bin/env bash
# 宿主机内核参数与文件描述符调优（需 root）。加 --swap 额外创建 2G swap。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "需要 root 权限执行" >&2
  exit 1
fi

cat > /etc/sysctl.d/99-goim.conf <<'EOF'
# goim 单机部署
vm.max_map_count = 262144
fs.file-max = 1000000
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 1024 65000
net.ipv4.tcp_tw_reuse = 1
EOF

cat > /etc/security/limits.d/99-goim.conf <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF

sysctl --system >/dev/null
echo "内核参数已应用（重新登录后 nofile 限制生效）"

if [ "${1:-}" = "--swap" ] && [ ! -f /swapfile ]; then
  echo "创建 2G swap"
  fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "swap 已启用"
fi

echo "完成。请确认：ulimit -n 与 sysctl vm.max_map_count"
