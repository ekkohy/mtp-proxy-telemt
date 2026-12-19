#!/usr/bin/env bash
# 用 tcp_info 的 bytes_sent / bytes_received 做 15 秒差值，证明流量在持续转发。
# 这是最硬的证据：客户端侧与 DC 侧的字节数逐连接交叉相等，说明真的在中转，而不是半连接。
#
#   bash traffic-delta.sh                     # 默认 8443
#   PORT=9443 API_PORT=9091 bash traffic-delta.sh
set -uo pipefail

PORT=${PORT:-8443}
API=${API:-http://127.0.0.1:${API_PORT:-9091}}
DC_PORT=${DC_PORT:-443}

# 注意：ss 的过滤器左括号后必须有空格，'( sport = :8443 )'；
# 写成 '(sport = :8443)' 会解析失败。之前就是因为顺手写了 2>/dev/null，
# 把解析错误吞成了"零连接"的假结论。这里刻意保留 stderr。
snap() {
  local filt="$1" raw
  raw=$(mktemp)
  if ! ss -Htni state established "$filt" > "$raw" 2>/tmp/ss.err; then
    echo "ss 调用失败: $(cat /tmp/ss.err)" >&2
    rm -f "$raw"; return 1
  fi
  awk '
    NF >= 4 && $3 ~ /:[0-9]+$/ && $4 ~ /:[0-9]+$/ {
      key = $3 " <- " $4; sent[key] = 0; recv[key] = 0; ord[++n] = key; next
    }
    key != "" {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^bytes_sent:/)     { split($i, a, ":"); sent[key] = a[2] }
        if ($i ~ /^bytes_received:/) { split($i, b, ":"); recv[key] = b[2] }
      }
      key = ""
    }
    END { for (i = 1; i <= n; i++) printf "%s %d %d\n", ord[i], sent[ord[i]], recv[ord[i]] }
  ' "$raw"
  rm -f "$raw"
}

F_C="( sport = :$PORT )"
F_D="( dport = :$DC_PORT )"

snap "$F_C" > /tmp/c1; snap "$F_D" > /tmp/d1
echo '=== t0 ==='; cat /tmp/c1; echo '---'; cat /tmp/d1
echo
echo '>>> 这 15 秒请在手机上发消息 / 刷频道 <<<'
sleep 15
snap "$F_C" > /tmp/c2; snap "$F_D" > /tmp/d2
echo '=== t1 ==='; cat /tmp/c2; echo '---'; cat /tmp/d2

report() {
  awk -v TITLE="$1" '
    NR == FNR { s[$1 " " $2 " " $3] = $4; r[$1 " " $2 " " $3] = $5; next }
    { k = $1 " " $2 " " $3
      ds = $4 - s[k]; dr = $5 - r[k]
      tot_s += (ds > 0 ? ds : 0); tot_r += (dr > 0 ? dr : 0); cnt++
      printf "  %-44s 发Δ=%-8s 收Δ=%s\n", k, (k in s ? ds : "新增"), (k in s ? dr : "-")
    }
    END { printf "  → %s: %d 条连接, 合计发 %d 字节, 合计收 %d 字节\n", TITLE, cnt, tot_s, tot_r }
  ' "$1" "$2"
}
echo '=== 15 秒差值 ==='
echo "[客户端 <-> 代理 :$PORT]"; report /tmp/c1 /tmp/c2
echo "[代理 -> Telegram DC :$DC_PORT]"; report /tmp/d1 /tmp/d2
echo
echo '期望：两侧的连接数与合计字节互相对应（客户端发出的 ≈ DC 侧收到的，方向相反）。'
echo '差几百字节属正常（内核缓冲区边界、代理自身协议开销），逐连接完全为 0 才说明没在转发。'

echo '=== 用户侧并发与来源 IP ==='
curl -s --max-time 5 "$API/v1/users" | tr ',' '\n' | grep -E 'current_connections|active_unique_ips'
echo '=== 完成 ==='
