#!/usr/bin/env bash
# 对一台机器做"干净部署"（无 TLS 模式）：装二进制 → 建账号 → 写配置（自动生成 secret）
# → 装 systemd 单元 → 启动 → 验证端口上没有 TLS → 打印接入链接。
# 与 install-telemt.sh 的差别：这个是窄路径、无交互、参数走环境变量；已装好实例的
# 原地改配置请用 install-telemt.sh（它会先 stop、按端口归属判断、失败回滚）。
#
#   用法:  sudo bash deploy-telemt.sh ./telemt-3.5.17-x86_64-linux-musl-static
#   环境变量:
#     SERVICE=telemt          服务名/账号名/二进制名（三者同名）
#     CONF=/etc/telemt/telemt.toml     配置文件路径
#     DATA_DIR=/var/lib/telemt         数据目录（unit 的 WorkingDirectory / ReadWritePaths）
#     USER_NAME=me                     配置里的用户名（TOML 键，不出现在接入链接里）
#     TELEMT_TOML=/path/telemt.toml    指定配置模板；不指定则找脚本同目录 → 仓库 config/
#     TELEMT_UNIT=/path/telemt.service 指定 systemd 单元模板
set -euo pipefail

BIN_SRC=${1:?用法: sudo bash deploy-telemt.sh <静态二进制路径>}
[ -f "$BIN_SRC" ] || { echo "找不到二进制: $BIN_SRC" >&2; exit 1; }

CONF=${CONF:-/etc/telemt/telemt.toml}
SERVICE=${SERVICE:-telemt}
DATA_DIR=${DATA_DIR:-/var/lib/telemt}
USER_NAME=${USER_NAME:-me}

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
# 本脚本开了 set -e + pipefail：`VAR=$(grep ... | head -1)` 在"没匹配到"时会以非零状态结束，
# 脚本直接退出，而"没匹配到"这些位置本来就是有默认值的正常情况（比如 public_host 被注释掉了）。
# grab 把这种可缺省的查询兜成成功，别把它当成通用错误处理用。
grab() { "$@" || true; }

# --- 0. 确认拿到的是静态二进制，别把动态链接的装上去 ---------------------------
log "检查二进制"
# file 属于可选工具，在精简系统上常常没有；它在这里只是给人看的，
# 真正的静态性判断交给下面的 readelf（有则用，无则退回 coreutils）
if command -v file >/dev/null 2>&1; then
  file "$BIN_SRC"
else
  printf 'ELF 魔术字节: '
  head -c 4 "$BIN_SRC" | od -An -tx1
fi
if ! head -c 4 "$BIN_SRC" | grep -qa 'ELF'; then
  echo "这不是 ELF 文件，拿错文件了？" >&2
  exit 1
fi
if command -v readelf >/dev/null 2>&1 && readelf -d "$BIN_SRC" 2>/dev/null | grep -q NEEDED; then
  echo "这个产物还有动态依赖，不是静态单文件，拒绝部署：" >&2
  readelf -d "$BIN_SRC" | grep NEEDED >&2
  exit 1
fi

# --- 1. 装二进制 -------------------------------------------------------------
log "安装二进制到 /usr/local/bin/$SERVICE"
install -m 0755 "$BIN_SRC" "/usr/local/bin/$SERVICE"
"/usr/local/bin/$SERVICE" --version

# --- 2. 专用用户与目录 -------------------------------------------------------
log "建 $SERVICE 用户与目录"
id "$SERVICE" >/dev/null 2>&1 || useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$SERVICE"
mkdir -p "$(dirname "$CONF")" "$DATA_DIR"
chown "$SERVICE:$SERVICE" "$DATA_DIR"

