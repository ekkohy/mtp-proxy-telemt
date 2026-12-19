#!/usr/bin/env bash
# ============================================================================
#  telemt 引导式安装脚本 —— 无 TLS 模式（Secure / Classic 混淆）
#
#  交互模式（直接跑，先弹菜单：安装 / 卸载 / 改端口 / 改 secret / 看接入信息）:
#      sudo bash install-telemt.sh
#  非交互（给了 --yes 或 stdin 不是终端就不弹菜单，直接按参数走，旧行为不变）:
#      sudo bash install-telemt.sh --yes --port 8443 --mode secure
#      sudo bash install-telemt.sh --port 9443 --public-host proxy.example.com \
#           --quota-gb 200 --max-ips 5
#
#  四个动作互斥，不给就是安装（给了就不弹菜单）:
#      （默认）             安装 / 重新配置
#      --uninstall          卸载。默认全删：单元、二进制、配置、数据、服务账号、mtp 命令
#                           非交互必须再带 --purge 才真删；只拆服务、留配置与数据用 --keep-data
#      --change-port <端口> 只改监听端口，secret 与其它设置原样保留
#      --rotate-secret      只换 secret，端口与其它设置原样保留（旧链接作废）
#      --show-info          只打印接入信息，不改动任何东西
#
#  改端口/改 secret 不重跑整套安装：安装会按脚本默认值重写限速、配额、模式，而这些是
#  当初独立调过的。所以这两个动作只在配置文件里改那一行，重启并确认监听，起不来就还原备份。
#
#  装完多一个快捷命令（--no-helper 关掉）:
#      mtp status   运行状态     mtp link    接入信息（链接地址 / 服务器 / 端口 / secret）
#      mtp port N   改端口       mtp secret  换 secret
#      mtp start|stop|restart|logs           mtp uninstall [--purge]
#      多实例用 -s 指定：mtp status -s telemt2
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
RUN_USER_GIVEN=no    # 命令行是否显式给了 --run-user（改端口/换 secret 时决定要不要跟单元里的值对齐）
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
# 动作：'' 表示未定（交互式弹菜单，非交互按 install），其余见文件头
ACTION=''
NEW_PORT=''
PURGE=no               # 卸载：非交互时必须显式给出才真删配置/数据
KEEP_DATA=no           # 卸载：只拆服务，保留配置与数据
MAKE_HELPER=yes        # 是否生成 mtp 快捷命令
HELPER_MARK='# mtp-proxy 快捷命令（由 install-telemt.sh 生成，别手改）'
# 限制段的幂等标记：与 ops/apply-limits.sh 的 MARK 必须逐字一致（见写配置处的注释）
LIMIT_MARK='# ==== 使用限制（apply-limits） ===='

C_G='\033[1;36m'; C_R='\033[1;31m'; C_Y='\033[1;33m'; C_0='\033[0m'
log()  { printf "\n${C_G}==> %s${C_0}\n" "$*"; }
warn() { printf "${C_Y}警告: %s${C_0}\n" "$*" >&2; }
die()  { printf "${C_R}错误: %s${C_0}\n" "$*" >&2; exit 1; }
die_two_actions() { die "只能选一个动作（--uninstall / --change-port / --rotate-secret / --show-info 互斥）"; }

# ---------------------------------------------------------------- 参数解析 --
while [ $# -gt 0 ]; do
  case "$1" in
    --yes)         YES=yes ;;
    --binary)      BIN_SRC=${2:?--binary 需要路径}; shift ;;
    --port)        PORT=${2:?}; shift ;;
    --listen)      LISTEN_IP=${2:?}; shift ;;
    --mode)        MODE=${2:?}; shift ;;
    --user)        USERNAME=${2:?}; shift ;;
    --run-user)    RUN_USER=${2:?}; shift; RUN_USER_GIVEN=yes ;;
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
    --uninstall)     [ -z "$ACTION" ] || die_two_actions; ACTION=uninstall ;;
    --purge)       PURGE=yes ;;
    --keep-data)   KEEP_DATA=yes ;;
    --change-port) [ -z "$ACTION" ] || die_two_actions; ACTION=change-port; NEW_PORT=${2:?--change-port 需要端口}; shift ;;
    --rotate-secret) [ -z "$ACTION" ] || die_two_actions; ACTION=rotate-secret ;;
    --show-info)     [ -z "$ACTION" ] || die_two_actions; ACTION=show-info ;;
    --no-helper)   MAKE_HELPER=no ;;
    -h|--help)     sed -n '2,/^# ==/p' "$0"; exit 0 ;;
    *) die "未知参数: $1（--help 看用法）" ;;
  esac
  shift
done

# --prefix /（默认值）会拼出 //etc/telemt/telemt.toml 这种路径：POSIX 下连续斜杠等于一个斜杠，
# 功能没问题，但它在单元文件里，而 mtp 菜单/报错是从单元里读路径的，于是人看到的是「//etc/...」，
# 像坏了。做法：PREFIX 归一（压掉重复斜杠、去掉尾部斜杠，空值仍算 /），另外给一份去掉尾斜杠的
# PROOT 专门用来拼路径 —— 根前缀时它是空串，"$PROOT/etc/x" 得到 /etc/x 而不是 //etc/x。
norm_prefix() {
  local p=${1:-/}
  case $p in *//*) p=$(printf '%s' "$p" | sed 's://*:/:g') ;; esac
  p=${p%/}
  [ -n "$p" ] || p=/
  printf '%s' "$p"
}
PREFIX=$(norm_prefix "$PREFIX")
# PROOT 才是拿来拼路径的那个：根前缀时它是空串（"$PROOT/etc/x" -> /etc/x），其它前缀原样
if [ "$PREFIX" = / ]; then PROOT=; else PROOT=$PREFIX; fi

# 服务账号默认与服务同名。理由：配置权限是 root:<服务账号> + 0640，若多个实例共用一个
# 系统账号（比如都用 telemt），实例之间就能互读对方的 secret；用 --service 起隔离实例时
# 各用自己的账号才是真隔离。
RUN_USER=${RUN_USER:-$SERVICE}
case "$RUN_USER" in
  ''|root|daemon|bin|sys|nobody) die "--run-user 不能用 '$RUN_USER'" ;;
esac
printf '%s' "$RUN_USER" | grep -Eq '^[a-z_][a-z0-9_-]{0,30}$' \
  || die "--run-user 的名字不合法（要小写字母/下划线开头，只含 a-z0-9_-）: $RUN_USER"

