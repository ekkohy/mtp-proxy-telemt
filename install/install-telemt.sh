#!/usr/bin/env bash
# ============================================================================
#  telemt 引导式安装脚本 —— 无 TLS 模式（Secure / Classic 混淆）
#
#  交互模式（直接跑，一路回车即可）:
#      sudo bash install-telemt.sh
#  非交互（预设值跳过提问，适合批量/CI）:
#      sudo bash install-telemt.sh --yes --port 8443 --mode secure
#      sudo bash install-telemt.sh --port 9443 --public-host proxy.example.com \
#           --quota-gb 200 --max-ips 5
#
#  二进制来源，按优先级：--binary 指定 → 脚本内置（自解压）→ 脚本同目录找
#
#  常用选项：--port --listen --mode --user --secret --public-host --max-conns --max-ips
#            --quota-gb --quota-period --up-mbps --down-mbps --no-limits --api-port --no-api
#            --new-secret
#            --service --run-user --prefix --no-systemd --binary --dry-run --yes
#            （完整说明见仓库 README 的「安装器的全部选项」）
# ============================================================================
set -uo pipefail

SERVICE=telemt
RUN_USER=''          # 默认等于服务名（见参数解析后）：隔离实例应各用自己的账号
PREFIX=/
BIN_SRC=GUESS
PORT=8443
LISTEN_IP=0.0.0.0
MODE=secure            # secure | secure+classic | classic
USERNAME=me
SECRET=auto
NEW_SECRET=no
PUBLIC_HOST=auto
WITH_LIMITS=yes
MAX_CONNS=8
MAX_IPS=3
QUOTA_GB=100
QUOTA_PERIOD=monthly   # daily | weekly | monthly | none
UP_MBPS=10
DOWN_MBPS=50
API=yes
API_PORT=9091
USE_SYSTEMD=yes
ASSUME_NO=yes
DRY=no
YES=no
STOP_FIRST=no
# 限制段的幂等标记：与 ops/apply-limits.sh 的 MARK 必须逐字一致（见写配置处的注释）
LIMIT_MARK='# ==== 使用限制（apply-limits） ===='

C_G='\033[1;36m'; C_R='\033[1;31m'; C_Y='\033[1;33m'; C_0='\033[0m'
log()  { printf "\n${C_G}==> %s${C_0}\n" "$*"; }
warn() { printf "${C_Y}警告: %s${C_0}\n" "$*" >&2; }
die()  { printf "${C_R}错误: %s${C_0}\n" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 参数解析 --
while [ $# -gt 0 ]; do
  case "$1" in
    --yes)         YES=yes ;;
    --binary)      BIN_SRC=${2:?--binary 需要路径}; shift ;;
    --port)        PORT=${2:?}; shift ;;
    --listen)      LISTEN_IP=${2:?}; shift ;;
    --mode)        MODE=${2:?}; shift ;;
    --user)        USERNAME=${2:?}; shift ;;
    --run-user)    RUN_USER=${2:?}; shift ;;
    --secret)      SECRET=${2:?}; shift ;;
    --new-secret)  NEW_SECRET=yes; SECRET=auto; shift ;;
    --public-host) PUBLIC_HOST=${2:?}; shift ;;
    --max-conns)   MAX_CONNS=${2:?}; shift ;;
    --max-ips)     MAX_IPS=${2:?}; shift ;;
    --quota-gb)    QUOTA_GB=${2:?}; shift ;;
    --quota-period) QUOTA_PERIOD=${2:?}; shift ;;
    --up-mbps)     UP_MBPS=${2:?}; shift ;;
    --down-mbps)   DOWN_MBPS=${2:?}; shift ;;
    --no-limits)   WITH_LIMITS=no ;;
    --api-port)    API_PORT=${2:?}; shift ;;
    --no-api)      API=no ;;
    --no-systemd)  USE_SYSTEMD=no ;;
    --prefix)      PREFIX=${2:?}; shift ;;
    --service)     SERVICE=${2:?}; shift ;;
    --dry-run)     DRY=yes ;;
    -h|--help)     sed -n '2,/^# ==/p' "$0"; exit 0 ;;
    *) die "未知参数: $1（--help 看用法）" ;;
  esac
  shift
