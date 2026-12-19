#!/usr/bin/env bash
# 配置体检：在重启之前先把"会让 telemt 拒绝启动"和"违反无 TLS 目标"的问题查出来。
#
#   bash ops/check-config.sh                      # 默认查 /etc/telemt/telemt.toml
#   bash ops/check-config.sh /etc/telemt/x.toml
#
# 退出码：0 = 没有致命问题（可能有 WARN）；1 = 存在会让服务起不来或违反无 TLS 的问题。
# 存在的意义：这类错误只出现在 journalctl 里，而现象是 systemd 每 3 秒一轮的重启循环，
# 不看日志根本不知道是配置问题。
set -uo pipefail
CONF=${1:-${CONF:-/etc/telemt/telemt.toml}}
FATAL=0
F() { printf '\033[1;31mFATAL\033[0m %s\n' "$*"; FATAL=1; }
W() { printf '\033[1;33mWARN \033[0m %s\n' "$*"; }
I() { printf '       %s\n' "$*"; }

[ -f "$CONF" ] || { F "找不到配置 $CONF"; exit 1; }
echo "检查 $CONF"

flag() {   # flag <键> <默认>：读 [general.modes] / [censorship] 这类布尔开关
  local v
  v=$(grep -Eo "^[[:space:]]*$1[[:space:]]*=[[:space:]]*(true|false)" "$CONF" | tail -1 | grep -Eo '(true|false)$')
  printf '%s' "${v:-$2}"
}

echo '--- 1. 模式与无 TLS 要求 ---'
CL=$(flag classic false); SE=$(flag secure false); TL=$(flag tls false)
MK=$(flag mask false);   EM=$(flag tls_emulation false)
I "classic=$CL secure=$SE tls=$TL mask=$MK tls_emulation=$EM"
[ "$CL" = "false" ] && [ "$SE" = "false" ] && [ "$TL" = "false" ] \
  && F "classic/secure/tls 全是 false：这个端口不接受任何客户端"
[ "$TL" = "true" ]  && F "tls = true：端口上会出现 fake TLS 握手外观，违反无 TLS 要求"
[ "$MK" = "true" ]  && W "mask = true：会把不认识的连接转发到诱饵网站（这是 fake TLS 的配套功能）"
[ "$EM" = "true" ]  && W "tls_emulation = true：会伪造 TLS 记录层外观，同上"
[ "$CL" = "true" ]  && W "classic = true：无前缀 secret，纯混淆，DPI 更容易识别（功能上没问题）"