CONF_DIR="$PROOT/etc/$SERVICE"
CONF="$CONF_DIR/$SERVICE.toml"
DATA_DIR="$PROOT/var/lib/$SERVICE"
BIN_DIR="$PROOT/usr/local/bin"
BIN="$BIN_DIR/$SERVICE"
UNIT="/etc/systemd/system/$SERVICE.service"
# 快捷命令 mtp 要用的东西：留一份去掉内置负载的安装器正文（改端口/改 secret/卸载都用得着，
# 而且不需要再解出 28MB 二进制），外加一份本前缀下的实例清单，供多实例时 -s 选择
SHARE_DIR="$PROOT/usr/local/share/mtp"
REGISTRY="$SHARE_DIR/services"
STORED="$SHARE_DIR/install-telemt.sh"
HELPER="$BIN_DIR/mtp"

# 非 tty（例如 ssh 管道执行）时必须自动采用默认值，否则会卡在 read 上
# 但「只打印接入信息」这种一个值都不改的动作不该为此警告：以前 `ssh 主机 mtp link` 会冒出
# 一句「改用默认值」，可它既不改配置也不提问，纯误导（mtp status 恰好把 stderr 吞了才没露出来）
if [ ! -t 0 ]; then
  if [ "$YES" != "yes" ] && [ "$ACTION" != "show-info" ]; then
    warn "标准输入不是终端，改用默认值（要自定义请用命令行参数或 --yes）"
  fi
  YES=yes
fi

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
    # 先把 NEEDED 行收进变量再判，不写 `readelf -d | grep -q NEEDED`：grep -q 一命中就关管道，
    # readelf 还在往下写就吃 SIGPIPE 退 141，而本脚本开着 pipefail —— 整条流水线被判成失败，
    # 于是「明明有动态依赖」却报「静态性 OK」，一个跑不起来的产物会被放行装上服务。
    local needed
    needed=$(readelf -d "$BIN_SRC" 2>/dev/null | grep NEEDED || true)
    if [ -n "$needed" ]; then
      die "这个产物有动态依赖，不是静态单文件，换掉它：$(head -3 <<<"$needed" | tr '\n' ' ')"
    fi
    echo "静态性 OK：readelf -d 里没有 NEEDED"
  else
    echo "提示：本机没有 readelf，静态性只能靠 $BIN_SRC 的来源保证"
  fi
}

