#!/usr/bin/env bash
# 客户端已连接时的取证套餐：握手成功 + 用户匹配 + 流量真的在转发 + 资源占用
#
#   bash verify-client.sh
#   PORT=9443 API_PORT=9091 bash verify-client.sh
set -uo pipefail
SERVICE=${SERVICE:-telemt}
PORT=${PORT:-8443}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}

echo "=== 1. 当前时间与服务状态 ==="
date -u '+%Y-%m-%dT%H:%M:%SZ'
systemctl show "$SERVICE" -p MainPID -p NRestarts --value
SINCE=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)

echo "=== 2. $PORT 上的已建立连接（客户端真的连进来了吗）==="
ss -Htn state established "( sport = :$PORT )" 2>/dev/null | tee /tmp/est.log
echo "已建立连接数: $(wc -l < /tmp/est.log)"
echo '--- 对端地址（去重）---'
awk '{print $4}' /tmp/est.log | sed 's/:[0-9]*$//' | sort -u || true

echo '=== 3. 代理到 Telegram DC 的出站连接 ==='
ss -Htn state established '( dport = :443 or dport = :8888 )' 2>/dev/null | tee /tmp/out.log | head -12
echo "出站连接数: $(wc -l < /tmp/out.log)"

echo '=== 4. 握手与用户匹配（最近 20 条相关日志）==='
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null \
  | grep -Ei 'handshake|matching user|user=|auth|relay|forward' | tail -20 || echo '(无匹配日志)'

echo '=== 5. 近 10 分钟 WARN/ERROR（去重计数）==='
journalctl --no-pager -u "$SERVICE" --since '-10 min' 2>/dev/null | grep -cE 'WARN|ERROR' || true
journalctl --no-pager -u "$SERVICE" --since '-10 min' 2>/dev/null \
  | grep -E 'WARN|ERROR' | sed -E 's/.*WARN //; s/.*ERROR //' | sed -E 's/[0-9a-f]{8,}/<hex>/g' | sort | uniq -c | sort -rn | head -8 || echo '(无)'

echo '=== 6. 流量统计端点探测 ==='
for ep in /v1/health /v1/health/ready /v1/users /v1/stats/upstreams; do
  code=$(curl -s -o /tmp/api.json -w '%{http_code}' --max-time 5 "$API$ep" 2>/dev/null)
  size=$(wc -c < /tmp/api.json)
  echo "--- $ep -> HTTP $code (${size}B)"
  if [ "$code" = "200" ] && [ "$size" -gt 2 ]; then head -c 400 /tmp/api.json; echo; fi
done
echo '（/metrics、/v1/stats、/v1/upstreams 在 3.5.17 上是 404，别按它们判断服务坏了）'

echo '=== 7. 进程累计收发字节（内核层证据，与日志无关）==='
PID=$(systemctl show "$SERVICE" -p MainPID --value)
echo "--- /proc/$PID/io ---"
grep -E 'read_bytes|write_bytes|rchar|wchar' /proc/"$PID"/io 2>/dev/null || echo '(读不到)'
echo '--- cgroup 内存 ---'
cat "/sys/fs/cgroup/system.slice/$SERVICE.service/memory.current" 2>/dev/null | sed 's/^/memory.current=/' || true

echo "=== 8. 5 秒内 $PORT 的队列字节快照 ==="
R1=$(ss -Htn state established "( sport = :$PORT )" 2>/dev/null | awk '{s+=$2+$3} END {print s+0}')
sleep 5
R2=$(ss -Htn state established "( sport = :$PORT )" 2>/dev/null | awk '{s+=$2+$3} END {print s+0}')
echo "队列字节快照 t0=$R1 t1=$R2"
echo '（这是 Recv-Q/Send-Q 之和，只说明有没有排队；要看真实转发量请用 traffic-delta.sh）'
echo '=== 完成 ==='