# --- 3. 配置 + 生成 secret ---------------------------------------------------
HERE=$(cd "$(dirname "$0")" && pwd)
# 配置模板按几个可能位置找：环境变量指定 → 脚本同目录 → 仓库里的 config/
find_first() {
  local cand
  for cand in "$@"; do [ -f "$cand" ] && { printf '%s' "$cand"; return 0; }; done
  return 1
}
if [ ! -f "$CONF" ]; then
  log "写入配置 $CONF"
  TPL=$(find_first "${TELEMT_TOML:-}" "$HERE/telemt.toml" "$HERE/../config/telemt.toml.example" "$HERE/../config/telemt.toml") \
    || { echo "找不到配置模板。用 TELEMT_TOML=/path/to/telemt.toml 指定，或把 telemt.toml 与本脚本放同一目录" >&2; exit 1; }
  log "使用模板 $TPL"
  # 用 0177 的 umask 复制：模板自身是 0644，直接 cp 会让这份即将含 secret 的配置在
  # chgrp/chmod 之前存在一小段"同机任何账号可读"的窗口
  ( umask 0177; cp "$TPL" "$CONF" )
else
  log "$CONF 已存在，保留不动（如需重置先删掉它）"
fi

# secret 必须落在 [access.users] 这个表里。判断"有没有 secret"与写入都必须是表作用域的：
#   * 整文件 grep 会把别的表里的键值对误判成 secret；
#   * printf >> 追加到文件末尾，在本模板里会落进最后一个表（限制段的 [access.user_rate_limits.*]），
#     TOML 于是把这条 secret 解释成那个表的字段：既没有可用用户，也没有像样的报错，
#     只是客户端永远连不上。之前这里的"最后一个表头恰好是 [access.users]"守卫是对的，
#     但它只能拒绝错误写法，改法本身就得写对。
# 另外锚定行首：模板注释里有一行示例占位 `# me = "000000..."`，
# 无锚定的 grep -Eo '[0-9a-f]{32}' 会先抓到那个全零占位，把假 secret 打印给人。
SECRET_RE='^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*"[0-9a-f]{32}"'
users_body() {   # 只打印 [access.users] 表内部的行（不含任何表头）
  awk '/^[[:space:]]*\[/ { in_u = ($0 ~ /^[[:space:]]*\[access\.users\][[:space:]]*$/); next } in_u { print }' "$1"
}
if users_body "$CONF" | grep -Eq "$SECRET_RE"; then
  SECRET=$(users_body "$CONF" | grep -Eo "$SECRET_RE" | grep -Eo '[0-9a-f]{32}' | head -1)
  SECRET_USER=$(users_body "$CONF" | grab grep -Eo "$SECRET_RE" | sed -E 's/[[:space:]]*=.*//' | head -1)
  log "沿用已有 secret（用户 $SECRET_USER）"
else
  log "生成接入 secret 并写入 [access.users]"
  [ "$(grep -Ec '^[[:space:]]*\[access\.users\][[:space:]]*$' "$CONF")" = "1" ] \
    || { echo "配置里 [access.users] 表头有 $(grep -Ec '^[[:space:]]*\[access\.users\][[:space:]]*$' "$CONF") 个，secret 需要正好 1 个才能安放" >&2; exit 1; }
  SECRET=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
  # 改写：awk 生成新内容到临时文件，再 cat > 回原文件 —— cat > 复用原 inode，
  # mode/owner 不会被重置成默认 0644。若用 awk > tmp && mv tmp，含 secret 的配置会变成同机可读，
  # 而且没有任何表面症状（这个坑在 ops/apply-limits.sh 里踩过，那边改为 stat 记录后还原）。
  TMP="/tmp/telemt-conf.$$"
  awk -v u="$USER_NAME" -v s="$SECRET" '
    { print }
    !ins && /^[[:space:]]*\[access\.users\][[:space:]]*$/ { printf "%s = \"%s\"\n", u, s; ins = 1 }
  ' "$CONF" > "$TMP" || { rm -f "$TMP"; echo '生成新配置失败' >&2; exit 1; }
  cat "$TMP" > "$CONF" || { rm -f "$TMP"; echo "写回 $CONF 失败" >&2; exit 1; }
  rm -f "$TMP"
  N=$(users_body "$CONF" | grab grep -Ec "$SECRET_RE")
  [ "$N" = "1" ] || { echo "[access.users] 现在有 $N 条 secret，期望 1 条" >&2; exit 1; }
  SECRET_USER=$(users_body "$CONF" | grep -Eo "$SECRET_RE" | sed -E 's/[[:space:]]*=.*//' | head -1)