# ------------------------------------------------- 读现有配置的现值（动作共用）--
# 改端口/改 secret/看接入信息都以"配置文件里现在写的值"为准，绝不拿脚本默认值去猜：
# 限速、配额、模式这些是当初独立调过的，用默认值重新生成会把它们悄悄抹平。
conf_get() {  # conf_get <文件> <表名> <键> → 值（去掉引号）；找不到时退出码非 0
  awk -v want="$2" -v key="$3" '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*\[/ { t = $0; gsub(/[[:space:]\[\]]/, "", t); in_t = (t == want); next }
    in_t && $0 ~ ("^[[:space:]]*" key "[[:space:]]*=") {
      v = $0
      sub(/^[^=]*=[[:space:]]*/, "", v)
      sub(/[[:space:]]*(#.*)?$/, "", v)
      gsub(/^"|"$/, "", v)
      print v; found = 1; exit
    }
    END { exit !found }
  ' "$1" 2>/dev/null
}

# ---- 读 [access.users]：输出「名字<TAB>secret」（统一转小写）----------------------------
# 为什么这里不写 "[0-9a-f]{32}"：awk 的区间表达式各家支持不齐 —— Debian 12 (bookworm) 自带的
# mawk 1.3.4-20200120 不认 {n}，那一行永远匹配不上，于是那台机器上「读不出 secret」成了常态。
# 更糟的是下面「重配置沿用旧 secret」也走这条读取：读不出来就静默生成一把新的，已接入的客户端
# 同时失效还不提示。改成先宽松匹配十六进制、再用 length() 判 32 位，
# POSIX awk / gawk / 各版本 mawk / busybox awk 表现一致（回归里拿真·老 mawk 验）。
AK_USERS='
  /^[[:space:]]*\[/ { in_u = ($0 ~ /^[[:space:]]*\[access\.users\][[:space:]]*$/); next }
  !in_u { next }
  {
    line = $0
    sub(/[[:space:]]*(#.*)?$/, "", line)
    if (line !~ /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*"[0-9a-fA-F]*"[[:space:]]*$/) next
    val = line; sub(/^[^=]*=[[:space:]]*"/, "", val); sub(/"$/, "", val)
    if (length(val) != 32) next
    key = line; sub(/[[:space:]]*=.*$/, "", key); gsub(/[[:space:]]/, "", key)
    print key "\t" tolower(val)
  }'

conf_first_user() {  # 打印 [access.users] 里第一条：名字<TAB>secret
  awk "$AK_USERS" "$1" 2>/dev/null | head -1
}

conf_user_count() {  # [access.users] 里有几条
  awk "$AK_USERS" "$1" 2>/dev/null | wc -l | tr -d ' \n'
}

mask_hex_line() {  # 打码：引号里的十六进制只留首 4 位尾 2 位，别把密钥打进终端和日志
  sed -E 's/"([0-9a-fA-F]{4})[0-9a-fA-F]*([0-9a-fA-F]{2})"/"\1……\2"/g'
}

conf_read_reason() {  # conf_read_reason <文件> <期望的表名>：读不出东西时的真实原因
  local f=$1 want=$2 raw rc first
  if [ ! -e "$f" ]; then printf '%s 不存在' "$f"; return; fi
  if [ ! -r "$f" ]; then
    printf '%s 读不了（权限 %s，当前用户 %s；里面可能有密钥，故意只给 root 和服务账号读）' \
      "$f" "$(stat -c '%a %U:%G' "$f" 2>/dev/null)" "$(id -un)"
    return
  fi
  if ! command -v awk >/dev/null 2>&1; then
    printf '系统里没有 awk。装一个再试：apt-get install -y mawk（或 gawk）'; return
  fi
  if ! awk 'BEGIN { exit 0 }' </dev/null >/dev/null 2>&1; then
    printf 'awk 跑不起来：%s' "$(awk 'BEGIN { exit 0 }' </dev/null 2>&1 | head -1)"; return
  fi
  # 表名用字符串比较，不用正则：省得各家 awk 再在方括号转义上出花样
  raw=$(awk -v sec="$want" '
    { l = $0; sub(/^[[:space:]]+/, "", l) }
    l == "[" sec "]" { u = 1; seen = 1; next }
    substr(l, 1, 1) == "[" { u = 0; next }
    u && substr(l, 1, 1) != "#" && l != "" && first == "" { first = l }
    END { if (!seen) exit 2; if (first == "") exit 3; print first }' "$f" 2>/dev/null)
  rc=$?
  if [ "$rc" = 2 ]; then printf '%s 里没有 [%s] 表' "$f" "$want"; return; fi
  if [ "$rc" = 3 ]; then printf '[%s] 表里一行内容都没有（全被注释或空行）' "$want"; return; fi
  first=$(printf '%s' "$raw" | mask_hex_line)
  printf '[%s] 的第一行是：%s —— 这形状读不出「名字 = "<32 位十六进制>"」；awk 是 %s（%s）' \
    "$want" "${first:-（空）}" "$(command -v awk)" \
    "$({ awk -W version 2>&1 || awk --version 2>&1; } | head -1 | cut -c1-32)"
}

mode_from_conf() {  # 把 modes 表折回模式名，用来决定链接里的 dd 前缀
  local c s
  c=$(conf_get "$1" general.modes classic || true)
  s=$(conf_get "$1" general.modes secure || true)
  case "$c/$s" in
    false/true) echo secure ;;
    true/true)  echo 'secure+classic' ;;
    true/false) echo classic ;;
    *)          echo 自定义 ;;
  esac
}

unit_run_user() { [ -f "$UNIT" ] && sed -n 's/^User=//p' "$UNIT" | head -1; }

restore_bak() {  # 把配置还原成备份的内容，并用它重启一次（动作失败时兜底）
  local bak=$1
  if [ -z "$bak" ] || [ ! -f "$bak" ]; then echo "没有备份可还原（原配置未被覆盖）"; return 0; fi
  cp -a "$bak" "$CONF" || die "还原 $bak 失败，手工检查 $CONF"
  # cp -a 会把备份自己的 0600 root:root 一并带过来，那样服务用户读不到配置：
  # "回滚成功"就变成"服务永久起不来"。权限必须按安装时的约定重建。
  chown "root:$RUN_USER" "$CONF" 2>/dev/null || true
  chmod 0640 "$CONF" 2>/dev/null || true
  echo "  配置权限已按约定重建：$(stat -c'%a %U:%G' "$CONF" 2>/dev/null)"
  systemctl restart "$SERVICE" >/dev/null 2>&1 || true
  echo "已还原成改动前的配置并重启"
}

cmd_have() { command -v "$1" >/dev/null 2>&1; }

port_listening() {  # port_listening <端口> [探测地址]
  #   0 = 在听   1 = 确定没在听   3 = 说不准（没有 ss/netstat，TCP 也没连上）
  # 为什么要分 1 和 3：Alpine 之类的精简系统默认不带 iproute2，而 telemt 启动时会先自行
  # 探测各 DC 的连通性，过一会儿才 bind 端口是可能的。要是把「查不到」当成「没在听」，
  # 一次正常安装就会被误判成启动超时并回滚。说不准时调用方要么继续等，要么改看服务状态。
  local p=$1 addr=${2:-127.0.0.1} out
  # 每一档都先把命令输出收进变量再匹配，绝不写 `ss … | grep -q …`：grep -q 命中就关管道，
  # 生产端还在写就吃 SIGPIPE 退 141，本脚本又开着 pipefail —— 结果是「明明匹配上了，
  # 整条流水线却被判失败」。netstat -tln 会把整机监听列一遍（几十行很常见），命中行排在
  # 前面时最容易踩到：在听被说成「确定没在听」，一次正常安装就会被误判成启动超时并回滚。
  # 实测（把 netstat 换成先吐命中行、停一下再吐 300 行的假货）：管道写法三次全错。
  if cmd_have ss; then
    out=$(ss -Htln "( sport = :$p )" 2>/dev/null || true)
    case $out in *":$p "*) return 0 ;; esac
    return 1
  fi
  if cmd_have netstat; then
    out=$(netstat -tln 2>/dev/null || true)
    # netstat 一句都没吐：不能算「查过、确实没在听」，按说不准处理
    [ -n "$out" ] || return 3
    grep -qE "[:.]$p[[:space:]]" <<<"$out" && return 0
    return 1
  fi
  # 只剩「真连一次」这一招：连上一定是在听；连不上却什么都说明不了 ——
  # 可能真没监听，也可能它只 bind 了指定网卡地址，127.0.0.1 连不着
  if timeout 3 bash -c "exec 3<>/dev/tcp/$addr/$p" 2>/dev/null; then return 0; fi
  return 3
}

port_owner_is_self() {  # 这个端口是不是本次这个实例自己在听（重新配置时要放行）
  local p=$1 pid out
  pid=$(systemctl show "$SERVICE" -p MainPID --value 2>/dev/null)
  [ -n "$pid" ] && [ "$pid" != "0" ] || return 1
  if cmd_have ss; then
    # 同 port_listening：先收进变量再匹配，避开 `… | grep -q` 在 pipefail 下的 SIGPIPE 误判
    out=$(ss -Htlnp "( sport = :$p )" 2>/dev/null || true)
    case $out in *"pid=$pid,"*) return 0 ;; esac
    return 1
  fi
  # 没有 ss 就认不出属主。但这个端口是本实例配置里的端口，而本实例正好 active，
  # 当作自己人放行的后果只是「先 stop 再 start」，比误拒整个安装划算
  systemctl is-active --quiet "$SERVICE" && return 0
  return 1
}

up_evidence() {  # 端口测不出来时的兜底依据：服务（或进程）到底在不在
  if [ "$USE_SYSTEMD" = "yes" ]; then
    systemctl is-active --quiet "$SERVICE" && echo yes || echo no
  else
    pgrep -f "$BIN run $CONF" >/dev/null 2>&1 && echo yes || echo no
  fi
}