done

# 服务账号默认与服务同名。理由：配置权限是 root:<服务账号> + 0640，若多个实例共用一个
# 系统账号（比如都用 telemt），实例之间就能互读对方的 secret；用 --service 起隔离实例时
# 各用自己的账号才是真隔离。
RUN_USER=${RUN_USER:-$SERVICE}
case "$RUN_USER" in
  ''|root|daemon|bin|sys|nobody) die "--run-user 不能用 '$RUN_USER'" ;;
esac
printf '%s' "$RUN_USER" | grep -Eq '^[a-z_][a-z0-9_-]{0,30}$' \
  || die "--run-user 的名字不合法（要小写字母/下划线开头，只含 a-z0-9_-）: $RUN_USER"

CONF_DIR="$PREFIX/etc/$SERVICE"
CONF="$CONF_DIR/$SERVICE.toml"
DATA_DIR="$PREFIX/var/lib/$SERVICE"
BIN_DIR="$PREFIX/usr/local/bin"
BIN="$BIN_DIR/$SERVICE"
UNIT="/etc/systemd/system/$SERVICE.service"

# 非 tty（例如 ssh 管道执行）时必须自动采用默认值，否则会卡在 read 上
[ -t 0 ] || { [ "$YES" = "yes" ] || warn "标准输入不是终端，改用默认值（要自定义请用命令行参数或 --yes）"; YES=yes; }

ask() {  # ask <变量名> <提示> <默认值> [正则]
  local __v=$1 __q=$2 __d=$3 __re=${4:-} __in __eof
  local __cur=${!1:-}
  if [ "$YES" = "yes" ] && [ -n "$__cur" ]; then return 0; fi
  while :; do
    printf '%s' "$__q [${__d}]: "
    __in=''; __eof=no
    IFS= read -r __in || __eof=yes
    [ -z "$__in" ] && __in="$__d"
    if [ -n "$__re" ] && ! printf '%s' "$__in" | grep -Eq "$__re"; then
      # EOF 且默认值不合法时必须退出：否则 continue 会再次 read 到 EOF，无限循环卡死
      if [ "$__eof" = "yes" ]; then
        die "非交互模式下无法提问，且默认值 '$__in' 不合法。请用对应的命令行参数显式指定"
      fi
      warn "取值不合法，重新输入"; continue
    fi
    printf -v "$__v" '%s' "$__in"
    return 0
  done
}
yn() {  # yn <变量名> <提示> <yes|no>
  local __v=$1 __q=$2 __d=$3 __in __eof
  local __cur=${!1:-}
  if [ "$YES" = "yes" ] && [ -n "$__cur" ]; then return 0; fi
  while :; do
    printf '%s' "$__q [${__d}]: "
    __in=''; __eof=no
    IFS= read -r __in || __eof=yes
    [ -z "$__in" ] && __in="$__d"
    case "$__in" in
      y|Y|yes|YES) __in=yes ;;
      n|N|no|NO)   __in=no ;;
      *) if [ "$__eof" = "yes" ]; then die "非交互模式下无法提问，请用 --yes 或对应参数指定"; fi
         warn "回答 yes 或 no"; continue ;;
    esac
    printf -v "$__v" '%s' "$__in"
    return 0
  done
}

# ------------------------------------------------------- 定位/校验二进制 --
extract_embedded() {  # 有内置负载就解出来，打印路径；没有则返回非 0
  # 负载每行都带 "# " 前缀：即便 bash 解析到这一段，每行都是注释，不会被当命令执行，
  # 于是 mtp-proxy-install-bundled.sh 仍然能整文件通过 bash -n
  grep -q '^# __TELEMT_PAYLOAD_BEGIN__$' "$0" 2>/dev/null || return 1
  local tmp
  tmp=$(mktemp /tmp/telemt-payload.XXXXXX) || return 1
  if ! awk '/^# __TELEMT_PAYLOAD_BEGIN__$/{f=1;next} /^# __TELEMT_PAYLOAD_END__$/{exit} f{sub(/^# /,"");print}' "$0" \
       | base64 -d > "$tmp"; then
    rm -f "$tmp"; return 1
  fi
  chmod 0755 "$tmp"
  printf '%s' "$tmp"
}

