#!/usr/bin/env bash
# 稳定性观察窗口：一段时间内是否冒 upstream / DC 错误，进程有没有被 systemd 反复重启
#
#   bash soak-check.sh                # 默认 60 秒
#   WINDOW=300 bash soak-check.sh
set -uo pipefail
SERVICE=${SERVICE:-telemt}
WINDOW=${WINDOW:-60}

SINCE=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
echo "本次启动时刻: $SINCE"
PID=$(systemctl show "$SERVICE" -p MainPID --value)
echo "主进程 pid=$PID"

echo "=== ${WINDOW} 秒观察窗口 ==="
sleep "$WINDOW"

echo '--- 期间 WARN/ERROR 总数 ---'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -cE 'WARN|ERROR' || true
echo '--- 明细（去重）---'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null \
  | grep -E 'WARN|ERROR' | sed -E 's/.* (WARN|ERROR) [^ ]+: //; s/[0-9]+//g' | sort | uniq -c | sort -rn | head -8 || echo '(无)'

echo '--- 只读写失败（本次进程，期望 0）---'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -c 'Read-only' || true

echo '--- upstream / DC 相关 ---'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -E 'upstream|Upstream|dc=' | tail -8 || echo '(无 upstream 报错)'

echo '--- 进程是否还是同一个（没被反复重启）---'
PID2=$(systemctl show "$SERVICE" -p MainPID --value)
SINCE2=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
if [ "$PID" = "$PID2" ] && [ "$SINCE" = "$SINCE2" ]; then echo "STABLE pid=$PID2"; else echo "RESTARTED $PID -> $PID2"; fi
systemctl show "$SERVICE" -p NRestarts --value

echo '=== 资源占用 ==='
echo -n 'MemoryCurrent(bytes)= '; systemctl show "$SERVICE" -p MemoryCurrent --value
ps -o rss= -p "$PID2" | awk '{printf "RSS = %.1f MB\n", $1/1024}'
free -m | head -2
echo '--- 直连缓冲预算 vs 物理内存 ---'
echo '（小内存机器上这组预算可能与物理内存同量级，导致回收 churn 与延迟 WARNING，属调优问题不是故障）'
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -oE 'hard_limit_bytes=[0-9]+' | head -1
echo '=== 完成 ==='