restart_verified() {  # restart_verified <要监听端口> <备份路径> —— 起不来就还原并退出
  local want=$1 bak=$2 i nr up=no blind=no st=1
  systemctl stop "$SERVICE" 2>/dev/null || true
  sleep 1
  systemctl restart "$SERVICE" || { restore_bak "$bak"; die "systemctl restart $SERVICE 失败"; }
  for i in $(seq 1 90); do
    st=0; port_listening "$want"; st=$?
    [ "$st" = 0 ] && { up=yes; break; }
    sleep 1
  done
  if [ "$up" != yes ]; then
    # 「说不准」且服务确实是活的 → 不能判死；确定没在听、或服务也没起来 → 照旧回滚
    if [ "$st" = 3 ] && [ "$(up_evidence)" = yes ]; then
      blind=yes
    else
      journalctl --no-pager -u "$SERVICE" --lines=25 >&2 || true
      restore_bak "$bak"
      die "$want 端口 90 秒内没起来：改动已撤销，服务回到改动前的状态"
    fi
  fi
  sleep 2
  nr=$(systemctl show "$SERVICE" -p NRestarts --value)
  [ "$nr" = 0 ] || warn "NRestarts=$nr：服务在反复重启，看一眼 journalctl -u $SERVICE"
  if [ "$blind" = yes ]; then
    warn "本机没有 ss/netstat，端口监听无法确认；服务状态是 active，若其实没起来用 journalctl -u $SERVICE 查"
  else
    echo "监听正常（端口 $want）"
  fi
}

backup_conf() {  # 打印备份路径
  local b="$CONF.bak.$(date +%s)"
  [ -f "$CONF" ] || return 0
  cp -a "$CONF" "$b" || die "备份 $CONF 失败"
  chmod 0600 "$b"
  printf '%s' "$b"
}

require_installed() {
  [ -f "$CONF" ] || die "找不到 $CONF：这个实例还没装。要新装就用菜单 1（或去掉动作参数）"
  if [ "$RUN_USER_GIVEN" != yes ]; then
    # 单元里写的是谁就以谁为准：--run-user 当初可能给过别的名字
    local u
    u=$(unit_run_user || true)
    [ -n "$u" ] && RUN_USER=$u
  fi
}

harden_conf() {  # 原地改完配置后重建归属与权限，并真让服务用户试读一次
  chown "root:$RUN_USER" "$CONF" || die "chown root:$RUN_USER $CONF 失败（组存在吗？）"
  chmod 0640 "$CONF" || die "chmod 0640 $CONF 失败"
  local own mode
  own=$(stat -Lc '%U:%G' "$CONF"); mode=$(stat -Lc '%a' "$CONF")
  [ "$own" = "root:$RUN_USER" ] && [ "$mode" = "640" ] \
    || die "配置权限是 $mode $own，期望 640 root:$RUN_USER"
  if command -v runuser >/dev/null 2>&1; then
    runuser -u "$RUN_USER" -- test -r "$CONF" 2>/dev/null \
      || die "服务用户 $RUN_USER 实际读不到 $CONF，别继续"
  fi
}

show_info() {  # 四行接入信息：链接地址 / 服务器 / 端口 / secret
  local host port kv user secret mode link_secret
  host=$(conf_get "$CONF" general.links public_host || true)
  port=$(conf_get "$CONF" server port || true)
  kv=$(conf_first_user "$CONF")
  user=$(printf '%s' "$kv" | cut -f1); secret=$(printf '%s' "$kv" | cut -f2)
  [ -n "$secret" ] || die "读不出 $CONF 里的 secret：$(conf_read_reason "$CONF" access.users)"
  [ -n "$host" ] || host=$(hostname -I 2>/dev/null | awk '{print $1}')
  mode=$(mode_from_conf "$CONF")
  link_secret=$secret
  case "$mode" in secure|secure+classic) link_secret="dd$secret" ;; esac
  printf '  链接地址  tg://proxy?server=%s&port=%s&secret=%s\n' "$host" "$port" "$link_secret"
  # 服务器/端口/secret 单独成行：手填客户端（不少客户端不认 tg:// 链接，只给三个输入框）
  printf '  服务器    %s\n' "$host"
  printf '  端口      %s\n' "$port"
  printf '  secret    %s\n' "$link_secret"
  case "$mode" in
    secure+classic) printf '            （classic 客户端也可以用裸 %s）\n' "$secret" ;;
    classic)        printf '            （classic 模式：secret 就是裸值，不加 dd 前缀）\n' ;;
    自定义)         printf '            （modes 表被手工改过，链接前缀按 telemt 实际规则为准）\n' ;;
  esac
  INFO_HOST=$host; INFO_PORT=$port; INFO_SECRET=$link_secret; INFO_MODE=$mode
}