locate_binary() {
  if [ "$BIN_SRC" != "GUESS" ]; then
    [ -f "$BIN_SRC" ] || die "--binary 指向的文件不存在: $BIN_SRC"
    return 0
  fi
  local p
  if p=$(extract_embedded); then
    BIN_SRC="$p"; trap 'rm -f "$BIN_SRC"' EXIT
    echo "使用脚本内置的二进制（自解压）"
    return 0
  fi
  # 三种命名都要能找到：与实例同名的、上游风格的、发布资产名（mtp-proxy- 前缀）
  for p in "$(dirname "$0")/$SERVICE"-*-x86_64-linux-musl-static \
           "$(dirname "$0")"/telemt-*-x86_64-linux-musl-static \
           "$(dirname "$0")"/mtp-proxy-*-x86_64-linux-musl-static; do
    [ -f "$p" ] && { BIN_SRC="$p"; echo "使用同目录的二进制：$p"; return 0; }
  done
  die "找不到静态二进制。用 --binary <路径> 指定，或把它和脚本放同一目录"
}

check_binary() {
  head -c 4 "$BIN_SRC" | grep -qa 'ELF' || die "$BIN_SRC 不是 ELF 文件（拿成 Windows 的 .exe 了？）"
  if command -v readelf >/dev/null 2>&1; then
    if readelf -d "$BIN_SRC" 2>/dev/null | grep -q NEEDED; then
      die "这个产物有动态依赖，不是静态单文件，换掉它：$(readelf -d "$BIN_SRC" | grep NEEDED | head -3 | tr '\n' ' ')"
    fi
    echo "静态性 OK：readelf -d 里没有 NEEDED"
  else
    echo "提示：本机没有 readelf，静态性只能靠 $BIN_SRC 的来源保证"
  fi
}

# ---------------------------------------------------------------- 预检查 --
[ "$(id -u)" = "0" ] || die "需要 root（sudo bash $0）"
[ "$(uname -m)" = "x86_64" ] || die "产物是 x86_64，本机是 $(uname -m)，不匹配"
log "环境检查"
echo "内核 $(uname -r) / arch $(uname -m)"
command -v systemctl >/dev/null && echo "systemd 可用" || { echo "没有 systemd，改用 --no-systemd 手工运行"; USE_SYSTEMD=no; }
locate_binary
check_binary

case "$MODE" in secure|secure+classic|classic) : ;; *) MODE='' ;; esac
case "$QUOTA_PERIOD" in daily|weekly|monthly|none) : ;; *) QUOTA_PERIOD='' ;; esac

# ---------------------------------------------------------------- 收集配置 --
log "引导设置（直接回车用中括号里的默认值）"
ask PORT       '监听端口'            "$PORT"     '^[0-9]{2,5}$'
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65534 ] || die "端口范围 1-65534"
ask LISTEN_IP  '绑定地址'            "$LISTEN_IP"
ask MODE       '模式 secure | secure+classic | classic' "$MODE" '^(secure|secure\+classic|classic)$'
ask USERNAME   '用户名（仅用于管理）' "$USERNAME" '^[A-Za-z0-9_-]{1,32}$'

