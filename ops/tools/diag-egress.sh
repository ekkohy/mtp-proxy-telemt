#!/usr/bin/env bash
# 出站诊断：区分 "Telegram 被封锁" / "整机出网挂" / "本机资源耗尽"
#   bash diag-egress.sh
#   SERVICE=my-proxy API_PORT=9091 bash diag-egress.sh
set -uo pipefail
SERVICE=${SERVICE:-telemt}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}

t() {   # $1 host $2 port $3 label
  local s e
  s=$(date +%s%3N)
  if timeout 6 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null; then
    e=$(date +%s%3N); printf '  OK   %-20s:%-5s %4d ms  %s\n' "$1" "$2" "$((e-s))" "$3"
  else
    printf '  FAIL %-20s:%-5s 超时  %s\n' "$1" "$2" "$3"
  fi
}

echo '=== 1. Telegram DC 逐个测 443 ==='
# 判定过滤性质要把「目标 IP × 端口」摊开逐个测：单个样本不足以定性质，
# 我们曾据一个超时样本误判成「8888 端口封锁」，又误判成「按 IP 过滤」，最后发现是抖动
t 149.154.175.50  443 'DC1'
t 149.154.171.5   443 'DC2'
t 149.154.167.91  443 'DC4'
t 149.154.175.100 443 'DC3'
t 91.105.192.100  443 'DC203'
t 149.154.167.51  443 'DC2 (alt)'
t 149.154.175.53  443 'DC4 (alt)'
t 149.154.175.100 8888 'DC3 middle-end'
t 149.154.167.91  8888 'DC4 middle-end'

echo '=== 2. 对照组：非 Telegram 的 443，判断整机出网是否还活着 ==='
t 1.1.1.1        443 'Cloudflare'
t 8.8.8.8        443 'Google DNS'
t 140.82.121.4   443 'GitHub'
echo '--- HTTPS 出口（走域名，含 DNS）---'
curl -4 -fsS --max-time 10 -o /dev/null -w '  ifconfig.me http=%{http_code} time=%{time_total}s\n' https://ifconfig.me || echo '  出口 HTTPS 失败'
echo '--- DNS 解析是否正常 ---'
getent hosts api.telegram.org 2>/dev/null || echo '  解析 api.telegram.org 失败'

echo '=== 3. 本机资源：会不会是我反复重启耗尽的东西 ==='
echo "--- 临时端口范围与 TIME_WAIT 数 ---"
cat /proc/sys/net/ipv4/ip_local_port_range
echo "  TIME_WAIT = $(ss -Htan state time-wait 2>/dev/null | wc -l)"
echo "  SYN-SENT  = $(ss -Htan state syn-sent 2>/dev/null | wc -l)"
ss -Htan state syn-sent 2>/dev/null | head -6
echo "--- conntrack（若启用）---"
if [ -f /proc/sys/net/netfilter/nf_conntrack_count ]; then
  echo "  count=$(cat /proc/sys/net/netfilter/nf_conntrack_count) max=$(cat /proc/sys/net/netfilter/nf_conntrack_max)"
else
  echo '  conntrack 模块未加载（很多内核默认如此，此时内核不做连接跟踪，也就不存在跟踪表打满）'
fi
echo "--- telemt fd 数 / 内存 ---"
PID=$(systemctl show "$SERVICE" -p MainPID --value)
echo "  fd=$(ls /proc/$PID/fd 2>/dev/null | wc -l) mem=$(systemctl show "$SERVICE" -p MemoryCurrent --value)"

echo '=== 4. 故障时间线：本进程第一次出现 upstream 超时的时刻 ==='
SINCE=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
echo "  进程启动: $SINCE"
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -m3 -E 'Upstream marked unhealthy|Connection timeout' | cut -c1-100
echo '--- 本进程内成功握手过多少次（说明客户端确实在连）---'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -c 'Connection closed with error' || true

echo '=== 5. 现在重启能不能恢复（DC 重新探测）==='
echo '  不自动重启，留给你决定；这里只报告当前 healthy:'
echo '  （healthy 有缓存成分，与上面的原始探测不一致时信原始探测）'
curl -s --max-time 5 "$API/v1/health/ready"; echo
echo '=== 完成 ==='