do_change_port() {
  require_installed
  local cur api_listen api_port bak st
  cur=$(conf_get "$CONF" server port || true)
  [ -n "$cur" ] || die "读不出 $CONF 里的端口：$(conf_read_reason "$CONF" server)"
  [ -n "$NEW_PORT" ] || ask NEW_PORT '新端口' "$cur" '^[0-9]{2,5}$'
  printf '%s' "$NEW_PORT" | grep -Eq '^[0-9]{1,5}$' || die "端口要是数字: $NEW_PORT"
  [ "$NEW_PORT" -ge 1 ] && [ "$NEW_PORT" -le 65534 ] || die '端口范围 1-65534'
  if [ "$NEW_PORT" = "$cur" ]; then
    echo "端口本来就是 $NEW_PORT，什么都没改"
    show_info; exit 0
  fi
  api_listen=$(conf_get "$CONF" server.api listen || true)
  api_port=${api_listen##*:}
  [ "$api_port" = "$NEW_PORT" ] && die "新端口 $NEW_PORT 与控制 API 撞了（API 在 $api_listen），换一个端口或先挪开 API"
  st=0; port_listening "$NEW_PORT"; st=$?
  if [ "$st" = 0 ]; then
    if cmd_have ss; then ss -Htlnp "( sport = :$NEW_PORT )" 2>/dev/null | head -2 >&2; fi
    die "端口 $NEW_PORT 已被别的进程占用：换一个，别抢"
  elif [ "$st" = 3 ]; then
    warn "本机没有 ss/netstat，改端口前没法预检占用；真被占用的话起不来会自动回滚"
  fi
  log "改端口 $cur -> $NEW_PORT（只动 [server] 里那一行，secret 与限速/配额原样保留）"
  bak=$(backup_conf)
  # 低位端口要 CAP_NET_BIND_SERVICE，挪到高位就该收回。这两行是本脚本生成的，改它安全
  if [ -f "$UNIT" ] && grep -q '^CapabilityBoundingSet=' "$UNIT"; then
    if [ "$NEW_PORT" -lt 1024 ]; then
      sed -i -E 's|^CapabilityBoundingSet=.*|CapabilityBoundingSet=CAP_NET_BIND_SERVICE|; s|^AmbientCapabilities=.*|AmbientCapabilities=CAP_NET_BIND_SERVICE|' "$UNIT"
      echo "  端口 $NEW_PORT 是低位端口，已给服务加 CAP_NET_BIND_SERVICE"
    else
      sed -i -E 's|^CapabilityBoundingSet=.*|CapabilityBoundingSet=|; s|^AmbientCapabilities=.*|AmbientCapabilities=|' "$UNIT"
      echo "  端口 $NEW_PORT 是高位端口，已收回 CAP_NET_BIND_SERVICE"
    fi
    systemctl daemon-reload
  fi
  awk -v want="$NEW_PORT" '
    /^[[:space:]]*#/ { print; next }
    /^[[:space:]]*\[/ { t = $0; gsub(/[[:space:]\[\]]/, "", t); in_t = (t == "server"); print; next }
    in_t && /^[[:space:]]*port[[:space:]]*=/ { print "port = " want; changed = 1; next }
    { print }
    END { exit !changed }
  ' "$CONF" > "$CONF.tmp" || { rm -f "$CONF.tmp"; restore_bak "$bak"; die '改写端口失败（没找到 [server] 里的 port）'; }
  mv -f "$CONF.tmp" "$CONF" || { restore_bak "$bak"; die '写回配置失败'; }
  harden_conf
  restart_verified "$NEW_PORT" "$bak"
  log '接入信息（客户端要更新的就是这一份）'
  show_info
  echo
  echo "  云主机记得在安全组放行 $NEW_PORT/tcp，并关掉旧端口 $cur 的放行"
  echo "  回滚：mtp port $cur"
}

do_rotate_secret() {
  require_installed
  local n new bak cur
  n=$(conf_user_count "$CONF")
  [ "$n" = 1 ] || die "配置里有 $n 条用户，不敢自动换：请手工编辑 $CONF 的 [access.users]"
  cur=$(conf_get "$CONF" server port || true)
  if [ "$YES" != yes ]; then
    yn GO '换 secret 会让已接入的客户端全部失效（必须重新导入链接），继续？' no
    [ "${GO:-no}" = yes ] || { echo '已取消，未改动任何东西'; exit 0; }
  fi
  new=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
  [ "${#new}" = 32 ] || die "随机 secret 长度异常（${#new}）"
  log '换 secret（端口与限速/配额原样保留）'
  bak=$(backup_conf)
  awk -v np="$new" '
    /^[[:space:]]*\[/ { in_u = ($0 ~ /^[[:space:]]*\[access\.users\][[:space:]]*$/); print; next }
    in_u && !done {
      line = $0
      sub(/[[:space:]]*(#.*)?$/, "", line)
      if (line ~ /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*"[0-9a-fA-F]*"[[:space:]]*$/) {
        v = line; sub(/^[^=]*=[[:space:]]*"/, "", v); sub(/"$/, "", v)
        if (length(v) == 32) {
          u = line; sub(/[[:space:]]*=.*$/, "", u); gsub(/[[:space:]]/, "", u)
          printf "%s = \"%s\"\n", u, np; done = 1; changed = 1; next
        }
      }
    }
    { print }
    END { exit !changed }
  ' "$CONF" > "$CONF.tmp" || { rm -f "$CONF.tmp"; restore_bak "$bak"; die '改写 secret 失败'; }
  mv -f "$CONF.tmp" "$CONF" || { restore_bak "$bak"; die '写回配置失败'; }
  harden_conf
  restart_verified "${cur:-$PORT}" "$bak"
  warn '旧链接已作废，客户端要重新导入下面这条'
  log '接入信息'
  show_info
}

prune_empty_of() {  # 卸完把只剩空壳的目录收掉：只在前缀范围内往上走，非空即停
  # 为什么要有这一步：--prefix /opt/x 装完再卸，会留下 /opt/x/etc/x、/opt/x/var/lib/x 这些
  # 空目录，看着就像"没卸干净"。只在非 / 前缀下调用 —— 系统前缀里的 /etc、/usr/local/bin
  # 不是我们该删的东西，就算空了也不该碰。
  local prefix=$1; shift
  local d
  for d in "$@"; do
    d=$(dirname "$d")
    case "$d" in "$prefix"|"$prefix"/*) : ;; *) continue ;; esac
    while [ -d "$d" ]; do
      rmdir "$d" 2>/dev/null || break
      d=$(dirname "$d")
      case "$d" in "$prefix"|"$prefix"/*) : ;; *) break ;; esac
    done
  done
}

do_uninstall() {
  local u other keep_helper=no
  if [ ! -f "$CONF" ] && [ ! -f "$UNIT" ]; then
    echo "没找到 $CONF 也没找到 $UNIT：这个实例大概已经卸载过了"
    exit 0
  fi
  u=$(unit_run_user || true); [ -n "$u" ] || u=$RUN_USER
  log '将删除的东西'
  echo "  服务         $SERVICE（会先 stop + disable）"
  echo "  单元         $UNIT"
  if [ "$KEEP_DATA" = yes ]; then
    echo "  保留         $BIN"
    echo "  保留         $CONF_DIR（含 secret）与 $DATA_DIR"
    echo "  保留         服务账号 $u"
  else
    echo "  二进制       $BIN"
    echo "  配置         $CONF_DIR（含 secret 与所有 .bak 备份，删了就找不回来）"
    echo "  数据         $DATA_DIR（配额/统计快照）"
    echo "  服务账号     $u（别的服务在用它则保留）"
  fi
  echo "  快捷命令     $HELPER 与 $SHARE_DIR（没有其它实例时才删）"
  if [ "$YES" != yes ]; then
    yn GO '确认卸载？' no
    [ "${GO:-no}" = yes ] || { echo '已取消，未改动任何东西'; exit 0; }
  elif [ "$PURGE" != yes ] && [ "$KEEP_DATA" != yes ]; then
    die '非交互卸载必须再带一个确认参数：--purge 连配置和数据一起删，--keep-data 只拆服务保留它们'
  fi

  log '卸载'
  systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
  systemctl stop "$SERVICE" 2>/dev/null || true
  pkill -f "$BIN run $CONF" 2>/dev/null || true    # --no-systemd 装的进程没有单元，只能按命令行找
  rm -f "$UNIT"
  systemctl daemon-reload 2>/dev/null || true
  echo "  已停用并删除单元"

  if [ -f "$REGISTRY" ]; then
    grep -vx "$SERVICE" "$REGISTRY" > "$REGISTRY.tmp" 2>/dev/null || true
    if [ -s "$REGISTRY.tmp" ]; then
      mv -f "$REGISTRY.tmp" "$REGISTRY"; keep_helper=yes
      echo "  还有别的实例注册着，保留 mtp 命令"
    else
      rm -f "$REGISTRY" "$REGISTRY.tmp"
    fi
  fi
  if [ "$keep_helper" != yes ]; then
    if [ -f "$HELPER" ] && grep -qF "$HELPER_MARK" "$HELPER" 2>/dev/null; then
      rm -f "$HELPER"; echo "  已删除 $HELPER"
    fi
    rm -rf "$SHARE_DIR"
  fi

  if [ "$KEEP_DATA" != yes ]; then
    rm -rf "$CONF_DIR" "$DATA_DIR"
    rm -f "$BIN" "/var/log/$SERVICE.out"
    echo "  已删除配置、数据目录与二进制"
    if [ -n "$u" ] && [ "$u" != root ] && id "$u" >/dev/null 2>&1; then
      other=$(grep -rl "^User=$u$" /etc/systemd/system/*.service 2>/dev/null | grep -v "^$UNIT\$" | head -1 || true)
      if [ -n "$other" ]; then
        echo "  账号 $u 仍被 $(basename "$other") 使用，保留"
      else
        userdel "$u" 2>/dev/null && echo "  已删除服务账号 $u" \
          || echo "  账号 $u 删除失败（可能属主进程还在），手工清：userdel $u"
      fi
    fi
  else
    echo "  按 --keep-data 保留了配置与数据：$CONF_DIR、$DATA_DIR"
  fi

  # 空壳目录收尾（只在隔离前缀下做，见函数注释）
  if [ "$KEEP_DATA" != yes ] && [ "$PREFIX" != / ]; then
    prune_empty_of "$PREFIX" "$CONF_DIR" "$DATA_DIR" "$BIN" "$BIN_DIR" "$SHARE_DIR"
  fi

  log '卸载完成'
  if [ "$keep_helper" = yes ]; then
    echo "  mtp 命令还在（其它实例仍在用），本实例已从实例清单里摘掉"
  else
    echo "  mtp 命令已一并删除"
  fi
  echo "  还没删的：$(ls -d "$CONF_DIR" "$DATA_DIR" 2>/dev/null | tr '\n' ' ')"
}

install_helper() {  # 生成 mtp 快捷命令 + 留一份安装器正文供它调用
  if [ "$MAKE_HELPER" != yes ]; then echo '  按 --no-helper 跳过快捷命令'; return 0; fi
  mkdir -p "$SHARE_DIR" || { warn "创建 $SHARE_DIR 失败，跳过快捷命令"; return 0; }
  # 留底只存正文：读到打包时插的「正文结束」标记就停，机器上这份于是与仓库里那份逐字节相同
  # （哈希能直接对上，审计时不必解释「为什么差几百字节」）。老打包产物没有这个标记，
  # 退回去按负载标记停，那种情况下尾部会多一个 `exit 0` 收尾块 —— 行为一样，只是哈希不同
  if awk '/^# __TELEMT_(BODY_END|PAYLOAD_BEGIN)__$/{ exit } { print }' "$0" > "$STORED.tmp"; then
    if grep -qE '^# __TELEMT_(BODY_END|PAYLOAD_BEGIN|PAYLOAD_END)__$' "$STORED.tmp"; then
      warn '留底正文里混进了打包标记，说明切割点不对（mtp 仍可用，但请反馈这份安装器）'
    fi
    chmod 0750 "$STORED.tmp"; mv -f "$STORED.tmp" "$STORED"
    echo "  留底安装器正文 $STORED"
  else
    rm -f "$STORED.tmp"; warn '留底安装器正文失败，跳过快捷命令'; return 0
  fi
  touch "$REGISTRY" && grep -qxF "$SERVICE" "$REGISTRY" || echo "$SERVICE" >> "$REGISTRY"
  chmod 0644 "$REGISTRY"
  if [ -f "$HELPER" ] && ! grep -qF "$HELPER_MARK" "$HELPER"; then
    cp -a "$HELPER" "$HELPER.bak.$(date +%s)"
    warn "$HELPER 原本是个别的程序，已备份成 $HELPER.bak.*（确认不需要就删掉它）"
  fi
  cat > "$HELPER.tmp" <<'HELP'
#!/usr/bin/env bash
# mtp-proxy 快捷命令（由 install-telemt.sh 生成，别手改）
# 自己不重复实现任何逻辑：改配置的事全部转给留底的那份安装器，它才是唯一知道配置格式的代码。
# 唯一的例外是下面 status 里读 [server.api] 那三行 awk —— 只为顺手给个健康检查，
# 读不出来也不影响 status 的其余部分。
set -uo pipefail
STORED='@@STORED@@'
REGISTRY='@@REGISTRY@@'
PREFIX='@@PREFIX@@'

usage() {
  cat <<'U'
用法: mtp [-s 服务名] <命令> [参数]

  status              运行状态：active/自启/重启次数/端口/健康检查 + 接入信息
  link                接入信息四行（链接地址 / 服务器 / 端口 / secret）
  port <新端口>       改监听端口（secret 与其它设置不动）
  secret              换新 secret（旧链接作废，会先问你一句）
  start | stop | restart
  logs                跟随日志（journalctl -u <服务> -n 50 -f）
  uninstall [--purge] 卸载；--purge 连配置与数据一起删，--keep-data 只拆服务

多个实例时用 -s 指定，例：mtp status -s telemt2（或 export MTP_SERVICE=telemt2）
装/重装不在这个命令里：请用 README 里的一行安装命令（本机留底的安装器不含二进制）。
U
}

[ "$(id -u)" = 0 ] || { echo '需要 root：sudo mtp ...' >&2; exit 1; }
[ -f "$STORED" ] || { echo "找不到留底的安装器 $STORED。装/重装请用 README 里的一行命令" >&2; exit 1; }

svc=''
case "${1:-}" in
  -s|--service) svc=${2:-}; [ -n "$svc" ] || { echo '-s 后面要跟服务名' >&2; exit 1; }; shift 2 ;;
esac
svc=${MTP_SERVICE:-$svc}
cmd=${1:-help}
[ $# -gt 0 ] && shift

if [ -z "$svc" ]; then
  list=$( [ -f "$REGISTRY" ] && grep . "$REGISTRY" || true )
  n=$(printf '%s\n' "$list" | grep -c . || true)
  if [ "$n" = 1 ]; then svc=$list
  elif [ "$n" = 0 ]; then echo "没有已注册的实例（$REGISTRY 是空的）" >&2; exit 1
  else
    echo "本机有 $n 个实例：$(printf '%s ' $list)" >&2
    echo "用 -s 指定，例如：mtp $cmd -s $(printf '%s' "$list" | head -1)" >&2
    exit 1
  fi
fi

run() { bash "$STORED" --prefix "$PREFIX" --service "$svc" "$@"; }

case "$cmd" in
  status)
    api=$(sed -n 's|^ExecStart=.*run \([^ ]*\.toml\).*|\1|p' "/etc/systemd/system/$svc.service" 2>/dev/null | head -1)
    printf '  服务       %s\n' "$svc"
    if [ ! -f "/etc/systemd/system/$svc.service" ]; then
      printf '  状态       没有 systemd 单元（这个实例可能是用 --no-systemd 装的）\n'
    else
      printf '  状态       %s\n' "$(systemctl is-active "$svc" 2>/dev/null || true)"
      printf '  开机自启   %s\n' "$(systemctl is-enabled "$svc" 2>/dev/null || true)"
      printf '  重启次数   %s（大于 0 就是在崩溃循环）\n' "$(systemctl show "$svc" -p NRestarts --value 2>/dev/null || true)"
      printf '  启动于     %s\n' "$(systemctl show "$svc" -p ActiveEnterTimestamp --value 2>/dev/null || true)"
    fi
    if ! info=$(run --show-info 2>/dev/null) || [ -z "$info" ]; then
      echo '  接入信息读不出来，原因：' >&2
      run --show-info >&2 || true
      exit 1
    fi
    port=$(printf '%s\n' "$info" | sed -n 's/^  端口[[:space:]]*//p' | head -1 | tr -d ' ')
    if [ -n "$port" ]; then
      # 与安装器同款三档探测：ss → netstat → 真连一次 TCP。Alpine 等精简系统默认没有
      # iproute2，这时要说「未知」，不能把检测不了显示成「没在听」
      # 与安装器同款三档探测：ss → netstat → 真连一次 TCP。Alpine 等精简系统默认没有
      # iproute2，这时要说「未知」，不能把检测不了显示成「没在听」
      # 匹配一律先收进变量再做：`ss … | grep -q` 里 grep 命中就关管道，生产端吃 SIGPIPE 退 141，
      # 本命令开头开了 pipefail，会把「匹配成功」判成失败 —— 在听被显示成「监听: 否」
      # （这里在 case 分支里，不在函数里，所以不能用 local）
      out=''
      if command -v ss >/dev/null 2>&1; then
        out=$(ss -Htln "( sport = :$port )" 2>/dev/null || true)
        case $out in *":$port "*) lst=是 ;; *) lst=否 ;; esac
      elif command -v netstat >/dev/null 2>&1; then
        out=$(netstat -tln 2>/dev/null || true)
        if [ -z "$out" ]; then
          lst='未知（netstat 没有吐出任何内容）'
        elif grep -qE "[:.]$port[[:space:]]" <<<"$out"; then
          lst=是
        else
          lst=否
        fi
      elif timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
        lst=是
      else
        lst='未知（本机没有 ss/netstat）'
      fi
      printf '  端口       %s  监听: %s\n' "$port" "$lst"
    fi
    if [ -n "${api:-}" ] && [ -f "$api" ]; then
      a=$(awk '/^[[:space:]]*\[server\.api\]/{f=1;next} /^[[:space:]]*\[/{f=0} f && /^[[:space:]]*listen/{print}' "$api" \
           | tr -d ' "' | sed 's/^listen=//' | cut -d: -f2)
      [ -n "$a" ] && printf '  健康检查   %s\n' "$(curl -s --max-time 5 "http://127.0.0.1:$a/v1/health" || echo '取不到（没有 curl，或 API 没开）')"
    fi
    printf '\n'
    printf '%s\n' "$info"
    ;;
  link)
    run --show-info
    ;;
  port)
    [ $# -ge 1 ] || { echo 'mtp port 需要端口号，例：mtp port 9443' >&2; exit 1; }
    run --change-port "$1"
    ;;
  secret)
    run --rotate-secret
    ;;
  start|stop|restart|enable|disable)
    systemctl "$cmd" "$svc"
    ;;
  logs)
    journalctl -u "$svc" -n 50 -f
    ;;
  uninstall)
    run --uninstall "$@"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    echo "不认识命令: $cmd" >&2
    usage
    exit 1
    ;;