fi

# 先 chgrp 再 chmod：反过来的话中间会有一瞬是 0644 root:root（模板本身的 mode），同机账号能读走 secret
chgrp "$SERVICE" "$CONF" || { echo "chgrp $SERVICE 失败：用户 $SERVICE 存在吗" >&2; exit 1; }
chmod 640 "$CONF"
echo "  配置 $CONF（$(stat -Lc '%a %U:%G' "$CONF")，用户 $SECRET_USER）"
if command -v runuser >/dev/null 2>&1; then
  runuser -u "$SERVICE" -- test -r "$CONF" \
    || { echo "服务用户 $SERVICE 读不到 $CONF，权限不对，检查上面的 stat 输出" >&2; exit 1; }
fi

# 端口以配置为准：模板可能被改过，硬编码会让后面的等待/验证/链接全打在错误端口上
PORT=$(grab grep -Eo '^port[[:space:]]*=[[:space:]]*[0-9]+' "$CONF" | grab grep -Eo '[0-9]+$' | head -1)
PORT=${PORT:-8443}

# --- 4. systemd --------------------------------------------------------------
UNIT_TPL=$(find_first "${TELEMT_UNIT:-}" "$HERE/telemt.service" "$HERE/../install/telemt.service") || UNIT_TPL=''
if [ -n "$UNIT_TPL" ]; then
  log "安装 systemd 单元（模板 $UNIT_TPL）"
  # 模板里写死了 telemt 这个身份和路径；若你覆盖了 SERVICE/CONF/DATA_DIR，就地改写这几行，
  # 其余加固项（ProtectSystem/NoNewPrivileges/…）原样保留
  sed -e "s|^User=.*|User=$SERVICE|" \
      -e "s|^Group=.*|Group=$SERVICE|" \
      -e "s|^WorkingDirectory=.*|WorkingDirectory=$DATA_DIR|" \
      -e "s|^ExecStart=.*|ExecStart=/usr/local/bin/$SERVICE run $CONF|" \
      -e "s|^ReadWritePaths=.*|ReadWritePaths=$DATA_DIR|" \
      "$UNIT_TPL" > "/etc/systemd/system/$SERVICE.service"
  grep -Eq "^ExecStart=/usr/local/bin/$SERVICE run $CONF$" "/etc/systemd/system/$SERVICE.service" \
    || { echo "单元渲染后 ExecStart 不符合预期，检查 $UNIT_TPL 的格式" >&2; exit 1; }
  systemctl daemon-reload
  systemctl enable "$SERVICE" >/dev/null
else
  echo "找不到 systemd 单元模板（telemt.service），脚本不会替你创建。" >&2
  echo "用 TELEMT_UNIT=/path/to/telemt.service 指定，或手动起服务：" >&2
  echo "  runuser -u $SERVICE -- /usr/local/bin/$SERVICE run $CONF" >&2
fi

# --- 4.5 middle-end 可达性探测：决定 ME 还是 Direct ---------------------------
# Telegram middle-end 走各 DC 地址的 8888。不少机房出口会静默丢弃这个端口：表现是超时
# 而不是拒绝，telemt 于是每 900s 重试一轮 ME 初始化，ME 池全部 alive=0，日志被 WARN 刷屏，
# 最终还是靠 Direct fallback 在跑。与其让它反复重试，不如显式关掉 ME。
# 注意别拿单个 IP 的 8888 结果外推整条链路：逐个地址试，任一可达就保留 ME。
log "探测 Telegram middle-end 可达性（8888）"
ME_OK=0
for host in 149.154.175.100 149.154.167.91 149.154.171.5 149.154.175.50; do
  if timeout 6 bash -c "echo > /dev/tcp/$host/8888" 2>/dev/null; then
    echo "OK：$host:8888 可达，保持 use_middle_proxy = true"
    ME_OK=1
    break
  fi
  echo "  $host:8888 不可达"
