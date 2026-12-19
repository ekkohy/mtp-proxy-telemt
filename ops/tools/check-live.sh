#!/usr/bin/env bash
# 只读检查：服务端是否仍在正常等待连接（不重启、不改配置）
#
#   bash check-live.sh                     # 只看服务状态
#   bash check-live.sh 203.0.113.20        # 顺带追某个客户端 IP 的连接痕迹
set -uo pipefail
SERVICE=${SERVICE:-telemt}
PORT=${PORT:-8443}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}
PEER=${1:-}          # 可选：客户端 IP

echo '=== 服务与监听 ==='
systemctl is-active "$SERVICE"
systemctl show "$SERVICE" -p MainPID -p NRestarts --value
ss -Htln "( sport = :$PORT )" 2>/dev/null || true

echo '=== 本进程 WARN/ERROR ==='
SINCE=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -cE 'WARN|ERROR' || true
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -E 'WARN|ERROR' | tail -5 || echo '(无)'

echo '=== 健康 + 上游 ==='
curl -s --max-time 5 "$API/v1/health/ready"; echo
echo '注意：这里的 ready 有缓存成分，不能当成"DC 可达"的证明。要确认可达性请跑 diag-egress.sh'

if [ -n "$PEER" ]; then
  echo "=== 来自 $PEER 的连接痕迹（含半连接）==="
  ss -Htan 2>/dev/null | grep -c "$PEER" || true
  ss -Htan 2>/dev/null | grep "$PEER" | head -5 || echo '(一条都没有：客户端没在尝试连)'
fi

echo '=== TLS 反验（本项目的核心要求：这个端口上做不出 TLS 握手）==='
if command -v openssl >/dev/null 2>&1; then
  if printf 'Q' | timeout 8 openssl s_client -connect "127.0.0.1:$PORT" >/tmp/tls-check.log 2>&1; then
    echo '异常：TLS 握手成功，说明 tls 没关掉' >&2
  else
    echo 'OK：TLS 握手被拒绝'
  fi
else
  echo '提示：没有 openssl，跳过 TLS 反验'
fi

echo '=== 内存/CPU ==='
systemctl show "$SERVICE" -p MemoryCurrent -p CPUCurrent --value
echo '=== 完成 ==='