esac
HELP
  # PREFIX 也要烘进命令里：留底安装器默认按 PREFIX=/ 找配置，隔离安装（--prefix /opt/x）的
  # 实例不带上当初的 prefix 就会被当成"没装过"。留底本身就在该 prefix 下面，所以这里取
  # 的是当初那次安装的 --prefix 值，天然对得上。
  sed -e "s|@@STORED@@|$STORED|" -e "s|@@REGISTRY@@|$REGISTRY|" -e "s|@@PREFIX@@|$PREFIX|" "$HELPER.tmp" > "$HELPER.tmp2" \
    || { rm -f "$HELPER.tmp"; warn '生成快捷命令失败'; return 0; }
  chmod 0755 "$HELPER.tmp2"
  mv -f "$HELPER.tmp2" "$HELPER" || { rm -f "$HELPER.tmp" "$HELPER.tmp2"; warn '写入 $HELPER 失败'; return 0; }
  rm -f "$HELPER.tmp"
  bash -n "$HELPER" 2>/dev/null || warn "$HELPER 语法检查没通过（bash -n），先别用它"
  # 这一层是给自己看的：安装脚本没开 set -e，快捷命令这一段出问题不会中断安装，
  # 所以最后必须显式确认东西真的在，别让用户以为有 mtp 命令。
  [ -x "$HELPER" ] && [ -f "$STORED" ] \
    || { warn '快捷命令没能生成（安装本身已完成，但 mtp 命令不可用，原因见上）'; return 0; }
  echo "  快捷命令 $HELPER（mtp status / mtp link / mtp port <端口> / mtp secret）"
}