done
if [ "$ME_OK" != "1" ]; then
  echo "所有候选地址的 8888 都不通，改用 Direct 直连 DC，避免 ME 池反复重试刷屏"
  sed -i 's/^use_middle_proxy.*/use_middle_proxy = false/' "$CONF"
  grep -q '^use_middle_proxy' "$CONF" || sed -i '/^\[general\]/a use_middle_proxy = false' "$CONF"
fi

# --- 4.8 启动前配置体检：把"会拒绝启动"的问题挡在重启之前 ---------------------
# 这类错误只在 journalctl 里看得见，现象是 systemd 每 3 秒一轮的重启循环；
# 尤其 [access.user_*] 的键必须对上 [access.users] 里的用户名（模板改过用户名就最容易踩）。
CHECK="$HERE/../ops/check-config.sh"
if [ -f "$CHECK" ]; then
  log "配置体检"
  if ! bash "$CHECK" "$CONF"; then
    echo "配置体检没通过，先不重启（服务尚未启动，未改动运行中的实例）。" >&2
    exit 1
  fi
else
  echo "提示：没找到 ops/check-config.sh，跳过配置体检（$CHECK）"
fi

log "启动服务"
systemctl restart "$SERVICE"

# 必须等到端口真的进入 LISTENING 再做后面的验证。
# 否则 openssl 会因为「连接被拒绝」而握手失败，那是进程没起来，
# 不是「没有 TLS」—— 这样第 5 步会变成假阳性。
log "等待 $PORT 进入 LISTENING"
LISTENING=0
# 90 秒：telemt 启动会自己探一轮 DC 连通性，出网慢时这一步可能就要几十秒（实测 27s），
# 预算小了会把正常慢启动误判成失败
for i in $(seq 1 90); do
  if ss -ltn 2>/dev/null | grep -q ":$PORT "; then LISTENING=1; break; fi
  sleep 1
done
if [ "$LISTENING" = "1" ]; then
  echo "OK：等待 ${i}s 后 $PORT 已在监听"
else
  echo "失败：${PORT} 一直没起来，服务日志如下：" >&2
  journalctl --no-pager -u "$SERVICE" --lines=40 >&2 || true
  exit 1
fi

systemctl --no-pager --lines=15 status "$SERVICE" || true

# --- 5. 验证：这个端口上必须做不出 TLS 握手 ----------------------------------
# 前提已确认端口在监听，所以这里的连接一定能建立 TCP；
# 那么握手再失败，就是协议层没有 TLS，而不是连不上。
log "验证 $PORT 上不存在 TLS 服务"
if ! timeout 5 bash -c "echo > /dev/tcp/127.0.0.1/$PORT" 2>/dev/null; then
  echo "失败：TCP 都连不上，无法判断 TLS 情况" >&2
  exit 1
fi
if printf 'Q' | timeout 8 openssl s_client -connect 127.0.0.1:$PORT >/tmp/tls-probe.log 2>&1; then
  echo "警告：TLS 握手竟然成功了 —— fake TLS 没被真正关掉，检查 [general.modes] tls 这一项" >&2
  grep -E 'subject|issuer|Protocol|Cipher' /tmp/tls-probe.log || true
  exit 1
else
  echo "OK：TLS 握手被拒绝，该端口上没有 TLS 服务，符合无 TLS 要求"
  grep -Ei 'wrong version|unknown protocol|unexpected eof|alert' /tmp/tls-probe.log | head -3 || true
