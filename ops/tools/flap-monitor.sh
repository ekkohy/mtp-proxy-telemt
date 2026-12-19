#!/usr/bin/env bash
# 量化"出站抖动"：多轮同时记录 DC 可达性、代理健康、客户端连接数、WARN 计数。
# 判定"是代理坏了还是网络坏了"必须同时看这三类证据，只测目标服务就会把锅甩给程序。
#
#   bash flap-monitor.sh              # 默认 8 轮 × 8 秒
#   ROUNDS=30 bash flap-monitor.sh
set -uo pipefail
SERVICE=${SERVICE:-telemt}
PORT=${PORT:-8443}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}
ROUNDS=${ROUNDS:-8}
GAP=${GAP:-8}
TARGETS=${TARGETS:-'149.154.175.50 149.154.171.5 149.154.167.91 149.154.175.100'}
# 对照组：非 Telegram 的目标，用来区分"Telegram 被针对"与"整机出网挂了"
CTRL=${CTRL:-'1.1.1.1'}

# 注意：这里不能用 printf '-- '，printf 会把 -- 当成自己的选项（踩过）
p() { if timeout 4 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null; then printf 'OK  '; else printf 'DOWN'; fi }

printf '%-9s' '时间'
for t in $TARGETS; do printf '%-16s' "$t"; done
for t in $CTRL; do printf '%-10s' "ctrl:$t"; done
printf '%-7s %-6s %s\n' 'ready' 'conns' 'WARN(本进程)'

for i in $(seq 1 "$ROUNDS"); do
  TS=$(date -u +%H:%M:%S)
  printf '%-9s' "$TS"
  for t in $TARGETS; do p "$t" 443; done
  for t in $CTRL; do p "$t" 443; done
  R=$(curl -s --max-time 3 "$API/v1/health/ready" 2>/dev/null | grep -oE '"ready":(true|false)' | cut -d: -f2)
  N=$(ss -Htn state established "( sport = :$PORT )" 2>/dev/null | wc -l)
  S=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
  W=$(journalctl --no-pager -u "$SERVICE" --since "$S" 2>/dev/null | grep -cE 'WARN|ERROR')
  printf '  %-7s %-6s %s\n' "${R:-?}" "$N" "$W"
  [ "$i" -lt "$ROUNDS" ] && sleep "$GAP"
done

echo
echo '判读：对照组一直 OK 而 DC 时好时坏 → 是出往 Telegram 的路径在抖，不是代理配置或程序问题；'
echo '      对照组也一起挂 → 整机出网问题；DC 全 OK 而 conns 一直 0 → 才轮到怀疑代理或客户端。'
echo '      ready 有缓存成分，单独信它会被骗（实测出现过 ready:true 而四个 DC 原始探测全超时）。'