# -------------------------------------------------------------------- 动作 --
[ "$(id -u)" = "0" ] || die "需要 root（sudo bash $0）"

menu_pick_action() {
  local in installed='未安装'
  [ -f "$CONF" ] && installed='已安装'
  cat <<EOF

  mtp-proxy 管理菜单        实例: $SERVICE（$installed）
  配置: $CONF
  ----------------------------------------
    1) 安装 / 重新配置
    2) 卸载
    3) 修改端口            （secret 与其它设置不动）
    4) 修改 secret         （端口与其它设置不动）
    5) 看接入信息          （链接地址 / 服务器 / 端口 / secret）
    0) 退出，不做任何改动
  ----------------------------------------
  运行状态之类的快捷命令：mtp status、mtp link、mtp logs
EOF
  while :; do
    printf '选择 [%s]: ' "$( [ "$installed" = 未安装 ] && echo 1 || echo 5 )"
    in=''; IFS= read -r in || { echo; ACTION=install; return 0; }   # EOF → 取默认，绝不卡死
    case "${in:-}" in
      ''|1) ACTION=install; return ;;
      2)    ACTION=uninstall; return ;;
      3)    ACTION=change-port; return ;;
      4)    ACTION=rotate-secret; return ;;
      5)    ACTION=show-info; return ;;
      0|q|Q|quit|exit) echo '未做任何改动'; exit 0 ;;
      *) warn '请输入 1-5 或 0'; continue ;;
    esac
  done
}