fi

# --- 6. 输出接入信息 ---------------------------------------------------------
# 地址优先用配置里的 public_host：telemt 自己生成链接也用它，保持一致。
# 之前这里无条件用 ifconfig.me，在内网/多层 NAT 的机器上会打出一个连不通的地址。
PUB=$(grab grep -Eo '^public_host[[:space:]]*=[[:space:]]*"[^"]+"' "$CONF" | sed -E 's/.*"([^"]+)"/\1/' | head -1)
if [ -n "$PUB" ]; then
  IP="$PUB"
  IPNOTE="（取自配置里的 public_host）"
else
  IP=$(curl -4 -fsS --max-time 10 https://ifconfig.me 2>/dev/null || echo '<你的公网IP>')
  IPNOTE="（取自 ifconfig.me 的出口地址；若机器在内网，请把 public_host 写进配置）"
fi

# 本机可能根本没有本机级防火墙工具（云主机常在安全组层面放行），别给错指令
if command -v ufw >/dev/null 2>&1; then
  FWHINT="ufw allow $PORT/tcp"
elif command -v firewall-cmd >/dev/null 2>&1; then
  FWHINT="firewall-cmd --permanent --add-port=$PORT/tcp && firewall-cmd --reload"
elif command -v iptables >/dev/null 2>&1; then
  FWHINT="iptables -I INPUT -p tcp --dport $PORT -j ACCEPT"
else
  FWHINT="本机没有 ufw/firewalld/iptables，放行要去云厂商控制台的安全组里加 $PORT/tcp"
fi

# 只打印真正启用的模式。模板默认 classic = false，若照旧无条件打出 Classic 链接，
# 会给出一个连不上的地址 —— 输出必须反映实际状态，不能反映配置意图。
MODE_CLASSIC=$(grab grep -Eo '^classic[[:space:]]*=[[:space:]]*(true|false)' "$CONF" | grab grep -Eo '(true|false)$' | head -1)
MODE_SECURE=$(grab grep -Eo '^secure[[:space:]]*=[[:space:]]*(true|false)' "$CONF" | grab grep -Eo '(true|false)$' | head -1)
MODE_TLS=$(grab grep -Eo '^tls[[:space:]]*=[[:space:]]*(true|false)' "$CONF" | grab grep -Eo '(true|false)$' | head -1)

LINKS=""
if [ "$MODE_SECURE" = "true" ]; then
  LINKS="${LINKS}
  Secure 模式（secret 带 dd 前缀；无 TLS，另加随机包长填充）
    secret:  dd$SECRET
    链接:    tg://proxy?server=$IP&port=$PORT&secret=dd$SECRET
"
fi
if [ "$MODE_CLASSIC" = "true" ]; then
  LINKS="${LINKS}
  Classic 模式（无前缀 secret；纯混淆，telemt 会警告它更易被 DPI 识别）
    secret:  $SECRET
    链接:    tg://proxy?server=$IP&port=$PORT&secret=$SECRET
"
fi
if [ "$MODE_TLS" = "true" ]; then
  LINKS="${LINKS}
  注意：tls = true，这个端口上会存在 fake TLS 握手外观，与「无 TLS」的要求不符。
"
fi
if [ -z "$LINKS" ]; then
  echo "classic/secure/tls 全为 false，这个端口不会接受任何客户端，检查 [general.modes]" >&2
  exit 1
fi

log "接入信息"
cat <<EOF
  服务器:  $IP  $IPNOTE
  端口:    $PORT
$LINKS
  网页版分享链接把 tg://proxy 换成 https://t.me/proxy? 即可。

  防火墙:  $FWHINT

  日志:   journalctl -u $SERVICE -f
  健康:   /usr/local/bin/$SERVICE healthcheck --mode ready $CONF
  改端口: 编辑 $CONF 的 [server] port 后 systemctl restart $SERVICE
EOF