echo '--- 2. 用户与 secret ---'
UT=$(grep -Ec '^[[:space:]]*\[access\.users\][[:space:]]*$' "$CONF")
[ "$UT" = "0" ] && F "配置里没有 [access.users] 表：没有任何可用的接入凭据"
[ "$UT" -gt 1 ] && F "[access.users] 表头出现 $UT 次，TOML 会当重复表直接解析失败"
# 只数未注释的行。踩过坑：注释里的示例占位 # me = "0000..." 会被无锚定的 grep 当成 secret
# 这里不写 "[0-9a-f]{32}"：Debian 12 自带的老 mawk 不认 awk 区间表达式，那条正则在它眼里永远
# 匹配不上，合法条目会被数成 0。改成先宽松匹配再判长度，各家 awk 一致。
SEC=$(awk '/^[[:space:]]*\[/ { in_u = ($0 ~ /^[[:space:]]*\[access\.users\][[:space:]]*$/); next }
            /^[[:space:]]*#/ { next }
            in_u && /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=/ {
              v = $0; sub(/^[^=]*=[[:space:]]*"/, "", v); sub(/"[[:space:]]*$/, "", v)
              if (v ~ /^[0-9a-fA-F]+$/ && length(v) == 32) n++; else bad++
              next
            }
            END { printf "%d %d\n", n + 0, bad + 0 }' "$CONF")
NSEC=${SEC% *}; NBAD=${SEC#* }
I "合法 secret 条目: $NSEC，形式不对的条目: $NBAD"
[ "$NBAD" != "0" ] && W "有 $NBAD 行的值不是 32 位十六进制，telemt 可能拒绝或忽略（检查长度与前缀）"
[ "$NSEC" = "0" ] && F "[access.users] 里没有合法 secret（需要 用户名 = \"32 位十六进制\"）"

echo '--- 3. 限制表与用户是否对得上（最容易导致拒绝启动）---'
# 只校验上游明确会做硬校验的四张表 + 限速表。上游若以后新增别的按用户名的 map，
# 这里不会自动覆盖（表现仍是重启循环，日志里能看到具体表名）。
# 这些表是 [access] 下的并列 map，键必须是 [access.users] 里存在的用户；
# 另外 user_quota_periods 里的用户必须有正的 user_data_quota —— 都是上游的硬校验。
PROB=$(awk '
  /^[[:space:]]*\[/ {
    tbl = $0; sub(/^[[:space:]]*\[/, "", tbl); sub(/\][[:space:]]*$/, "", tbl); next
  }
  /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
  tbl == "access.users" {
    v = $0; sub(/^[^=]*=[[:space:]]*"/, "", v); sub(/"[[:space:]]*$/, "", v)
    if (v ~ /^[0-9a-fA-F]+$/ && length(v) == 32) { k = $0; sub(/[[:space:]]*=.*$/, "", k); gsub(/[[:space:]]/, "", k); users[k] = 1 }
    next
  }
  tbl == "access.user_data_quota"      { quota[$1] = $3 + 0; ref[$1] = tbl; next }
  tbl == "access.user_quota_periods"   { per[$1] = 1;        ref[$1] = tbl; next }
  tbl == "access.user_max_tcp_conns"   { ref[$1] = tbl; next }
  tbl == "access.user_max_unique_ips"  { ref[$1] = tbl; next }
  tbl ~ /^access\.user_rate_limits\./  { u = tbl; sub(/^access\.user_rate_limits\./, "", u); ref[u] = tbl; next }
  END {
    for (u in ref) if (!(u in users)) printf "限制表 %s 引用了 [access.users] 里不存在的用户: %s\n", ref[u], u
    for (u in per) if (!(u in quota) || quota[u] <= 0) printf "用户 %s 设了 user_quota_periods 但没有正的 user_data_quota\n", u
  }
' "$CONF")
if [ -n "$PROB" ]; then
  printf '%s\n' "$PROB" | while IFS= read -r l; do F "$l"; done
  # 上面在子 shell 里跑，FATAL 传不出来，这里显式补一次
  FATAL=1
  echo "       修法：把 [access.user_*] 里的键改成 [access.users] 里真实存在的用户名，或整段删掉；"
  echo "             或用 ops/apply-limits.sh USER_NAME=<用户> 重新生成（它会一起写配额与周期）。"
else
  I "所有限制表引用的用户都存在，配额与周期配套完整"
fi

echo '--- 4. TOML 结构 ---'
DUP=$(grep -Eo '^[[:space:]]*\[[^][[:space:]]+\][[:space:]]*$' "$CONF" | tr -d ' ' | sort | uniq -d)
if [ -n "$DUP" ]; then
  printf '%s\n' "$DUP" | while IFS= read -r t; do echo "       重复表头: $t"; done
  F "有重复的单括号表头，TOML 会报重复定义（典型成因：限制段落被追加了两次）"
else
  I '没有重复表头（[[...]] 数组表不计）'
fi

echo '--- 5. 端口与监听 ---'
PORT=$(grep -Eo '^[[:space:]]*port[[:space:]]*=[[:space:]]*[0-9]+' "$CONF" | grep -Eo '[0-9]+$' | head -1)
I "端口: ${PORT:-未设置}"
[ -z "$PORT" ] && F "没读到 [server] port"
[ "${PORT:-0}" -gt 0 ] && [ "$PORT" -lt 1024 ] && W "端口 $PORT 是低位端口：单元需要 CAP_NET_BIND_SERVICE，且 443 上跑非 TLS 流量本身就是 DPI 眼里的强异常"
API=$(grep -Eo '^[[:space:]]*listen[[:space:]]*=[[:space:]]*"[^"]+"' "$CONF" | sed -E 's/.*"([^"]+)".*/\1/' | head -1)
I "控制 API: ${API:-未设置}"
case "$API" in
  ''|127.0.0.1:*|\[::1\]:*|::1:*) : ;;
  *) F "控制 API 绑在 $API：不是回环地址，等于把管理面暴露到公网" ;;
esac

echo '--- 6. 文件权限（配置里含 secret）---'
MODE=$(stat -Lc '%a' "$CONF"); OWN=$(stat -Lc '%U:%G' "$CONF")
I "$MODE $OWN"
if [ "${#MODE}" -le 3 ]; then
  o=$((8#$MODE))
  # 正确形态是 0640 root:<服务账号>：其他用户必须 0，同组最多只读
  if [ $(( o & 8#007 )) -ne 0 ]; then W "其他用户可读（$(printf '%03o' "$o")）：同机任何账号能读走 secret"; fi
  if [ $(( (o & 8#070) >> 3 )) -gt 4 ]; then W '同组可写或可执行：服务组只需要读'; fi
else
  W "权限位数异常: $MODE"
fi
[ "$(stat -Lc '%u' "$CONF")" = "0" ] || W "配置属主不是 root（$OWN）"

echo
if [ "$FATAL" = "1" ]; then
  echo '结论：有问题会导致 telemt 起不来或违反无 TLS 要求，先改掉再重启。'
  exit 1
fi
echo '结论：没有发现会导致启动失败的问题（WARN 按需处理）。'