resolve_action() {
  if [ -n "$ACTION" ]; then return 0; fi          # 命令行显式给了动作，不弹菜单
  if [ "$YES" = yes ]; then ACTION=install; return 0; fi   # --yes 或非终端：按老行为直接安装
  menu_pick_action
}

resolve_action
case "$ACTION" in
  install)        : ;;
  uninstall)      do_uninstall; exit 0 ;;
  change-port)    do_change_port; exit 0 ;;
  rotate-secret)  do_rotate_secret; exit 0 ;;
  show-info)      require_installed; show_info; exit 0 ;;
  *)              die "内部错误：动作名不认识: $ACTION" ;;
esac

# -------------------------------------------------------- 预检查（仅安装） --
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
  OLD_SECRET=$(conf_first_user "$CONF" | cut -f2)
  # 已有配置却读不出 secret 时，绝不能"顺手生成一把新的"：那等于把所有已接入客户端静默踢下线。
  # v1.0.7 及更早正是这么在 Debian 12 上踩坑的：老 mawk 不认区间表达式 → 读成空 → 直接生成新密钥，
  # 而且连「已沿用旧 secret」那句提示都不会打印，用户根本不知道链接为什么突然全废。
  if [ -z "$OLD_SECRET" ] && [ "$NEW_SECRET" = no ] && [ "$SECRET" = auto ]; then
    die "$CONF 已存在，但读不出里面的 secret：$(conf_read_reason "$CONF" access.users)
        不敢擅自换成新 secret（那会让已接入的客户端全部失效）。确认要换新的：重跑并加 --new-secret；
        想保住原来的链接：先按上面的原因把 awk 或配置修好，再重跑（secret 会自动沿用）。"
  fi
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
PORT_ST=0; port_listening "$PORT"; PORT_ST=$?
if [ "$PORT_ST" = 0 ]; then
  OWN=no
  if [ "$USE_SYSTEMD" = "yes" ] && port_owner_is_self "$PORT"; then OWN=yes; fi
  if [ "$OWN" = "yes" ]; then
    echo "$PORT 由本服务（pid $(systemctl show "$SERVICE" -p MainPID --value 2>/dev/null)）自己在听 → 视为重新配置，稍后会先 stop 再 start"
    STOP_FIRST=yes
  else
    if cmd_have ss; then ss -Htlnp "( sport = :$PORT )" 2>/dev/null | head -2; fi
    die "端口 $PORT 已被其它进程占用，换一个（--port 9443）或先停掉占用者"
  fi
elif [ "$PORT_ST" = 3 ]; then
  warn "本机没有 ss/netstat，跳过端口占用预检；真被占用的话启动阶段会报出来"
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
ST=1
# 90 秒：telemt 启动会先自行探测各 DC 的连通性，机房出网抖动时这一段可能就要几十秒，
# 预算给小了会把正常的慢启动误判成失败并回滚
for i in $(seq 1 90); do
  ST=0; port_listening "$PORT"; ST=$?
  [ "$ST" = 0 ] && { UP=yes; break; }
  sleep 1
done
if [ "$UP" != yes ]; then
  # 「说不准」（没有 ss/netstat，TCP 也没连上）而且服务确实是起来的 → 只是没法证明，
  # 不能因此把装好的东西回滚掉；确定没在听、或服务也没起来 → 回滚
  if [ "$ST" = 3 ] && [ "$(up_evidence)" = yes ]; then
    UP=blind
  else
    if [ "$USE_SYSTEMD" = "yes" ]; then journalctl --no-pager -u "$SERVICE" --lines=30 >&2; else tail -30 /var/log/$SERVICE.out >&2; fi
    rollback
    exit 1
  fi
fi
if [ "$UP" = blind ]; then
  warn "本机没有 ss/netstat，端口监听无法确认；服务当前是起来的，怀疑没起来用 journalctl -u $SERVICE 或装上 iproute2 再看一眼"
else
  echo "监听正常（等 ${i}s）"
fi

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

install_helper

log '接入信息（直接从写好的配置里读出来的，不是脚本里的变量）'
show_info
cat <<EOF

  模式:    $MODE（tls 恒为 false：既不做真 TLS，也不做 fake TLS 外观）
  网页版:  把上面的 tg://proxy 换成 https://t.me/proxy?
  防火墙: 本机没有 ufw/firewalld/iptables 的话，去云厂商安全组放行 $PORT/tcp

  以后常用（快捷命令，装在这台机器上的）:
    mtp status            运行状态 + 接入信息
    mtp link              只看接入信息这四行
    mtp port 9443         改端口（secret 不变）
    mtp secret            换 secret（旧链接作废）
    mtp logs / mtp restart / mtp stop / mtp start
    mtp uninstall         卸载（默认全删，交互会问你一句）

  改限速/配额/模式：重跑那一行安装命令并带对应参数（secret 会自动沿用）
  手工兜底（万一 mtp 被删了）:
    日志   journalctl -u $SERVICE -f
    健康   curl -s http://127.0.0.1:$API_PORT/v1/health
    卸载   systemctl disable --now $SERVICE && rm $UNIT && systemctl daemon-reload
EOF
