#!/usr/bin/env bash
# 给某个用户加/改使用限制（并发、来源 IP 数、流量配额、限速）。
# 可重复运行：按标记行截掉上一次写入的段落再重写，不会产生 TOML 重复表。
#
#   sudo bash apply-limits.sh                        # 用默认值给 me 加限制
#   sudo USER=alice QUOTA_GB=200 bash apply-limits.sh
#   sudo PORT=9443 API_PORT=9091 bash apply-limits.sh
#
# 字段名与取值全部对着上游源码 src/config/types/access.rs 核对过：
#   user_max_tcp_conns / user_max_unique_ips : HashMap<String, usize>
#   user_data_quota                          : HashMap<String, u64>
#   user_quota_periods                       : HashMap<String, "daily"|"weekly"|"monthly">
#   user_rate_limits                         : HashMap<String, {up_bps, down_bps}>   0=不限
# 它们是 [access] 下的并列 map，键是用户名，不是 [access.users] 的内联字段。
# 硬校验：user_quota_periods.x 要求 x 存在且 user_data_quota.x > 0，否则 telemt 拒绝启动。
set -uo pipefail

CONF=${CONF:-/etc/telemt/telemt.toml}
SERVICE=${SERVICE:-telemt}
PORT=${PORT:-8443}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}
USER_NAME=${USER_NAME:-me}
MAX_CONNS=${MAX_CONNS:-8}          # 并发 TCP，Telegram 正常 2~4
MAX_IPS=${MAX_IPS:-3}              # 同一 secret 的不同来源 IP 数
QUOTA_GB=${QUOTA_GB:-100}          # 每周期流量配额（GB），0=不限
QUOTA_PERIOD=${QUOTA_PERIOD:-monthly}   # daily | weekly | monthly | none
UP_MBPS=${UP_MBPS:-10}             # 0=不限
DOWN_MBPS=${DOWN_MBPS:-50}
# 幂等标记：与 install/install-telemt.sh 的 LIMIT_MARK 必须逐字一致。
# 安装器写限制段时也会写这条标记，这样两个脚本对"哪一段是本套件写的"有同一个约定，
# 不会出现追加出两份 [access.user_*] 表的情况。
MARK='# ==== 使用限制（apply-limits） ===='

[ -f "$CONF" ] || { echo "找不到配置 $CONF（用 CONF=/path/to/telemt.toml 指定）" >&2; exit 1; }
case "$QUOTA_PERIOD" in daily|weekly|monthly|none) : ;; *) echo "QUOTA_PERIOD 只能是 daily|weekly|monthly|none，给了 $QUOTA_PERIOD" >&2; exit 1 ;; esac
# 硬约束预告：设了周期却没有正配额，telemt 会直接拒绝启动，别等到回滚才发现
if [ "$QUOTA_PERIOD" != "none" ] && [ "$QUOTA_GB" = "0" ]; then
  echo "QUOTA_PERIOD=$QUOTA_PERIOD 但 QUOTA_GB=0：上游会拒绝启动（配额周期要求正配额）。用 QUOTA_PERIOD=none" >&2
  exit 1
fi

echo '=== 0. 备份 ==='
BAK="$CONF.bak.limits.$(date +%s)"
cp -a "$CONF" "$BAK"
echo "备份: $BAK"

echo '=== 1. 幂等：先移除本脚本此前写入的段落 ==='
# 改前先记下权限与属主：awk > tmp && mv 会把新建文件的默认 0644 root:root 带进来，
# 而部署时配置是 0640 root:telemt。不还原就会把含 secret 的配置变成"同机任何用户可读"；
# 反过来若照抄 0640 root:root 又会让服务读不到自己的配置。
ORIG_MODE=$(stat -Lc '%a' "$CONF")
ORIG_OWNER=$(stat -Lc '%u:%g' "$CONF")
# 幂等替换的前提：把标记段截掉之后，配置文件里不能再有别的 [access.user_*] 表。
# 否则追加就会造成同名表出现两次 → TOML 解析失败 → telemt 拒绝启动 → systemd 无限重启。
# 这里是"先在管道里预览截完之后的样子"再决定动不动文件：预览不通过就原样退出，
# 不能先截了再判断（那样失败时会留下一份被改过一半的配置）。
LIMIT_TBL_RE='^[[:space:]]*\[access\.user_(max_tcp_conns|max_unique_ips|data_quota|quota_periods|rate_limits)'
if grep -qF "$MARK" "$CONF"; then
  LEFT=$(awk -v m="$MARK" 'index($0, m) { exit } { print }' "$CONF" | grep -cE "$LIMIT_TBL_RE")
else
  LEFT=$(grep -cE "$LIMIT_TBL_RE" "$CONF")
fi
if [ "$LEFT" != "0" ]; then
  echo "标记之外还有 $LEFT 处限制表，本脚本无法安全替换，先停手（配置一字未动）：" >&2
  grep -nE "$LIMIT_TBL_RE" "$CONF" | sed 's/^/    /' >&2
  echo "处理办法：删掉这些表让本脚本重新生成；或在它们上方加一行标记（本脚本会截到标记行为止）：" >&2
  echo "  $MARK" >&2
  echo "备份 $BAK 与原文件内容相同，可以直接删掉" >&2
  exit 1
fi

if grep -qF "$MARK" "$CONF"; then
  awk -v m="$MARK" 'index($0, m) { exit } { print }' "$CONF" > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
  echo '已移除旧的限制段落'