# 重配置时默认沿用已有配置里的 secret。secret 就是访问凭据，客户端里存的就是它：
# 换端口、改限速本来不该让已接入的客户端失效，所以只要没明确要新的，就从旧配置的
# [access.users] 表里把值抠出来接着用。要换用 --new-secret 或直接 --secret。
OLD_SECRET=''
if [ -f "$CONF" ]; then
  OLD_SECRET=$(awk '
    /^[[:space:]]*\[/ { in_u = ($0 ~ /^[[:space:]]*\[access\.users\][[:space:]]*$/); next }
    in_u && /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*"[0-9a-f]{32}"[[:space:]]*$/ {
      if (match($0, /[0-9a-f]{32}/)) { print substr($0, RSTART, RLENGTH); exit }
    }' "$CONF" 2>/dev/null || true)
fi
if [ "$NEW_SECRET" = no ] && [ "$SECRET" = auto ] && [ -n "$OLD_SECRET" ]; then
  SECRET=$OLD_SECRET
  warn '检测到已有配置，本次沿用其中的 secret：改端口/限速不会让已接入的客户端失效。要换新的用 --new-secret，或直接 --secret <32位十六进制>'
fi
if [ "$NEW_SECRET" = yes ] && [ -n "$OLD_SECRET" ]; then
  warn '按 --new-secret 生成新 secret：所有已接入客户端的链接都会失效，需要重新导入'
fi
if [ "$SECRET" = "auto" ]; then
  yn  ASK_SECRET '自己输入 secret？（选 no 则随机生成）' no
  if [ "${ASK_SECRET:-no}" = "yes" ]; then
    ask SECRET '32 位十六进制 secret' '' '^[0-9a-f]{32}$'
  fi
fi
[ "$SECRET" = "auto" ] && SECRET=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')

if [ "$PUBLIC_HOST" = "auto" ]; then
  DETECTED=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
  [ -z "$DETECTED" ] && DETECTED=$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
  ask PUBLIC_HOST '客户端要连的地址（IP 或域名）' "${DETECTED:-127.0.0.1}"
fi

if [ "$WITH_LIMITS" != "no" ]; then
  yn WITH_LIMITS '加使用限制（并发/来源 IP/流量配额/限速）？' yes
fi
if [ "$WITH_LIMITS" = "yes" ]; then
  ask MAX_CONNS    '单用户最大并发 TCP 连接数'        "$MAX_CONNS"  '^[0-9]{1,4}$'
  ask MAX_IPS      '同一 secret 允许的不同来源 IP 数' "$MAX_IPS"    '^[0-9]{1,4}$'
  ask QUOTA_GB     '每周期流量配额（GB，0=不限）'      "$QUOTA_GB"  '^[0-9]{1,6}$'
  ask QUOTA_PERIOD '配额重置周期 daily|weekly|monthly|none' "$QUOTA_PERIOD" '^(daily|weekly|monthly|none)$'
  ask DOWN_MBPS    '下行限速 Mbps（0=不限）'           "$DOWN_MBPS" '^[0-9]{1,5}$'
  ask UP_MBPS      '上行限速 Mbps（0=不限）'           "$UP_MBPS"   '^[0-9]{1,5}$'
fi

ask API_PORT '控制 API 端口（仅绑 127.0.0.1，0=不启用）' "$API_PORT" '^[0-9]{2,5}$'
[ "$API_PORT" = "0" ] && API=no
if [ "$USE_SYSTEMD" = "yes" ]; then yn USE_SYSTEMD '安装 systemd 服务并开机自启？' yes; fi

# ------------------------------------------------------------- 端口占用预检 --
# 不要等启动失败才发现端口被占。但要区分"别人占着"和"我们自己占着"：
# 重复运行本脚本给同一实例改配置时，端口正是自家服务在听，此时应当放行
log '端口占用检查'
if ss -Htln "( sport = :$PORT )" 2>/dev/null | grep -q ":$PORT "; then
  OWN=no
  if [ "$USE_SYSTEMD" = "yes" ] && systemctl is-active --quiet "$SERVICE"; then
    MYPID=$(systemctl show "$SERVICE" -p MainPID --value)
    if [ -n "$MYPID" ] && [ "$MYPID" != "0" ] \
       && ss -Htlnp "( sport = :$PORT )" 2>/dev/null | grep -q "pid=$MYPID,"; then
      OWN=yes
    fi
  fi
  if [ "$OWN" = "yes" ]; then
    echo "$PORT 由本服务（pid $MYPID）自己在听 → 视为重新配置，稍后会先 stop 再 start"
    STOP_FIRST=yes
  else
    ss -Htlnp "( sport = :$PORT )" 2>/dev/null | head -2
    die "端口 $PORT 已被其它进程占用，换一个（--port 9443）或先停掉占用者"
  fi
else
  echo "$PORT 空闲"
fi

# WITH_LIMITS 恒为非空（yes/no），所以不能用 ${WITH_LIMITS:+...} —— 那样无论选没选限制
# 都会把明细拼上去，摘要会显示成"no（并发 8 / IP 3 ...）"这种自相矛盾的话
if [ "$WITH_LIMITS" = "yes" ]; then
  LIMITS_NOTE="yes（并发 $MAX_CONNS / IP $MAX_IPS / 配额 $QUOTA_GB GB 每 $QUOTA_PERIOD / 限速 ${DOWN_MBPS}↓ ${UP_MBPS}↑ Mbps）"
else
  LIMITS_NOTE="no"
fi

log "将写入的配置"
CATALOG="  二进制     $BIN
  配置       $CONF
  数据目录   $DATA_DIR
  服务账号   $RUN_USER $(id "$RUN_USER" >/dev/null 2>&1 && echo '(已存在)' || echo '(将新建)')
  端口       $PORT (bind $LISTEN_IP)
  模式       $MODE   （tls 恒为 false：不含任何 TLS，也不做 fake TLS 外观）
  用户名     $USERNAME
  secret     $SECRET
  客户端地址 $PUBLIC_HOST
  使用限制   $LIMITS_NOTE
  控制 API   $API (127.0.0.1:$API_PORT)
  systemd    $USE_SYSTEMD"
echo "$CATALOG"
if [ "$YES" != "yes" ]; then yn GO '确认执行？' yes; [ "${GO:-yes}" = "yes" ] || { echo '已取消，未改动系统'; exit 0; }; fi
[ "$DRY" = "yes" ] && { log "dry-run：到此为止，不写盘"; exit 0; }

# ---------------------------------------------------- middle-end 可达性 --
log '探测 Telegram middle-end（8888）'
ME=true
for h in 149.154.175.100 149.154.167.91 149.154.171.5 149.154.175.50; do
  if timeout 6 bash -c "echo > /dev/tcp/$h/8888" 2>/dev/null; then echo "  $h:8888 可达"; break; fi
  echo "  $h:8888 不通"; ME=false
done
[ "$ME" = "false" ] && echo '  全部不通 → 用 Direct 直连 DC（8888 常被机房过滤，属正常）'

# ------------------------------------------------------ 服务用户与目录 --
# 必须在写配置之前创建用户。配置要 chown root:$RUN_USER + 0640，用户不存在时这条 chown
# 会失败；一旦失败被悄悄兜过去，剩下 0640 root:root —— 服务用户读不到自己的配置，
# 报 Config error: Permission denied (os error 13)，systemd 反复重启。
# 在全新机器上这是必经路径（不是只有重装才碰到），所以宁可在这里显式建、并让它失败即止。
log '准备服务用户与目录'
id "$RUN_USER" >/dev/null 2>&1 \
  || useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$RUN_USER" \
  || die "创建服务账号 $RUN_USER 失败（它要留给服务专用；换一名：--run-user 别的名字）"
mkdir -p "$CONF_DIR" "$DATA_DIR" || die "创建 $CONF_DIR / $DATA_DIR 失败"
chown "$RUN_USER":"$RUN_USER" "$DATA_DIR" || die "chown $DATA_DIR 失败"
echo "  服务用户 $RUN_USER (uid $(id -u "$RUN_USER"))，数据目录 $DATA_DIR"

# ---------------------------------------------------------------- 写配置 --
log '写配置'
# 从决定改配置这一刻起，任何失败都要把配置还原成原来的样子：此时服务还没被重启，
# 进程仍在跑旧配置，若留下新配置，下次重启就会用上一份没验证过的。
# 所以这两个helper要在备份之后就定义好，后面每一步（含写权限、装二进制、起服务）都用它。
restore_prestart() {
  if [ -n "$BAK" ]; then
    cp -a "$BAK" "$CONF"
    echo "已恢复原配置文件（服务未被重启，仍在跑原来的二进制和配置）"
  else
    rm -f "$CONF"
    [ "$USE_SYSTEMD" = "yes" ] && systemctl disable "$SERVICE" >/dev/null 2>&1 || true
  fi
}
fail_prestart() { printf "${C_R}错误: %s${C_0}\n" "$*" >&2; restore_prestart; exit 1; }

BAK=''
if [ -f "$CONF" ]; then
  BAK="$CONF.bak.$(date +%s)"
  cp -a "$CONF" "$BAK"
  echo "已有配置，备份到 $BAK"
fi

{
  cat <<EOF
# 由 install-telemt.sh 生成于 $(date -u '+%F %T UTC')
# 模式：$MODE，无 TLS（含 fake TLS 外观）

[general]
use_middle_proxy = $ME
log_level = "normal"

[general.modes]
classic = $( [ "$MODE" = "secure" ] && echo false || echo true )
secure  = $( [ "$MODE" = "classic" ] && echo false || echo true )
tls     = false

[general.links]
show = "*"
public_host = "$PUBLIC_HOST"

[server]
port = $PORT

[[server.listeners]]
ip = "$LISTEN_IP"

[access.users]
$USERNAME = "$SECRET"
EOF
  if [ "$API" = "yes" ]; then
    cat <<EOF

[server.api]
enabled = true
listen = "127.0.0.1:$API_PORT"
whitelist = ["127.0.0.1/32", "::1/128"]
EOF
  else
    printf '\n[server.api]\nenabled = false\n'
  fi
  cat <<'EOF'

[censorship]
mask = false
tls_emulation = false
EOF
  if [ "$WITH_LIMITS" = "yes" ]; then
    # 标记行必须写，且必须与 ops/apply-limits.sh 里的 MARK 逐字一致：那个脚本靠
    # "截到标记行为止"做幂等替换。安装器不写标记的话，事后跑 apply-limits.sh 找不到
    # 可替换的段落，就会再追加一份 [access.user_*] 表 → TOML 重复表 → telemt 拒绝启动，
    # 现象是 systemd 每 3 秒一轮重启（这条是实测出来的，被 ops/check-config.sh 拦下过）。
    printf '%s\n' "$LIMIT_MARK"
    # 这些是 [access] 下的并列 map，不是 [access.users] 的字段
    echo
    [ "$MAX_CONNS" != "0" ] && printf '[access.user_max_tcp_conns]\n%s = %s\n\n' "$USERNAME" "$MAX_CONNS"
    [ "$MAX_IPS"   != "0" ] && printf '[access.user_max_unique_ips]\n%s = %s\n\n' "$USERNAME" "$MAX_IPS"
    if [ "$QUOTA_GB" != "0" ] && [ "$QUOTA_PERIOD" != "none" ]; then
      # 硬约束：设了 quota_periods 就必须有正的 user_data_quota，否则 telemt 拒绝启动
      printf '[access.user_data_quota]\n%s = %s\n\n' "$USERNAME" "$(( QUOTA_GB * 1073741824 ))"
      printf '[access.user_quota_periods]\n%s = "%s"\n\n' "$USERNAME" "$QUOTA_PERIOD"
    fi
    if [ "$UP_MBPS" != "0" ] || [ "$DOWN_MBPS" != "0" ]; then
      printf '[access.user_rate_limits.%s]\nup_bps = %s\ndown_bps = %s\n' "$USERNAME" "$(( UP_MBPS * 1000000 ))" "$(( DOWN_MBPS * 1000000 ))"
    fi
  fi
} > "$CONF.tmp" || die "生成配置失败"

mv -f "$CONF.tmp" "$CONF"
# 配置里含 secret，必须让服务用户读得到、同时别给其他本机用户读：
# 0644 root:root（mv 后的默认值）会把 secret 泄露给同机任何账号；
# 0640 root:root 则服务用户直接 Permission denied 起不来。正确做法是 root:服务组 + 0640
# 这里刻意不写 `|| chown root` 之类的兜底：那会把"组不存在"降级成一个看起来正常的错误权限，
# 而且是没有任何表面症状的错误（直到下次重启才炸）。失败就直接报错并还原。
chown "root:$RUN_USER" "$CONF" || fail_prestart "chown root:$RUN_USER 失败：组 $RUN_USER 存在吗？"
chmod 0640 "$CONF" || fail_prestart "chmod 0640 失败"
CONF_OWN=$(stat -Lc '%U:%G' "$CONF")
CONF_MODE=$(stat -Lc '%a' "$CONF")
[ "$CONF_OWN" = "root:$RUN_USER" ] && [ "$CONF_MODE" = "640" ] \
  || fail_prestart "配置权限渲染成 $CONF_MODE $CONF_OWN，期望 640 root:$RUN_USER"
if command -v runuser >/dev/null 2>&1; then
  # 直接以服务用户身份试读：这是"能不能起来"的唯一真实判据，比推断权限规则可靠
  if runuser -u "$RUN_USER" -- test -r "$CONF" 2>/dev/null; then READABLE='服务用户可读'; else READABLE='UNREADABLE'; fi
else
  READABLE='unknown'   # 没有 runuser 就不假装验证过
fi
echo "  配置 $CONF（$CONF_MODE $CONF_OWN，$READABLE）"
[ "$READABLE" = "UNREADABLE" ] && fail_prestart "服务用户 $RUN_USER 实际读不到 $CONF，即使权限看起来对也别继续"
if [ -n "$BAK" ]; then
  # 备份同样含 secret，而 cp -a 会继承源文件（0644）的权限，一并收紧
  chown "root:$RUN_USER" "$BAK" 2>/dev/null || chown root "$BAK"
  chmod 0600 "$BAK"
fi

# --------------------------------------------------------- 装二进制/服务 --
log '安装二进制'
# 失败回滚用的是写配置阶段就定义好的 restore_prestart / fail_prestart
# BIN_DIR 也要建：用 --prefix 隔离安装时它并不存在，漏建会让 install 直接失败
mkdir -p "$BIN_DIR"
NEW_SHA=$(sha256sum "$BIN_SRC" | cut -d' ' -f1)
if [ -x "$BIN" ] && [ "$(sha256sum "$BIN" | cut -d' ' -f1)" = "$NEW_SHA" ]; then
  echo "二进制未变化，跳过安装（SHA256 $NEW_SHA）"
else
  # 先写临时名再 rename：直接覆写正在运行的可执行文件会 ETXTBSY
  install -m 0755 "$BIN_SRC" "$BIN.new" || fail_prestart "写入 $BIN.new 失败（目录不可写？磁盘满？）"
  mv -f "$BIN.new" "$BIN" || fail_prestart "移动到 $BIN 失败"
  [ -x "$BIN" ] || fail_prestart "$BIN 不存在或不可执行"
  echo "已安装 $BIN（SHA256 $NEW_SHA）"
fi
"$BIN" --version || fail_prestart "二进制装上了但跑不起来（架构不对？本机 $(uname -m)）"

if [ "$USE_SYSTEMD" = "yes" ]; then
  log '安装 systemd 单元'
  # 非 root 用户绑 1-1023 必须带 CAP_NET_BIND_SERVICE，否则 EACCES 起不来。
  # 我们默认推荐 8443 这种高位端口，此时不需要任何 capability（更严）；
  # 只有你显式选了低位端口才加上，别无条件给（白给的攻击面）
  if [ "$PORT" -lt 1024 ] 2>/dev/null; then
    CAP_LINES="CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE"
    echo "端口 $PORT 是低位端口，已为服务加 CAP_NET_BIND_SERVICE"
  else
    CAP_LINES="CapabilityBoundingSet=
AmbientCapabilities="
  fi
  cat > "$UNIT.tmp" <<EOF
[Unit]
Description=$SERVICE MTProxy (no TLS)
Documentation=https://github.com/telemt/telemt
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_USER
# ProtectSystem=strict 下根目录只读，必须给一个可写工作目录放配额快照
WorkingDirectory=$DATA_DIR
ExecStart=$BIN run $CONF
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DATA_DIR
$CAP_LINES

[Install]
WantedBy=multi-user.target
EOF
  mv -f "$UNIT.tmp" "$UNIT"
  systemctl daemon-reload
  systemctl enable "$SERVICE" >/dev/null 2>&1
  echo "单元 $UNIT 已就绪并设为开机自启"
fi

# ------------------------------------------------------------ 启动+回滚 --
log '启动'
rollback() {
  printf "${C_R}启动失败，开始回滚${C_0}\n" >&2
  if [ "$USE_SYSTEMD" = "yes" ]; then
    # 必须先 stop：单元可能正带着坏配置/坏二进制在 Restart=on-failure 里死循环
    systemctl stop "$SERVICE" 2>/dev/null || true
  fi
  if [ -n "$BAK" ]; then
    cp -a "$BAK" "$CONF"
    echo "配置已恢复到 $BAK 的内容"
    if [ "$USE_SYSTEMD" = "yes" ]; then
      systemctl restart "$SERVICE" 2>/dev/null || true
      sleep 3
      if systemctl is-active --quiet "$SERVICE"; then
        echo "旧配置已重新跑起来"
      else
        printf "${C_R}旧配置也起不来（多半是二进制本身的问题，不是配置），服务已停用等待处理${C_0}\n" >&2
        systemctl disable "$SERVICE" 2>/dev/null || true
      fi
    fi
  else
    # 全新安装失败：不留坏配置，也不留一个会一直重启的单元
    rm -f "$CONF"
    if [ "$USE_SYSTEMD" = "yes" ]; then
      systemctl disable "$SERVICE" 2>/dev/null || true
      echo "已删除新配置并取消开机自启；单元文件保留在 $UNIT 供排查"
    fi
  fi
}
if [ "$USE_SYSTEMD" = "yes" ]; then
  # 重新配置时先显式 stop：旧进程若还占着端口，下面的就绪探测会被旧监听骗过，
  # 那样即使新进程起不来也会显示"监听正常"，回滚逻辑形同虚设
  if [ "$STOP_FIRST" = "yes" ]; then systemctl stop "$SERVICE"; sleep 2; fi
  systemctl restart "$SERVICE"
else
  if [ "$STOP_FIRST" = "yes" ]; then pkill -f "$BIN run $CONF" 2>/dev/null || true; sleep 2; fi
  # setsid + nohup：脱离本次 SSH 会话，否则脚本一退出进程就被带走
  setsid nohup su -s /bin/bash "$RUN_USER" -c "$BIN run $CONF" >/var/log/$SERVICE.out 2>&1 &
fi
UP=no
# 90 秒：telemt 启动会先自行探测各 DC 的连通性，机房出网抖动时这一段可能就要几十秒，
# 预算给小了会把正常的慢启动误判成失败并回滚
for i in $(seq 1 90); do
  ss -Htln "( sport = :$PORT )" 2>/dev/null | grep -q ":$PORT " && { UP=yes; break; }
  sleep 1
done
if [ "$UP" != "yes" ]; then
  if [ "$USE_SYSTEMD" = "yes" ]; then journalctl --no-pager -u "$SERVICE" --lines=30 >&2; else tail -30 /var/log/$SERVICE.out >&2; fi
  rollback
  exit 1
fi
echo "监听正常（等 ${i}s）"

# ---------------------------------------------------------------- 验证 --
log '验证'
if command -v openssl >/dev/null 2>&1; then
  if printf 'Q' | timeout 8 openssl s_client -connect 127.0.0.1:$PORT >/tmp/$SERVICE-tls.log 2>&1; then
    warn "TLS 握手竟然成功，说明 tls 没关掉，检查 $CONF 的 [general.modes]"
  else
    echo 'OK：该端口上做不出 TLS 握手（符合无 TLS 要求）'
  fi
else
  echo '提示：没有 openssl，跳过 TLS 反验（apt install openssl）'
fi
if [ "$API" = "yes" ]; then
  echo -n '健康检查: '
  curl -s --max-time 5 "http://127.0.0.1:$API_PORT/v1/health"; echo
fi

log '接入信息'
PREFIX_SECRET=$SECRET
[ "$MODE" = "secure" ] && PREFIX_SECRET="dd$SECRET"
[ "$MODE" = "secure+classic" ] && PREFIX_SECRET="dd$SECRET（或裸 $SECRET）"
cat <<EOF
  服务器:  $PUBLIC_HOST
  端口:    $PORT
  模式:    $MODE

  链接:  tg://proxy?server=$PUBLIC_HOST&port=$PORT&secret=$PREFIX_SECRET

  网页版：把 tg://proxy 换成 https://t.me/proxy?

  防火墙: 本机没有 ufw/firewalld/iptables 的话，去云厂商安全组放行 $PORT/tcp

  改端口/限速/模式：重跑同一条命令（换 --port 等参数即可，secret 会自动沿用）
  日志:   journalctl -u $SERVICE -f
  健康:   curl -s http://127.0.0.1:$API_PORT/v1/health
  卸载:   systemctl disable --now $SERVICE && rm $UNIT && systemctl daemon-reload
EOF