else
  echo '此前未加过限制'
fi
chmod "$ORIG_MODE" "$CONF"
chown "$ORIG_OWNER" "$CONF"
echo "配置权限已还原为 $ORIG_MODE $(stat -Lc '%U:%G' "$CONF")"

# 限制段落必须加在文件末尾：它自带 [access.*] 表头，新表头会正确结束上一个表
tail -3 "$CONF"

echo '=== 2. 追加限制 ==='
# 标记必须写在段落"前面"：上面的清理逻辑是"截到标记行为止"，
# 若标记写在段落末尾，清理只会删掉标记而留下段落，再追加就变成 TOML 重复表 → 启动失败
{
  echo ''
  echo "$MARK"
  [ "$MAX_CONNS" != "0" ] && printf '\n[access.user_max_tcp_conns]\n%s = %s\n' "$USER_NAME" "$MAX_CONNS"
  [ "$MAX_IPS" != "0" ]   && printf '\n[access.user_max_unique_ips]\n%s = %s\n' "$USER_NAME" "$MAX_IPS"
  if [ "$QUOTA_GB" != "0" ] && [ "$QUOTA_PERIOD" != "none" ]; then
    printf '\n[access.user_data_quota]\n%s = %s\n' "$USER_NAME" "$(( QUOTA_GB * 1073741824 ))"
    printf '\n[access.user_quota_periods]\n%s = "%s"\n' "$USER_NAME" "$QUOTA_PERIOD"
  fi
  if [ "$UP_MBPS" != "0" ] || [ "$DOWN_MBPS" != "0" ]; then
    printf '\n[access.user_rate_limits.%s]\nup_bps = %s\ndown_bps = %s\n' \
      "$USER_NAME" "$(( UP_MBPS * 1000000 ))" "$(( DOWN_MBPS * 1000000 ))"
  fi
} >> "$CONF"

echo '=== 3. 启动前配置体检（不通过就不重启，直接还原）==='
# 限制段最常见的错法是用户名对不上（[access.user_*] 里的键在 [access.users] 里不存在），
# 后果是 telemt 拒绝启动 + systemd 每 3 秒重启一轮。提前查出来比"重启—超时—回滚"省一分钟，
# 而且报错是明确的文字，不用去 journalctl 里捞。
HERE=$(cd "$(dirname "$0")" && pwd)
if [ -f "$HERE/check-config.sh" ]; then
  if ! bash "$HERE/check-config.sh" "$CONF"; then
    echo '体检没通过：还原配置，本次不重启（服务仍在跑改动前的配置）' >&2
    cp -a "$BAK" "$CONF"
    chmod "$ORIG_MODE" "$CONF"; chown "$ORIG_OWNER" "$CONF"
    echo "已还原为 $(stat -Lc '%a %U:%G' "$CONF")"
    exit 1
  fi
else
  echo "提示：没找到 $HERE/check-config.sh，跳过体检"
fi

echo '=== 4. 重启（失败自动回滚）==='
systemctl restart "$SERVICE"
UP=0
# 90 秒：telemt 启动会自己探测各 DC 连通性，出网抖动时这一轮可能就要几十秒，
# 预算给小了会把正常的慢启动误判成失败并回滚（实测过冷启动到监听要 27s）
for i in $(seq 1 90); do ss -ltn | grep -q ":$PORT " && { UP=1; break; }; sleep 1; done
if [ "$UP" != "1" ]; then
  echo '!!! 新配置启动失败，回滚 !!!' >&2
  journalctl --no-pager -u "$SERVICE" --lines=25 >&2
  cp -a "$BAK" "$CONF"
  systemctl restart "$SERVICE"
  sleep 8
  ss -ltn | grep ":$PORT " && echo '已回滚到可用状态' || echo '回滚后仍未监听，需人工介入' >&2
  exit 1
fi
echo "监听正常（等 ${i}s）"

echo '=== 4. 配置里的限制段 ==='
grep -n -A 3 'access\.user_max_tcp_conns\|access\.user_max_unique_ips\|access\.user_data_quota\|access\.user_quota_periods\|access\.user_rate_limits' "$CONF" | grep -v '^--$' | head -30
echo '--- 每张表应各只有 1 份 ---'
for k in user_max_tcp_conns user_max_unique_ips user_data_quota user_quota_periods user_rate_limits; do
  printf '  %-22s %s\n' "$k" "$(grep -c "^\[access.$k" "$CONF")"
done

echo '=== 5. API 里 desired 与 effective 是否真的生效 ==='
curl -s --max-time 5 "$API/v1/users" > /tmp/u.json
tr ',' '\n' < /tmp/u.json | grep -E 'username|max_tcp_conns|max_unique_ips|data_quota|quota_period|rate_limit|origin|"value"|current_connections|active_unique' | head -40

echo '=== 6. 客户端有没有受影响 ==='
sleep 8
echo -n '已建立连接: '; ss -Htn state established "( sport = :$PORT )" 2>/dev/null | wc -l
SINCE=$(systemctl show "$SERVICE" -p ExecMainStartTimestamp --value)
echo -n '本进程 WARN/ERROR: '; journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -cE 'WARN|ERROR' || true
journalctl --no-pager -u "$SERVICE" --since "$SINCE" 2>/dev/null | grep -E 'WARN|ERROR' | tail -3 || true
echo '=== 完成 ==='
