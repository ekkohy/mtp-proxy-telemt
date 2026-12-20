#!/usr/bin/env bash
# ============================================================================
#  telemt 引导式安装脚本 —— 无 TLS 模式（Secure / Classic 混淆）
#
#  交互模式（直接跑，先弹菜单：安装 / 卸载 / 改端口 / 改 secret / 看接入信息 / 自检）:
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
#      mtp doctor   只读自检（地址是否内网 / API 是否外露 / 到 Telegram 的出站）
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
#            --public-host 默认 auto：向几个地址回显服务要公网地址（网卡上的内网地址不能当接入
#            地址用）；探不到会明确报错/追问，不会留下连不上的链接；纯内网自用可 --public-host none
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
# 这几个 _GIVEN 标记是给「重新配置时沿用现有配置」用的：显式给了参数就以命令行为准，
# 没给的项才从旧配置里取值当默认（见下面 INHERITED 那段）
PORT_GIVEN=no; LISTEN_IP_GIVEN=no; MODE_GIVEN=no; USERNAME_GIVEN=no
PUBLIC_HOST_GIVEN=no; API_PORT_GIVEN=no
MAX_CONNS_GIVEN=no; MAX_IPS_GIVEN=no; QUOTA_GB_GIVEN=no
QUOTA_PERIOD_GIVEN=no; UP_MBPS_GIVEN=no; DOWN_MBPS_GIVEN=no
LIMITS_FROM_CONF=no   # 重新配置时限制这一段是不是从旧配置里读来的（读来了才在没开时也问一句）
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

# 颜色只在 stdout 真接的是终端时才给。以前是无条件上色，于是
#   curl -fsSL ... | sudo bash -s -- --yes > install.log
# 这种把输出留档的用法，日志里就留下一片 ^[[1;36m 转义码，人和 grep 一起难受。
# 注意判据是 -t 1（标准输出）：管道执行时 stdout 是管道、stderr 仍是终端，
# 警告照旧上色到 stderr，正文保持纯文本，留档的那份就是干净的。
if [ -t 1 ]; then
  C_G=$'\033[1;36m'; C_R=$'\033[1;31m'; C_Y=$'\033[1;33m'; C_D=$'\033[0;90m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_G=; C_R=; C_Y=; C_D=; C_B=; C_0=
fi
# 状态符号。救援环境（LANG=C、串口控制台）下 ✓ 会显示成 âœ“ 这种乱码，所以先问当前
# locale 的字符集，不是 UTF-8 就退化成 ASCII 标记 —— 宁可朴素也别乱码。
# 注意不能写成 `LC_ALL=C locale charmap`：那样永远返回 ANSI_X3.4-1968，等于永远走 ASCII 分支
# （第一版就是这么错的，演示时才看到满屏 [ok]）。locale 命令拿不到时退回看环境变量。
CHARMAP=$(locale charmap 2>/dev/null || true)
[ -n "$CHARMAP" ] || CHARMAP=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
case ${CHARMAP^^} in
  *UTF-8*|*UTF8*) S_OK='✓ '; S_NO='✗ '; S_WARN='!'; S_DOT='·'; S_RULE='─' ;;
  *) S_OK='[ok] '; S_NO='[!!] '; S_WARN='[!]'; S_DOT='-'; S_RULE='-' ;;
esac
# 分隔线：不用 tr 把空格换成 ─（GNU tr 不认多字节字符，会吐乱码），直接串出来
RULE=''; R2=''; R3=''
_i=0; while [ "$_i" -lt 40 ]; do RULE="$RULE$S_RULE"; _i=$((_i+1)); done
_i=0; while [ "$_i" -lt 26 ]; do R3="$R3$S_RULE";  _i=$((_i+1)); done
_i=0; while [ "$_i" -lt 2 ];  do R2="$R2$S_RULE";  _i=$((_i+1)); done

log()   { printf "\n%s==> %s%s\n" "$C_G" "$*" "$C_0"; }
ok()    { printf '  %s%s%s%s\n' "$C_G" "$S_OK" "$C_0" "$*"; }
bad()   { printf '  %s%s%s%s\n' "$C_R" "$S_NO" "$C_0" "$*" >&2; }
note()  { printf '  %s%s%s %s\n' "$C_D" "$S_DOT" "$C_0" "$*"; }
gsec()  { [ "$YES" = yes ] && return 0   # --yes / 非终端下不打分组线：日志里没必要多这些行
          printf '\n  %s%s %s %s%s\n' "$C_D" "$R2" "$*" "$R3" "$C_0"; }
warn()  { printf "  %s%s 警告: %s%s\n" "$C_Y" "$S_WARN" "$*" "$C_0" >&2; }
die()   { printf "%s%s 错误: %s%s\n" "$C_R" "$S_NO" "$*" "$C_0" >&2; exit 1; }
die_two_actions() { die "只能选一个动作（--uninstall / --change-port / --rotate-secret / --show-info 互斥）"; }

# 「客户端要连的地址」这件事上，网卡地址 ≠ 公网地址。云上很常见的形状是网卡上只有
# 10.x / 172.16-31.x / 192.168.x，公网 IP 走 1:1 NAT：`ip route get … src` 探到的是内网那个，
# 写进接入链接里客户端永远连不上 —— 而 --yes 那条一行命令路径连问都不问（v1.0.10 之前就这样）。
# 所以下面先把「客户端连不到的地址」分出来，再向外部回显服务要真正的公网地址。
looks_like_ipv4() {  # 纯 shell 校验点分四段且每段 ≤255：不调 awk（更不用区间表达式），不起子进程
  local s=${1:-} p n=0
  case "$s" in ''|*[!0-9.]*|*..*|.*) return 1 ;; esac
  for p in ${s//./ }; do
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$p" -le 255 ] || return 1
    n=$((n+1))
  done
  [ "$n" = 4 ]
}

is_private_addr() {  # 私网 / 回环 / CGNAT / 链路本地 / 带冒号（当 IPv6 处理）/ 空 → 0
  case ${1:-} in
    '') return 0 ;;
    127.*|10.*|192.168.*|169.254.*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;  # 100.64.0.0/10
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;                          # 172.16.0.0/12
    *[:]*) return 0 ;;
    *) return 1 ;;
  esac
}

# 问几个「把你自己的地址回显给你」的服务，取出现次数最多的那个（机器多出口时可能不一致）。
# 顺序问（不并发，避免在只允许少量并发出站的小机器上互相挤）、强制 -4、`--noproxy '*'`
# （机器上留着 http_proxy 指向代理自身时，探测不能再去走那个代理，否则自己连自己）。
# 计数是手写的：这里开着 pipefail，`sort | uniq -c | sort -rn | head -1` 里 head 提前关管道
# 会让上游 sort 退 141，整条判定被误判成失败 —— 本项目在 v1.0.6 就为这事栽过一次。
probe_public_ip() {  # 结果写进 PUB_IP（探不到=空）/ PUB_IP_WHY / PUB_IP_TRYS
  local url out ip c d k best='' bestn=0 tie=no nt=0
  PUB_IP=''; PUB_IP_WHY=''; PUB_IP_TRYS=''
  for url in 'https://1.1.1.1/cdn-cgi/trace' 'https://api.ip.sb/ip' 'https://ipinfo.io/ip' \
             'https://ifconfig.me/ip'; do
    out=$(curl -4 -fsS --noproxy '*' --connect-timeout 3 --max-time 6 "$url" 2>/dev/null || true)
    [ -n "$out" ] || continue
    case $url in
      */cdn-cgi/trace) ip=$(printf '%s' "$out" | sed -n 's/^ip=\([0-9.]*\).*/\1/p') ;;
      *)               ip=$(printf '%s' "$out" | tr -dc '0-9.') ;;
    esac
    looks_like_ipv4 "${ip:-}" || continue
    PUB_IP_TRYS="$PUB_IP_TRYS $ip"
    # 已经有两家一致就够用了，不必把四个源都等完（最坏情况是 4×6 秒）
    bestn=0; tie=no; best=''
    for c in $PUB_IP_TRYS; do
      k=0
      for d in $PUB_IP_TRYS; do [ "$c" = "$d" ] && k=$((k+1)); done
      if [ "$k" -gt "$bestn" ]; then best=$c; bestn=$k; tie=no
      elif [ "$k" = "$bestn" ] && [ "$c" != "$best" ]; then tie=yes
      fi
    done
    [ "$bestn" -ge 2 ] && break
  done
  for c in $PUB_IP_TRYS; do nt=$((nt+1)); done
  if [ "$tie" = yes ]; then
    # 并列 = 这台机器可能有多出口/ECMP，猜哪个都可能错，宁可回去问人
    PUB_IP=''; PUB_IP_WHY="几个回显服务给出的地址不一致（$PUB_IP_TRYS）"
  else
    PUB_IP=$best
    [ -n "$best" ] && PUB_IP_WHY="$bestn/$nt 个回显服务一致"
  fi
}

# 控制 API 的 /v1/health 返回 200 多字符的 JSON，直接甩在屏幕上会把终端折行、把日志冲乱。
# 这里折成一行：只留「结论 + 三个关键字段」。判据用 case + sed，不用 awk 区间表达式
# （v1.0.8 的教训：Debian 12 自带的老 mawk 不认 {n} 还不报错）。解析不了就原样给（截断），
# 绝不把「解析失败」显示成「健康检查正常」。
health_summary() {  # health_summary <json> → 一行结论
  local j=${1:-} okv st ro rv
  [ -n "$j" ] || { printf '取不到（API 未启用、没装 curl，或服务没起来）'; return 0; }
  case $j in *'"ok"'*) : ;; *) printf '返回看不懂: %s' "$(printf '%s' "$j" | cut -c1-90)"; return 0 ;; esac
  okv=$(printf '%s' "$j" | sed -n 's/.*"ok":[[:space:]]*\([a-z]*\).*/\1/p')
  st=$(printf '%s' "$j" | sed -n 's/.*"status":[[:space:]]*"\([a-z_]*\)".*/\1/p')
  ro=$(printf '%s' "$j" | sed -n 's/.*"read_only":[[:space:]]*\([a-z]*\).*/\1/p')
  rv=$(printf '%s' "$j" | sed -n 's/.*"revision":[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | cut -c1-8)
  printf 'ok:%s' "${okv:-?}"
  [ -n "$st" ] && printf '（status %s' "$st" || printf '（'
  [ -n "$ro" ] && printf '，read_only %s' "$ro"
  [ -n "$rv" ] && printf '，构建 %s' "$rv"
  printf '）'
}

# ---------------------------------------------------------------- 参数解析 --
while [ $# -gt 0 ]; do
  case "$1" in
    --yes)         YES=yes ;;
    --binary)      BIN_SRC=${2:?--binary 需要路径}; shift ;;
    --port)        PORT=${2:?}; shift; PORT_GIVEN=yes ;;
    --listen)      LISTEN_IP=${2:?}; shift; LISTEN_IP_GIVEN=yes ;;
    --mode)        MODE=${2:?}; shift; MODE_GIVEN=yes ;;
    --user)        USERNAME=${2:?}; shift; USERNAME_GIVEN=yes ;;
    --run-user)    RUN_USER=${2:?}; shift; RUN_USER_GIVEN=yes ;;
    --secret)      SECRET=${2:?}; shift ;;
    --new-secret)  NEW_SECRET=yes; SECRET=auto; shift ;;
    --public-host) PUBLIC_HOST=${2:?}; shift; PUBLIC_HOST_GIVEN=yes ;;
    --max-conns)   MAX_CONNS=${2:?}; shift; MAX_CONNS_GIVEN=yes ;;
    --max-ips)     MAX_IPS=${2:?}; shift; MAX_IPS_GIVEN=yes ;;
    --quota-gb)    QUOTA_GB=${2:?}; shift; QUOTA_GB_GIVEN=yes ;;
    --quota-period) QUOTA_PERIOD=${2:?}; shift; QUOTA_PERIOD_GIVEN=yes ;;
    --up-mbps)     UP_MBPS=${2:?}; shift; UP_MBPS_GIVEN=yes ;;
    --down-mbps)   DOWN_MBPS=${2:?}; shift; DOWN_MBPS_GIVEN=yes ;;
    --no-limits)   WITH_LIMITS=no ;;
    --api-port)    API_PORT=${2:?}; shift; API_PORT_GIVEN=yes ;;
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

# 提问的两个共同扩展（--yes / 非终端下都不会走到，那条路仍是「有值就用、没值取默认」）：
#   输 ?  → 打印这一项的说明后重新问（不用再去翻 README）
#   输 q  → 立刻放弃退出，此时一个字都还没写盘
# 想真给某个变量填 q 这种字面值（比如用户名就叫 q），用命令行参数传：--user q
ask() {  # ask <变量名> <提示> <默认值> [正则] [说明]
  local __v=$1 __q=$2 __d=$3 __re=${4:-} __help=${5:-} __in __eof
  local __cur=${!1:-}
  if [ "$YES" = "yes" ] && [ -n "$__cur" ]; then return 0; fi
  while :; do
    printf '  %s' "$__q [${__d}]: "
    __in=''; __eof=no
    IFS= read -r __in || __eof=yes
    case "$__in" in
      '?'|'？')
        if [ "$__eof" = yes ]; then die '标准输入已经结束，不能再看说明，请用命令行参数指定'; fi
        if [ -n "$__help" ]; then printf '%s%s%s\n' "$C_D" "$__help" "$C_0"; else note '这一项没有额外说明'; fi
        continue ;;
      q|Q|quit|QUIT)
        echo '已放弃，未改动系统'; exit 0 ;;
    esac
    [ -z "$__in" ] && __in="$__d"
    if [ -n "$__re" ] && ! printf '%s' "$__in" | grep -Eq "$__re"; then
      # 提示词末尾没有换行，报错前先补一个换行，否则「取值不合法」会挤在同一行里看不清
      # EOF 且默认值不合法时必须退出：否则 continue 会再次 read 到 EOF，无限循环卡死
      if [ "$__eof" = "yes" ]; then
        echo >&2
        die "非交互模式下无法提问，且默认值 '$__in' 不合法。请用对应的命令行参数显式指定"
      fi
      echo >&2; warn "取值不合法，重新输入"; continue
    fi
    printf -v "$__v" '%s' "$__in"
    return 0
  done
}
yn() {  # yn <变量名> <提示> <yes|no> [说明]
  local __v=$1 __q=$2 __d=$3 __help=${4:-} __in __eof
  local __cur=${!1:-}
  if [ "$YES" = "yes" ] && [ -n "$__cur" ]; then return 0; fi
  while :; do
    printf '  %s' "$__q [${__d}]: "
    __in=''; __eof=no
    IFS= read -r __in || __eof=yes
    case "$__in" in
      '?'|'？')
        if [ "$__eof" = yes ]; then die '标准输入已经结束，不能再看说明，请用命令行参数指定'; fi
        if [ -n "$__help" ]; then printf '%s%s%s\n' "$C_D" "$__help" "$C_0"; else note '这一项没有额外说明'; fi
        continue ;;
      q|Q|quit|QUIT)
        echo '已放弃，未改动系统'; exit 0 ;;
    esac
    [ -z "$__in" ] && __in="$__d"
    case "$__in" in
      y|Y|yes|YES) __in=yes ;;
      n|N|no|NO)   __in=no ;;
      *) if [ "$__eof" = "yes" ]; then echo >&2; die "非交互模式下无法提问，请用 --yes 或对应参数指定"; fi
         echo >&2; warn "回答 yes 或 no"; continue ;;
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
    ok "使用脚本内置的二进制（自解压）"
    return 0
  fi
  # 三种命名都要能找到：与实例同名的、上游风格的、发布资产名（mtp-proxy- 前缀）
  for p in "$(dirname "$0")/$SERVICE"-*-x86_64-linux-musl-static \
           "$(dirname "$0")"/telemt-*-x86_64-linux-musl-static \
           "$(dirname "$0")"/mtp-proxy-*-x86_64-linux-musl-static; do
    [ -f "$p" ] && { BIN_SRC="$p"; note "使用同目录的二进制：$p"; return 0; }
  done
  # 本机留底那份安装器故意不含 28MB 负载（它只管改配置/卸载），所以这里要给出路，
  # 不能让人以为脚本坏了
  if ! grep -qx '^# __TELEMT_PAYLOAD_BEGIN__$' "$0" 2>/dev/null; then
    die "这份脚本不含内置二进制（本机留底的那份就是这样的）。装或重装请用 README 里那一行安装命令；
        它会把 secret 原样沿用，你已接入的客户端不会失效。改端口/查状态用 mtp 就够了。
        确实要用这份脚本装：把静态二进制放同目录，或加 --binary <路径>。"
  fi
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
    ok '静态性 OK：readelf -d 里没有 NEEDED'
  else
    note "提示：本机没有 readelf，静态性只能靠 $BIN_SRC 的来源保证"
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
  note "配置权限已按约定重建：$(stat -c'%a %U:%G' "$CONF" 2>/dev/null)"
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
    ok "监听正常（端口 $want）"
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
    note "端口本来就是 $NEW_PORT，什么都没改"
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
      note "端口 $NEW_PORT 是低位端口，已给服务加 CAP_NET_BIND_SERVICE"
    else
      sed -i -E 's|^CapabilityBoundingSet=.*|CapabilityBoundingSet=|; s|^AmbientCapabilities=.*|AmbientCapabilities=|' "$UNIT"
      note "端口 $NEW_PORT 是高位端口，已收回 CAP_NET_BIND_SERVICE"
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
  note "云主机记得在安全组放行 $NEW_PORT/tcp，并关掉旧端口 $cur 的放行"
  note "回滚：mtp port $cur"
}

do_rotate_secret() {
  require_installed
  local n new bak cur
  n=$(conf_user_count "$CONF")
  [ "$n" = 1 ] || die "配置里有 $n 条用户，不敢自动换：请手工编辑 $CONF 的 [access.users]"
  cur=$(conf_get "$CONF" server port || true)
  if [ "$YES" != yes ]; then
    yn GO '换 secret 会让已接入的客户端全部失效（必须重新导入链接），继续？' no \
      '只是换端口、改限速的话别用这个动作：选菜单 3 或跑 mtp port，secret 保持不变，客户端不用动'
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
    note "没找到 $CONF 也没找到 $UNIT：这个实例大概已经卸载过了"
    exit 0
  fi
  u=$(unit_run_user || true); [ -n "$u" ] || u=$RUN_USER
  log '将删除的东西'
  [ "$YES" = yes ] || printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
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
  [ "$YES" = yes ] || printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
  if [ "$YES" != yes ]; then
    yn GO '确认卸载？' no 'no = 什么都不删，直接退出。yes = 按上面这份清单删；只拆服务、留着配置与数据用 --keep-data'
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
  ok '已停用并删除单元'

  if [ -f "$REGISTRY" ]; then
    grep -vx "$SERVICE" "$REGISTRY" > "$REGISTRY.tmp" 2>/dev/null || true
    if [ -s "$REGISTRY.tmp" ]; then
      mv -f "$REGISTRY.tmp" "$REGISTRY"; keep_helper=yes
      note '还有别的实例注册着，保留 mtp 命令'
    else
      rm -f "$REGISTRY" "$REGISTRY.tmp"
    fi
  fi
  if [ "$keep_helper" != yes ]; then
    if [ -f "$HELPER" ] && grep -qF "$HELPER_MARK" "$HELPER" 2>/dev/null; then
      rm -f "$HELPER"; ok "已删除 $HELPER"
    fi
    rm -rf "$SHARE_DIR"
  fi

  if [ "$KEEP_DATA" != yes ]; then
    rm -rf "$CONF_DIR" "$DATA_DIR"
    rm -f "$BIN" "/var/log/$SERVICE.out"
    ok '已删除配置、数据目录与二进制'
    if [ -n "$u" ] && [ "$u" != root ] && id "$u" >/dev/null 2>&1; then
      other=$(grep -rl "^User=$u$" /etc/systemd/system/*.service 2>/dev/null | grep -v "^$UNIT\$" | head -1 || true)
      if [ -n "$other" ]; then
        note "账号 $u 仍被 $(basename "$other") 使用，保留"
      else
        userdel "$u" 2>/dev/null && ok "已删除服务账号 $u" \
          || warn "账号 $u 删除失败（可能属主进程还在），手工清：userdel $u"
      fi
    fi
  else
    note "按 --keep-data 保留了配置与数据：$CONF_DIR、$DATA_DIR"
  fi

  # 空壳目录收尾（只在隔离前缀下做，见函数注释）
  if [ "$KEEP_DATA" != yes ] && [ "$PREFIX" != / ]; then
    prune_empty_of "$PREFIX" "$CONF_DIR" "$DATA_DIR" "$BIN" "$BIN_DIR" "$SHARE_DIR"
  fi

  log '卸载完成'
  if [ "$keep_helper" = yes ]; then
    note 'mtp 命令还在（其它实例仍在用），本实例已从实例清单里摘掉'
  else
    note 'mtp 命令已一并删除'
  fi
  note "还没删的：$(ls -d "$CONF_DIR" "$DATA_DIR" 2>/dev/null | tr '\n' ' ')"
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
    note "留底安装器正文 $STORED"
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

# 与安装器里的 health_summary 是同一份逻辑（这里是独立脚本，不能去 source 安装器正文，
# 那份有 28MB 负载和一堆全局副作用）。改一处要记得改两处。
health_summary() {  # health_summary <json> → 一行结论
  local j=${1:-} okv st ro rv
  [ -n "$j" ] || { printf '取不到（API 未启用、没装 curl，或服务没起来）'; return 0; }
  case $j in *'"ok"'*) : ;; *) printf '返回看不懂: %s' "$(printf '%s' "$j" | cut -c1-90)"; return 0 ;; esac
  okv=$(printf '%s' "$j" | sed -n 's/.*"ok":[[:space:]]*\([a-z]*\).*/\1/p')
  st=$(printf '%s' "$j" | sed -n 's/.*"status":[[:space:]]*"\([a-z_]*\)".*/\1/p')
  ro=$(printf '%s' "$j" | sed -n 's/.*"read_only":[[:space:]]*\([a-z]*\).*/\1/p')
  rv=$(printf '%s' "$j" | sed -n 's/.*"revision":[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | cut -c1-8)
  printf 'ok:%s' "${okv:-?}"
  [ -n "$st" ] && printf '（status %s' "$st" || printf '（'
  [ -n "$ro" ] && printf '，read_only %s' "$ro"
  [ -n "$rv" ] && printf '，构建 %s' "$rv"
  printf '）'
}

# 下面三个 helper 与安装器正文里的那份是同一套逻辑（这里是独立脚本，不能去 source 安装器正文）。
# 改一处记得改两处。
looks_like_ipv4() {  # 纯 shell 校验点分四段且每段 ≤255
  local s=${1:-} p n=0
  case "$s" in ''|*[!0-9.]*|*..*|.*) return 1 ;; esac
  for p in ${s//./ }; do
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$p" -le 255 ] || return 1
    n=$((n+1))
  done
  [ "$n" = 4 ]
}

is_private_addr() {  # 私网 / 回环 / CGNAT / 链路本地 / 带冒号 / 空 → 0（客户端从公网连不到）
  case ${1:-} in
    '') return 0 ;;
    127.*|10.*|192.168.*|169.254.*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;  # 100.64.0.0/10
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;                          # 172.16.0.0/12
    *[:]*) return 0 ;;
    *) return 1 ;;
  esac
}

# 在听 / 没在听 / 说不准。三档不能压成两档：Alpine 那种没装 iproute2 的机器上，
# 「检测不了」显示成「没在听」会让人去查一个根本不存在的问题。
# 匹配一律先收进变量：`ss … | grep -q` 里 grep 命中就关管道，生产端吃 SIGPIPE 退 141，
# 本命令开头开了 pipefail，会把「匹配成功」判成失败（v1.0.6 的教训）。
listen_state() {  # listen_state <端口> → 是 / 否 / 未知（原因）
  local port=$1 out=''
  if command -v ss >/dev/null 2>&1; then
    out=$(ss -Htln "( sport = :$port )" 2>/dev/null || true)
    case $out in *":$port "*) printf '是' ;; *) printf '否' ;; esac
  elif command -v netstat >/dev/null 2>&1; then
    out=$(netstat -tln 2>/dev/null || true)
    if [ -z "$out" ]; then
      printf '未知（netstat 没有吐出任何内容）'
    elif grep -qE "[:.]$port[[:space:]]" <<<"$out"; then
      printf '是'
    else
      printf '否'
    fi
  elif timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
    printf '是'
  else
    printf '未知（本机没有 ss/netstat）'
  fi
}

# 与安装器正文里的 conf_get 同一份逻辑（这里不能去 source 安装器：那份带 28MB 负载和全局副作用）。
# 必须按「表」取键：配置里 `port` 出现在 [server] 和 [server.api] 两处，裸 grep 第一个命中
# 取到的可能是 API 端口，于是自检会把端口说错 —— 这一点比"少打印一格"严重得多。
conf_get() {  # conf_get <文件> <表名> <键> → 值（去掉引号）；找不到时退出码非 0
  local want=$1 key=$2
  awk -v want="$want" -v key="$key" '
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
  ' "$3" 2>/dev/null
}

usage() {
  cat <<'U'
用法: mtp [-s 服务名] <命令> [参数]

  status              运行状态：active/自启/重启次数/端口/健康检查 + 接入信息
  link                接入信息四行（链接地址 / 服务器 / 端口 / secret）
  doctor [--tg-all]   只读自检：服务与配置、"无 TLS"的三条证据、接入地址是不是内网地址、
                      控制 API 有没有绑到公网、以及这台机器到 Telegram 的出站通不通
                      （默认只探 12 个 Telegram 目标，--tg-all 全探；什么都不改）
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
      # 只在真重启过的时候才附那句提示：每次 status 都跟着「大于 0 就是在崩溃循环」是噪音
      nr=$(systemctl show "$svc" -p NRestarts --value 2>/dev/null || true)
      case "${nr:-}" in
        ''|0) printf '  重启次数   %s\n' "${nr:-未知}" ;;
        *)    printf '  重启次数   %s ← 大于 0 就是崩过并自动拉起（mtp logs 看原因）\n' "$nr" ;;
      esac
      printf '  启动于     %s\n' "$(systemctl show "$svc" -p ActiveEnterTimestamp --value 2>/dev/null || true)"
    fi
    if ! info=$(run --show-info 2>/dev/null) || [ -z "$info" ]; then
      echo '  接入信息读不出来，原因：' >&2
      run --show-info >&2 || true
      exit 1
    fi
    port=$(printf '%s\n' "$info" | sed -n 's/^  端口[[:space:]]*//p' | head -1 | tr -d ' ')
    if [ -n "$port" ]; then
      # 三档探测（ss → netstat → 真连一次 TCP）在 listen_state 里，doctor 用的是同一份
      printf '  端口       %s  监听: %s\n' "$port" "$(listen_state "$port")"
    fi
    if [ -n "${api:-}" ] && [ -f "$api" ]; then
      a=$(awk '/^[[:space:]]*\[server\.api\]/{f=1;next} /^[[:space:]]*\[/{f=0} f && /^[[:space:]]*listen/{print}' "$api" \
           | tr -d ' "' | sed 's/^listen=//' | cut -d: -f2)
      if [ -n "$a" ]; then
        # 折叠版健康检查：以前这里直接把 /v1/health 那 200 多字符 JSON 原样打印，
        # 终端一窄就折成三四行，status 的输出形状全乱（下面 health_summary 里有说明）
        printf '  健康检查   %s\n' "$(health_summary "$(curl -s --max-time 5 "http://127.0.0.1:$a/v1/health" || true)")"
      fi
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
  doctor)
    # 只读自检：什么都不改（只在 /tmp 下建探测用的临时目录）。目标是让人敲一条命令就能把
    # 「装没装好、地址填对没、是不是真的没有 TLS、出站通不通」四件事看清楚 —— 所以每一项
    # 都打印判据本身，而不是只打印「正常」。参考实现的样式（[INFO]/逐项回显）借了，
    # 它那些危险动作（kill 占端口的进程、apt update、把明文拉回来的文件当密钥）一个都没借。
    tg_all=no
    case "${1:-}" in --tg-all) tg_all=yes ;; esac
    dn=0
    warn_line() { printf '  注意       %s\n' "$*"; dn=$((dn+1)); }

    # 配置路径：优先单元文件里 ExecStart 指的那份（隔离安装也在里面），没有单元再按约定推
    conf=$(sed -n 's|^ExecStart=.*run \([^ ]*\.toml\).*|\1|p' "/etc/systemd/system/$svc.service" 2>/dev/null | head -1)
    [ -n "$conf" ] && [ -f "$conf" ] || conf="$PREFIX/etc/$svc/$svc.toml"
    printf '=== 1. 这台机器 ===\n'
    os=$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-未知}")
    printf '  系统       %s\n' "${os:-未知}"
    printf '  内核/架构  %s %s\n' "$(uname -r)" "$(uname -m)"
    if command -v awk >/dev/null 2>&1; then
      awkv=$({ awk -W version 2>&1 || awk --version 2>&1; } | head -1 | cut -d, -f1 | cut -c1-30)
      # 这里故意用区间表达式当「探针」：探出来的结果只影响这一行怎么打印，
      # 不参与任何判断逻辑（本脚本读配置一律不用区间表达式，Debian 12 的老 mawk 不认它）
      if printf 'aaaaaaaaaa\n' | awk '/a{10}/{f=1} END{exit !f}' 2>/dev/null; then
        awkp='支持区间表达式'
      else
        awkp='不支持区间表达式（本项目不依赖它，v1.0.8 起改用长度判定）'
      fi
      printf '  awk        %s（%s） %s\n' "$(command -v awk)" "${awkv:-版本未知}" "$awkp"
    else
      warn_line '这台机器上没有 awk：安装器读配置会明确报错，不会静默换密钥，但装上 gawk 或 mawk 更省事'
    fi

    printf '\n=== 2. 服务 ===\n'
    printf '  实例       %s\n' "$svc"
    printf '  配置       %s\n' "$conf"
    if [ ! -f "$conf" ]; then
      warn_line "配置文件读不出来（$conf）：这个实例可能没装，或者 --prefix/--service 不对"
      printf '\n自检结束：%s 项需要处理（上面标了「注意」的）\n' "$dn"
      exit 1
    fi
    printf '  权限/归属  %s\n' "$(stat -c '%a %U:%G' "$conf" 2>/dev/null || true)"
    [ "$(stat -c%a "$conf" 2>/dev/null || true)" = 640 ] \
      || warn_line "配置权限不是 0640（现在是 $(stat -c%a "$conf" 2>/dev/null || echo 未知)）：secret 可能被本机其它用户读到"
    if [ -f "/etc/systemd/system/$svc.service" ]; then
      printf '  状态       %s   开机自启 %s   重启次数 %s\n' \
        "$(systemctl is-active "$svc" 2>/dev/null || true)" \
        "$(systemctl is-enabled "$svc" 2>/dev/null || true)" \
        "$(systemctl show "$svc" -p NRestarts --value 2>/dev/null || true)"
      [ "$(systemctl is-active "$svc" 2>/dev/null || true)" = active ] \
        || warn_line '服务不是 active：mtp logs 看原因'
    else
      warn_line '没有 systemd 单元（这台机器上是 --no-systemd 装的？重启/自启交给你自己管）'
    fi
    exe=$(sed -n 's|^ExecStart=\([^ ]*\).*|\1|p' "/etc/systemd/system/$svc.service" 2>/dev/null | head -1)
    [ -n "$exe" ] && [ -x "$exe" ] && printf '  版本       %s\n' "$("$exe" --version 2>/dev/null | head -1)"

    printf '\n=== 3. 「无 TLS」的三条证据（从写好的配置里读）===\n'
    for k in tls mask tls_emulation; do
      case "$k" in
        tls) want=general.modes ;;
        *)   want=censorship ;;
      esac
      v=$(conf_get "$want" "$k" "$conf" 2>/dev/null || true)
      case "${v:-}" in
        false) printf '  %-14s false\n' "$k =" ;;
        true)  printf '  %-14s %s\n' "$k =" "$v"; warn_line "$k 被改成了 true：这台机器已经在做 TLS/fake TLS 外观，不再是本项目承诺的行为" ;;
        *)     printf '  %-14s %s\n' "$k =" "${v:-读不到}"; warn_line "读不到 $k 这一项（$want 表里）：配置可能被手改坏，或者不是本安装器写的" ;;
      esac
    done
    mp=$(conf_get general use_middle_proxy "$conf" 2>/dev/null || true)
    # true/false 都不是毛病：安装时探 Telegram middle-end(8888) 可达就是 true，被机房过滤
    # 回退 Direct 直连就是 false。这里只报事实，读不到才说明配置被改坏。
    printf '  %-14s %s（装机时探测 8888 可达性的结果，true/false 都正常）\n' 'use_middle_proxy =' "${mp:-读不到}"
    case "${mp:-}" in true|false) : ;; *) warn_line '读不到 use_middle_proxy：配置可能被手改坏，或者不是本安装器写的' ;; esac

    printf '\n=== 4. 接入地址 ===\n'
    host=$(conf_get general.links public_host "$conf" 2>/dev/null || true)
    lip=$(conf_get server.listeners ip "$conf" 2>/dev/null || true)
    port=$(conf_get server port "$conf" 2>/dev/null || true)
    shown=$host
    if [ -n "$host" ] && ! looks_like_ipv4 "$host"; then
      rip=$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}')
      [ -n "$rip" ] && shown="$host（解析到 $rip）"
      host=${rip:-$host}
    fi
    printf '  接入地址   %s\n' "${shown:-没配}"
    if [ -z "$host" ]; then
      warn_line '配置里没有 public_host：接入链接会缺地址，重跑安装命令带 --public-host <地址>'
    elif looks_like_ipv4 "$host" && is_private_addr "$host"; then
      warn_line "接入地址 $host 是内网/回环地址：只有能路由到它的那台客户端连得上。云主机上一般应填公网 IP 或域名"
    fi
    lst=$(listen_state "${port:-0}")
    printf '  监听       %s:%s（本机探测：%s）\n' "${lip:-未配}" "${port:-?}" "$lst"
    [ "$lst" = 是 ] || warn_line "端口 ${port:-?} 没在听或测不出来：先 mtp logs"
    printf '  放行       云主机还要在安全组/防火墙放行 %s/tcp（这一步在云上做，本机看不出来）\n' "${port:-?}"

    printf '\n=== 5. 控制 API ===\n'
    api_on=$(conf_get server.api enabled "$conf" 2>/dev/null || true)
    apil=$(conf_get server.api listen "$conf" 2>/dev/null || true)
    if [ "$api_on" != true ] || [ -z "$apil" ]; then
      printf '  没启用（想开就重跑安装命令带 --api-port 9091）\n'
    else
      ah=${apil%:*}; ap=${apil##*:}
      case "$ah" in
        127.0.0.1|localhost|::1) printf '  监听       %s（只在本机，正常）\n' "$apil" ;;
        *) warn_line "控制 API 绑在 $ah —— 承诺只监听 127.0.0.1，现在它可能对外暴露（重跑安装命令带 --api-port $ap 改回来）" ;;
      esac
      [ -z "$ap" ] || [ "$ap" != "$port" ] || warn_line "控制 API 与代理端口同为 $ap：两者会抢同一个端口"
      printf '  健康检查   %s\n' "$(health_summary "$(curl -s --max-time 5 "http://127.0.0.1:$ap/v1/health" || true)")"
      nu=$(awk 'BEGIN{f=0} index($0,"[access.users]")==1{f=1;next} /^[[:space:]]*\[/{f=0} f' "$conf" 2>/dev/null \
            | awk -F'"' '/^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*"/{ if (length($2)==32) n++ } END{print n+0}')
      printf '  用户数     %s\n' "${nu:-0}"
      [ "${nu:-0}" = 0 ] && warn_line '配置里 [access.users] 没有 32 位十六进制的密钥：这代理没有可用用户'
    fi

    printf '\n=== 6. 这台机器到 Telegram 的出站 ===\n'
    if ! command -v curl >/dev/null 2>&1; then
      warn_line '本机没有 curl，这一段跳过（拿不到 Telegram 的官方目标列表）'
    else
      tg=$(curl -4 -fsSL --noproxy '*' --connect-timeout 4 --max-time 12 \
             https://core.telegram.org/getProxyConfig 2>/dev/null \
           | awk '/^proxy_for/ { t=$NF; sub(/;$/, "", t); if (t ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) print t }' \
           | sort -u)
      tg_n=$(printf '%s\n' "$tg" | grep -c . || true)
      if [ "$tg_n" = 0 ]; then
        warn_line '拿不到 Telegram 的官方目标列表（core.telegram.org 不通）：这台机器的出站本身可能就有问题'
      else
        pick=$tg
        [ "$tg_all" = yes ] || pick=$(printf '%s\n' "$tg" | sed -n '1,12p')
        tn=0; pn=0
        for t in $pick; do pn=$((pn+1)); done
        tmpd=$(mktemp -d)
        # 并发探 TCP（只建连接不发业务数据）：后台任务各写一个结果文件，最后统计。
        # 不用 `printf | grep -q`，也不在这里挂管道，pipefail 下都容易自己骗自己。
        for t in $pick; do
          tn=$((tn+1))
          ( if timeout 3 bash -c "exec 3<>/dev/tcp/${t%%:*}/${t##*:}" 2>/dev/null
            then printf 'ok %s\n' "$t" > "$tmpd/$tn"
            else printf 'no %s\n' "$t" > "$tmpd/$tn"; fi ) &
        done
        wait
        n_ok=0; n_no=0; bad=''
        for f in "$tmpd"/*; do
          [ -f "$f" ] || continue
          r=$(cut -d' ' -f1 "$f" 2>/dev/null || true)
          if [ "$r" = ok ]; then n_ok=$((n_ok+1)); else n_no=$((n_no+1)); bad="$bad $(cut -d' ' -f2 "$f" 2>/dev/null || true)"; fi
        done
        rm -rf "$tmpd"
        printf '  探测       %s 个目标（官方列表共 %s 个）：可达 %s / 不可达 %s\n' "$pn" "$tg_n" "$n_ok" "$n_no"
        [ "$n_no" = 0 ] || printf '  不可达的   %s\n' "$(printf '%s' $bad | tr ' ' '\n' | head -6 | tr '\n' ' ')"
        printf '  说明       这一段走 HTTPS 去 core.telegram.org 取目标列表，跟本代理有没有 TLS 无关；\n'
        printf '             少量目标连不上通常是本机被按 IP 过滤，代理还能用；整段都连不上才要查出站。\n'
        if [ "$n_ok" = 0 ]; then
          warn_line "官方目标 $pn 个全部连不上：这台机器的出站大概率被限制（换机房或查路由），代理本身可能没坏"
        elif [ "$n_no" != 0 ]; then
          printf '  提示       部分不可达属常见现象；若客户端也连不上，重点查本机出站与安全组\n'
        fi
      fi
    fi

    printf '\n=== 7. 接入信息（与 mtp link 完全一致）===\n'
    run --show-info || warn_line '接入信息读不出来（上面第 3 节的原因多半就是根子）'
    printf '\n'
    if [ "$dn" = 0 ]; then
      printf '自检结束：没有需要处理的问题（什么都没改动）\n'
    else
      printf '自检结束：%s 项需要处理（见上面标「注意」的行；本次运行什么都没改动）\n' "$dn"
    fi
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
  note "快捷命令 $HELPER（mtp status / mtp link / mtp doctor / mtp port <端口> / mtp secret）"
}

# -------------------------------------------------------------------- 动作 --
[ "$(id -u)" = "0" ] || die "需要 root（sudo bash $0）"

menu_pick_action() {
  local in installed st auto port n inst menu_def m_tip helper
  installed='未安装'
  [ -f "$CONF" ] && installed='已安装'
  # 还没装的时候 3/4/5 根本无从下手（没有配置可改），与其让人选了吃一句报错，
  # 不如在菜单上就写清楚。参考脚本给不支持的架构打「[不支持当前架构]」，借这个意思。
  m_tip=''
  [ -f "$CONF" ] || m_tip='　（还没装）'
  # 状态/端口从现成的地方读（单元 + 配置文件）。读不出来就整格不显示：
  # 菜单是给人看一眼「现在装的是什么」的，不能因为探测失败就报错或卡住。
  st=''; auto=''; port=''
  if [ -f "$UNIT" ] && cmd_have systemctl; then
    st=$(systemctl is-active "$SERVICE" 2>/dev/null || true)
    auto=$(systemctl is-enabled "$SERVICE" 2>/dev/null || true)
  fi
  if [ -f "$CONF" ]; then
    port=$(conf_get "$CONF" server port 2>/dev/null || true)
  fi
  n=0; inst=''
  if [ -f "$REGISTRY" ]; then
    inst=$(grep . "$REGISTRY" 2>/dev/null | tr '\n' ' ' || true)
    n=$(printf '%s\n' "$inst" | grep -c . || true)
  fi
  # 说明列对齐到第 26 列。中文按 2 格手工数出来的 —— printf %-Ns 按「字节」补空格，
  # 一个中文 3 字节 2 格，用 %-N 会把整列拉歪。
  menu_print() {
    cat <<EOF

  mtp-proxy 管理菜单
  实例: $SERVICE（$installed）
EOF
    if [ "$YES" != yes ]; then
      # 值都是 ASCII（active/enabled/端口数字），所以 %-9s 安全，能把两行的第二列对齐
      [ -n "$st" ]   && printf '  状态: %-9s 开机自启: %s\n' "$st" "${auto:-未知}"
      [ -n "$port" ] && printf '  监听: %-9s 服务账号: %s\n' "$port" "$RUN_USER"
      [ "$n" -gt 1 ] && printf '  本机实例: %s\n  （多实例请用 --service 指定，或 mtp -s <名字>）\n' "$inst"
      printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
    fi
    printf '  配置: %s\n' "$CONF"
    cat <<EOF
  1) 安装 / 重新配置     改限速/配额/模式也走这里，secret 自动沿用
  2) 卸载                默认连配置与数据一起删，会再问一句
  3) 修改端口            secret 与其它设置不动$m_tip
  4) 修改 secret         端口与其它设置不动（旧链接作废）$m_tip
  5) 看接入信息          链接地址 / 服务器 / 端口 / secret$m_tip
  6) 自检                只读体检：服务/配置/是不是真没有 TLS/地址是否内网/到 Telegram 的出站
  0) 退出                不做任何改动
EOF
    [ "$YES" != yes ] && printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
    printf '  运行状态之类的快捷命令：mtp status、mtp link、mtp doctor、mtp logs\n'
  }
  menu_print
  # 默认值 = 屏幕上打印的那个数：没装过 → 1（安装）；已装 → 5（只看接入信息）。
  # 已装时把回车指向「重新配置」太危险 —— 那会重写配置并重启服务，误碰一下就把代理断了。
  if [ "$installed" = 未安装 ]; then menu_def=1; else menu_def=5; fi
  while :; do
    printf '选择 [%s]: ' "$menu_def"
    in=''; IFS= read -r in || { echo; ACTION=install; return 0; }   # EOF → 取默认，绝不卡死
    case "${in:-}" in
      '') ACTION=$([ "$menu_def" = 1 ] && echo install || echo show-info); return ;;
      '?') menu_print; continue ;;
      1)  ACTION=install; return ;;
      2)  ACTION=uninstall; return ;;
      3)  ACTION=change-port; return ;;
      4)  ACTION=rotate-secret; return ;;
      5)  ACTION=show-info; return ;;
      6)  # 自检交给生成的 mtp 快捷命令做：它是「读现成状态」的那一侧，逻辑不用重写一遍。
          # 快捷命令还没生成（从没装过，或被人删了）就明说，不假装体检过了。
          helper="$PREFIX/usr/local/bin/mtp"
          if [ -x "$helper" ]; then
            "$helper" -s "$SERVICE" doctor
            exit $?
          fi
          warn "还没装过（$helper 不在），先选 1 安装"; continue ;;
      0|q|Q|quit|exit) echo '未做任何改动'; exit 0 ;;
      *) warn '请输入 1-6 或 0（输 ? 重看菜单）'; continue ;;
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
note "内核 $(uname -r) / arch $(uname -m)"
if command -v systemctl >/dev/null; then ok 'systemd 可用'; else
  warn '没有 systemd，改用 --no-systemd 手工运行'
  USE_SYSTEMD=no
fi
locate_binary
check_binary

case "$MODE" in secure|secure+classic|classic) : ;; *) MODE='' ;; esac
case "$QUOTA_PERIOD" in daily|weekly|monthly|none) : ;; *) QUOTA_PERIOD='' ;; esac

# ---------------------------------------------------------------- 收集配置 --
# 每一项都带一段说明（第 5 个参数），交互时输 ? 就能看到，不必去翻 README。
# 文案的原则：说清「这个值是谁在用什么时候用」+「填错了会怎样」+「装完怎么改」。
H_PORT='对外的代理端口，客户端就连它（常见 8443/9443/20123）。云主机要在安全组放行同一个端口；
  端口被别的进程占着会拒绝安装并告诉你占用者。装完改：mtp port <端口>'
H_LISTEN='0.0.0.0 = 所有网卡都听（默认，正常就这么填）。只想在本机试一下才填 127.0.0.1'
H_MODE='secure = 链接里的 secret 前面加 dd 前缀（更安全，推荐）；classic = 老协议，secret 就是裸值；
  secure+classic = 两种都收。tls 这一项恒为 false：本产物不做真 TLS，也不做 fake TLS 的外观'
H_USER='只是配置文件里的键名，客户端不会用到它。限速/配额是按这个名字挂在 [access.user_*] 表上的，
  改名那些表要跟着改（对不上 telemt 会拒绝启动）。只给自己用一条就够；想每人一把密钥、分别算流量，
  就多写几条（安装器一次只写一条，之后的用 ops/apply-limits.sh 或手工加）'
H_SECRET='选 no = 随机生成一把（推荐，够用）。选 yes = 你自己给，必须正好 32 位十六进制，
  常用于把旧密钥原样迁到新机器。这 32 位才是访问凭据：客户端里填的就是它，泄露等于把代理交出去'
H_HEX='正好 32 位十六进制（0-9a-f，大小写都行）。自己生成一份：od -An -tx1 -N16 /dev/urandom | tr -d " \n"'
H_HOST='打印进链接里给客户端填的地址，必须是客户端真能连到的地址：云主机上一般填公网 IP 或域名。
网卡上的地址不等于公网地址 —— 很多云上网卡只有 10.x/172.x/192.168.x，公网 IP 走 NAT，这时候
填内网地址就是「装好了但谁都连不上」。安装器会先向几个回显服务要公网地址，拿不到会明确问你，
不再拿内网地址糊过去。装完想复查用 mtp doctor（它会明确告警「接入地址是内网地址」）。
  有域名填域名更好（IP 变了不必改链接），纯 IP 也行。这一项只影响打印出来的链接长什么样，填错了服务照样起，装完用 mtp link 复核即可'
H_LIMITS='给这个用户加并发/来源 IP/流量配额/带宽上限，写进 [access.user_*] 表。
  只给自己用可以全不设；要借给别人就用它兜着（至少设来源 IP 数 + 限速）。装完也能改：
  重跑那一行安装命令带上对应参数（secret 会自动沿用）'
H_CONNS='这一把密钥能同时建立多少根 TCP 连接，0 = 不限。手机和电脑各自会占几根，给太小会明显卡顿'
H_IPS='同一把密钥允许多少个不同来源 IP 同时在用，0 = 不限。这一项是防密钥被人转送给一群人'
H_QUOTA='每个周期允许跑多少 GB（上下行合计），0 = 不限。 telemt 把已用量存在数据目录里，重启不丢'
H_PERIOD='daily / weekly / monthly / none。填 none 表示不按周期重置，此时上面的 GB 配额不生效'
H_DOWN='下行限速 Mbps，0 = 不限。换算：1 MB/s ≈ 8 Mbps，所以 30 Mbps ≈ 3.7 MB/s'
H_UP='上行限速 Mbps，0 = 不限（上行是你发出去的量，看图/发视频时更吃上行）'
H_API='本机的控制/查询 API 端口，只绑 127.0.0.1，不对外网监听 —— 它和 8443 那个对外端口是两回事。
  填 0 = 彻底关掉，少一个监听端口。留着它才有：mtp status 的「健康检查」给确定答案（到 Telegram
  数据中心的路径通不通）、curl http://127.0.0.1:<端口>/v1/users 看每条密钥的实时用量、
  ops/tools 下那几个校验脚本能跑。不想开就填 0，功能上没有任何影响'
H_SYSTEMD='装成 systemd 服务并开机自启（推荐）：崩溃自动拉起、可 mtp restart/logs、重启机器自己回来。
  选 no 就只是把进程用 setsid 拉起来，日志在 /var/log/<服务名>.out，机器重启后不会自己起来'

# 重配置时先拿「现有配置里的值」当默认值。v1.0.8 及更早只沿用 secret，端口/绑定/模式/用户名/
# 限速会退回 8443/0.0.0.0/secure/me/默认档：只重跑那一行命令（README 的写法，不带 --port）的人，
# 交互时被问到 [8443] 会以为没记住旧端口，而 --yes 重跑则真的把端口悄悄换掉了 —— 客户端立刻连不上。
# 显式给过参数的那几项以命令行为准（*_{GIVEN} 标记）。
# 判数字一律用 is_num（case 实现），不写 `printf | grep -q`：本脚本开着 pipefail，
# 生产者撞上提前关闭的管道会吃 SIGPIPE 退 141，整条流水线会被误判成失败。
is_num() { case ${1:-} in ''|*[!0-9]) return 1 ;; *) return 0 ;; esac; }
if [ -f "$CONF" ]; then
  INHERITED=''
  p_port=$(conf_get "$CONF" server port 2>/dev/null || true)
  if [ "$PORT_GIVEN" != yes ] && is_num "$p_port"; then
    PORT=$p_port; INHERITED="$INHERITED / 端口 $p_port"
  fi
  # [[server.listeners]] 是「表数组」，conf_get 只认 [表名]，这里单独按那一节取 ip。
  # 整个 awk 程序写在一行里：不用 `\` 续行 —— 续行在不同 awk 实现里的处理正是 v1.0.8
  # 那类「老 mawk 静默读不出值」的坑，读不出 ip 就等于悄悄把绑定地址改回 0.0.0.0。
  p_listen=$(awk '/^\[\[server\.listeners\]\]/{f=1;next} /^[[:space:]]*\[/{f=0} f && /^[[:space:]]*ip[[:space:]]*=/{print;exit}' "$CONF" 2>/dev/null \
             | tr -d ' "' | sed 's/^ip=//')
  if [ "$LISTEN_IP_GIVEN" != yes ] && [ -n "$p_listen" ]; then
    LISTEN_IP=$p_listen; INHERITED="$INHERITED / 绑定 $p_listen"
  fi
  p_mode=$(mode_from_conf "$CONF" 2>/dev/null || true)
  case "$p_mode" in secure|secure+classic|classic)
    if [ "$MODE_GIVEN" != yes ]; then MODE=$p_mode; INHERITED="$INHERITED / 模式 $p_mode"; fi ;;
  esac
  p_user=$(conf_first_user "$CONF" 2>/dev/null | cut -f1)
  if [ "$USERNAME_GIVEN" != yes ] && printf '%s' "$p_user" | grep -Eq '^[A-Za-z0-9_-]{1,32}$'; then
    USERNAME=$p_user; INHERITED="$INHERITED / 用户名 $p_user"
  fi
  p_host=$(conf_get "$CONF" general.links public_host 2>/dev/null || true)
  if [ "$PUBLIC_HOST_GIVEN" != yes ] && [ -n "$p_host" ]; then
    PUBLIC_HOST=$p_host; INHERITED="$INHERITED / 客户端地址 $p_host"
  fi
  p_api_on=$(conf_get "$CONF" server.api enabled 2>/dev/null || true)
  p_api=$(conf_get "$CONF" server.api listen 2>/dev/null || true); p_api=${p_api##*:}
  if [ "$API" = yes ] && [ "$API_PORT_GIVEN" != yes ]; then
    if is_num "$p_api"; then
      API_PORT=$p_api; INHERITED="$INHERITED / 控制 API $p_api"
    elif [ "$p_api_on" = false ]; then
      API_PORT=0; INHERITED="$INHERITED / 控制 API 本来就是关的"
    fi
  fi
  # 使用限制也一并沿用：只重跑那一行命令的人不该被悄悄改了限速/配额。
  # 换算必须整除才认（apply-limits.sh 之类可能写过非整 GB / 非整 Mbps 的值），否则宁可用默认值
  # 重问一遍 —— 把 37.5 GB 读成 37 GB 再写回去，等于「读配置把配置读小了」。
  p_c=$(conf_get "$CONF" access.user_max_tcp_conns "$USERNAME" 2>/dev/null || true)
  p_i=$(conf_get "$CONF" access.user_max_unique_ips "$USERNAME" 2>/dev/null || true)
  p_q=$(conf_get "$CONF" access.user_data_quota "$USERNAME" 2>/dev/null || true)
  p_p=$(conf_get "$CONF" access.user_quota_periods "$USERNAME" 2>/dev/null || true)
  p_up=$(conf_get "$CONF" "access.user_rate_limits.$USERNAME" up_bps 2>/dev/null || true)
  p_dn=$(conf_get "$CONF" "access.user_rate_limits.$USERNAME" down_bps 2>/dev/null || true)
  # 命令行给了限制参数 = 明确想要限制：旧配置没开也照开（--no-limits 是另一种明确表态，不走这里）
  any_limits_given=no
  for g in "$MAX_CONNS_GIVEN" "$MAX_IPS_GIVEN" "$QUOTA_GB_GIVEN" \
           "$QUOTA_PERIOD_GIVEN" "$UP_MBPS_GIVEN" "$DOWN_MBPS_GIVEN"; do
    [ "$g" = yes ] && any_limits_given=yes
  done
  li=''
  if [ "$WITH_LIMITS" != "no" ]; then
    if [ -z "$p_c$p_i$p_q$p_p$p_up$p_dn" ]; then
      if [ "$any_limits_given" = yes ]; then
        WITH_LIMITS=yes; LIMITS_FROM_CONF=no
        INHERITED="$INHERITED / 这次按命令行给的参数加上使用限制"
      else
        WITH_LIMITS=no; LIMITS_FROM_CONF=yes
        INHERITED="$INHERITED / 使用限制本来就是没开的"
      fi
    else
      LIMITS_FROM_CONF=yes
      # 每一项都要看「命令行有没有明确给过」：给了就以命令行为准。这一条是回归抓出来的 ——
      # 上一版这里无条件覆盖，于是 `--down-mbps 30` 重跑被旧配置里的 50 顶掉，
      # 人以为改了，写出去的还是老值（比退回默认档更隐蔽）。
      if [ "$MAX_CONNS_GIVEN" != yes ] && is_num "$p_c"; then MAX_CONNS=$p_c; li="$li 并发 $p_c"; fi
      if [ "$MAX_IPS_GIVEN" != yes ]   && is_num "$p_i"; then MAX_IPS=$p_i;  li="$li IP $p_i"; fi
      if [ "$QUOTA_PERIOD_GIVEN" != yes ]; then
        case "$p_p" in daily|weekly|monthly|none) QUOTA_PERIOD=$p_p; li="$li 周期 $p_p" ;; esac
      fi
      if [ "$QUOTA_GB_GIVEN" != yes ]  && is_num "$p_q" && [ $(( p_q % 1073741824 )) = 0 ]; then
        QUOTA_GB=$(( p_q / 1073741824 )); li="$li 配额 ${QUOTA_GB}GB"
      fi
      if [ "$DOWN_MBPS_GIVEN" != yes ] && is_num "$p_dn" && [ $(( p_dn % 1000000 )) = 0 ]; then
        DOWN_MBPS=$(( p_dn / 1000000 )); li="$li 下行 ${DOWN_MBPS}Mbps"
      fi
      if [ "$UP_MBPS_GIVEN" != yes ]   && is_num "$p_up" && [ $(( p_up % 1000000 )) = 0 ]; then
        UP_MBPS=$(( p_up / 1000000 )); li="$li 上行 ${UP_MBPS}Mbps"
      fi
      [ -n "$li" ] && INHERITED="$INHERITED / 限制${li}"
    fi
  fi
  [ -n "$INHERITED" ] && ok "重新配置，沿用现有配置的：${INHERITED# / }（想改就在命令里带上对应参数）"
fi

log '引导设置（直接回车用中括号里的默认值；输 ? 看这一项说明，输 q 放弃退出）'
gsec '监听与模式'
ask PORT       '监听端口'            "$PORT"     '^[0-9]{1,5}$'              "$H_PORT"
# 第 4 个参数是「校验正则」、第 5 个才是说明：没有正则的项必须显式传 ''，
# 否则说明文字会被当成正则，任何输入都判不合法（第一版就在这里踩了 LISTEN_IP/PUBLIC_HOST）
ask LISTEN_IP  '绑定地址'            "$LISTEN_IP"  ''                         "$H_LISTEN"
ask MODE       '模式 secure | secure+classic | classic' "$MODE" '^(secure|secure\+classic|classic)$' "$H_MODE"

gsec '接入凭据'
ask USERNAME   '用户名（仅用于管理）' "$USERNAME" '^[A-Za-z0-9_-]{1,32}$'     "$H_USER"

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
  # 这是正常情况，不该用「警告」的颜色吓人；但必须显眼 —— 它是「你的链接没变」的唯一凭据
  ok   '检测到已有配置，本次沿用其中的 secret：改端口/限速不会让已接入的客户端失效'
  note '要换新的用 --new-secret，或直接 --secret <32位十六进制>'
fi
if [ "$NEW_SECRET" = yes ] && [ -n "$OLD_SECRET" ]; then
  warn '按 --new-secret 生成新 secret：所有已接入客户端的链接都会失效，需要重新导入'
fi
if [ "$SECRET" = "auto" ]; then
  yn  ASK_SECRET '自己输入 secret？（选 no 则随机生成）' no "$H_SECRET"
  if [ "${ASK_SECRET:-no}" = "yes" ]; then
    ask SECRET '32 位十六进制 secret' '' '^[0-9a-f]{32}$' "$H_HEX"
  fi
fi
[ "$SECRET" = "auto" ] && SECRET=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')

gsec '客户端地址'
# 取值顺序：命令行 --public-host > 旧配置里沿用的（上面 INHERITED 那段已经做过）> 探测 > 问。
# 探测这一步是 v1.0.10 重写的：以前只取 `ip route get` 的 src（=出口网卡地址），网卡上只有
# 内网 IP 的云主机就会把 10.x 当接入地址写出去，链接天生连不上，而 --yes 连问都不问。
NIC_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
if [ "$PUBLIC_HOST" = "auto" ]; then
  probe_public_ip
  if [ -n "$PUB_IP" ]; then
    PUBLIC_HOST=$PUB_IP
    note "探测到公网地址 $PUBLIC_HOST（$PUB_IP_WHY）"
    if [ -n "$NIC_IP" ] && is_private_addr "$NIC_IP"; then
      note "网卡上是内网地址 $NIC_IP（云主机 NAT 后常见），它不能当接入地址，已改用回显服务探到的公网地址"
    fi
  elif [ -n "$NIC_IP" ] && ! is_private_addr "$NIC_IP"; then
    PUBLIC_HOST=$NIC_IP          # 网卡上直接就是公网 IP（不少境外 VPS 如此），不必依赖外部服务
    note "用网卡上的公网地址 $PUBLIC_HOST"
  elif [ "$YES" = yes ]; then
    die "探不到这台机器的公网地址（回显服务不可达，网卡上只有内网地址${NIC_IP:+ $NIC_IP}）。接入链接里的地址必须是客户端真能连到的地址，不敢拿内网地址糊弄过去。重跑并显式指定：--public-host <公网 IP 或域名>；完全不想探测就 --public-host none；装好后用 mtp doctor 也能复查"
  else
    warn "这台机器探测不到公网地址（回显服务不可达，网卡上只有内网地址${NIC_IP:+ $NIC_IP}）"
    note '接入链接里的地址必须是客户端真能连到的：填内网地址 = 装完连不上，所以这一项不能空着'
    PUBLIC_HOST=''; tries=0
    while :; do
      ask PUBLIC_HOST '客户端要连的地址（公网 IP 或域名，不能留空）' '' '' "$H_HOST"
      [ -n "$PUBLIC_HOST" ] && break
      tries=$((tries+1))
      # 非交互（stdin 是管道且已结束）时 ask 会立刻拿默认值返回，这里不拦就是死循环：
      # 空回车两次仍没值就明确报错退出，并告诉人补救参数
      [ "$tries" -lt 2 ] || die '必须给出客户端能连到的地址：重跑并带 --public-host <公网 IP 或域名>（纯内网自用可 --public-host none）'
      warn '这一项不能留空'
    done
  fi
fi
# --public-host none：明确「别探测、就按本机回环填」。给纯内网机器与离线环境用，
# 否则那台机器上每次都要白等十几个 curl 超时（回显服务全不可达时最坏要等近一分钟）。
if [ "$PUBLIC_HOST" = none ]; then
  PUBLIC_HOST=127.0.0.1
  note '按要求跳过公网地址探测，接入地址填 127.0.0.1（只有自己登上这台机器才连得上，纯内网自用才行）'
fi
# 内网地址不当错误拦掉：有人确实只给同一内网的客户端用。但必须说明白后果。
if looks_like_ipv4 "$PUBLIC_HOST" && is_private_addr "$PUBLIC_HOST"; then
  warn "客户端地址 $PUBLIC_HOST 是内网/回环地址：只有能路由到这台机器内网的那个范围里的客户端连得上"
  note '云主机上一般应该填公网 IP 或域名；想改就重跑安装命令带 --public-host <地址>'
fi
# 这一问始终问（重新配置时默认值就是上面沿用到的旧地址）：以前只在 auto 时问，
# 于是重配置的人根本没法在屏幕上改这一项
ask PUBLIC_HOST '客户端要连的地址（IP 或域名）' "$PUBLIC_HOST" '' "$H_HOST"

gsec '使用限制'
# 旧配置没开限制时（沿用成 no）也照问一句，默认值就是 no：不然「这次开始加限制」的人
# 只能去背命令行参数。反过来 --no-limits 是明确表达过的意思，不再追问。
if [ "$WITH_LIMITS" != "no" ] || [ "$LIMITS_FROM_CONF" = yes ]; then
  yn WITH_LIMITS '加使用限制（并发/来源 IP/流量配额/限速）？' "$WITH_LIMITS" "$H_LIMITS"
fi
if [ "$WITH_LIMITS" = "yes" ]; then
  ask MAX_CONNS    '单用户最大并发 TCP 连接数'        "$MAX_CONNS"  '^[0-9]{1,4}$' "$H_CONNS"
  ask MAX_IPS      '同一 secret 允许的不同来源 IP 数' "$MAX_IPS"    '^[0-9]{1,4}$' "$H_IPS"
  ask QUOTA_GB     '每周期流量配额（GB，0=不限）'      "$QUOTA_GB"  '^[0-9]{1,6}$' "$H_QUOTA"
  ask QUOTA_PERIOD '配额重置周期 daily|weekly|monthly|none' "$QUOTA_PERIOD" '^(daily|weekly|monthly|none)$' "$H_PERIOD"
  ask DOWN_MBPS    '下行限速 Mbps（0=不限）'           "$DOWN_MBPS" '^[0-9]{1,5}$' "$H_DOWN"
  ask UP_MBPS      '上行限速 Mbps（0=不限）'           "$UP_MBPS"   '^[0-9]{1,5}$' "$H_UP"
fi

gsec '控制与自启'
# 正则以前是 {2,5}：屏幕上写着「0=不启用」，可交互时真填 0 会被当成非法值重问 —— 只能靠
# 命令行 --api-port 0 绕过去。放宽到 1 位，让提示语和校验一致
ask API_PORT '控制 API 端口（仅绑 127.0.0.1，0=不启用）' "$API_PORT" '^[0-9]{1,5}$' "$H_API"
if [ "$USE_SYSTEMD" = "yes" ]; then yn USE_SYSTEMD '安装 systemd 服务并开机自启？' yes "$H_SYSTEMD"; fi

# 提问全部收完，再做一遍范围校验：确认那一步按 b 回头改某一项后也会重跑这里
validate_settings() {
  printf '%s' "$PORT" | grep -Eq '^[0-9]+$' || die "端口要是数字: $PORT"
  [ "$PORT" -ge 1 ] && [ "$PORT" -le 65534 ] || die "端口范围 1-65534"
  [ "$API_PORT" = "0" ] && API=no
  if [ "$API" = yes ]; then
    [ "$API_PORT" -le 65534 ] || die "控制 API 端口 $API_PORT 超出范围（1-65534），或填 0 关掉它"
  fi
  case "$MODE" in secure|secure+classic|classic) : ;; *) die "模式不合法: $MODE" ;; esac
  case "$QUOTA_PERIOD" in daily|weekly|monthly|none) : ;; *) die "配额周期不合法: $QUOTA_PERIOD" ;; esac
}
validate_settings

# ------------------------------------------------------------- 端口占用预检 --
# 不要等启动失败才发现端口被占。但要区分"别人占着"和"我们自己占着"：
# 重复运行本脚本给同一实例改配置时，端口正是自家服务在听，此时应当放行
log '端口占用检查'
PORT_ST=0; port_listening "$PORT"; PORT_ST=$?
if [ "$PORT_ST" = 0 ]; then
  OWN=no
  if [ "$USE_SYSTEMD" = "yes" ] && port_owner_is_self "$PORT"; then OWN=yes; fi
  if [ "$OWN" = "yes" ]; then
    ok "$PORT 由本服务（pid $(systemctl show "$SERVICE" -p MainPID --value 2>/dev/null)）自己在听 → 视为重新配置，稍后会先 stop 再 start"
    STOP_FIRST=yes
  else
    if cmd_have ss; then ss -Htlnp "( sport = :$PORT )" 2>/dev/null | head -2; fi
    bad "$PORT 已被其它进程占用"
    die "换一个端口（--port 9443，或交互时重填）；也可以先停掉上面那个占用者"
  fi
elif [ "$PORT_ST" = 3 ]; then
  warn "本机没有 ss/netstat，跳过端口占用预检；真被占用的话启动阶段会报出来"
else
  ok "$PORT 空闲"
fi

# WITH_LIMITS 恒为非空（yes/no），所以不能用 ${WITH_LIMITS:+...} —— 那样无论选没选限制
# 都会把明细拼上去，摘要会显示成"no（并发 8 / IP 3 ...）"这种自相矛盾的话
print_plan() {  # 摘要：确认那一步按 b 改完某一项后要重打一遍，所以做成函数而不是流水账
  local api_note
  if [ "$WITH_LIMITS" = "yes" ]; then
    LIMITS_NOTE="yes（并发 $MAX_CONNS / IP $MAX_IPS / 配额 $QUOTA_GB GB 每 $QUOTA_PERIOD / 限速 ${DOWN_MBPS}↓ ${UP_MBPS}↑ Mbps）"
  else
    LIMITS_NOTE="no"
  fi
  # API 关掉时别写成「no (127.0.0.1:0)」：那看着像真有个 0 号端口，其实是什么都没监听
  if [ "$API" = yes ]; then api_note="yes (127.0.0.1:$API_PORT)"; else api_note="no（不监听任何端口）"; fi
  log '将写入的配置'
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
  控制 API   $api_note
  systemd    $USE_SYSTEMD"
  printf '%s\n' "$CATALOG"
  [ "$YES" = yes ] && return 0
  printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
  note 'yes = 按上面的写入 · no = 放弃（一个文件都不改） · b = 回头只改其中一项'
}

edit_one() {  # 摘要按 b：只回头改某一项。改完回到摘要重新确认，其余值原样不动
  local ch
  printf '  %s\n' "$RULE"
  printf '   1) 监听端口     %s\n' "$PORT"
  printf '   2) 绑定地址     %s\n' "$LISTEN_IP"
  printf '   3) 模式         %s\n' "$MODE"
  printf '   4) 用户名       %s\n' "$USERNAME"
  printf '   5) secret       %s\n' "$SECRET"
  printf '   6) 客户端地址   %s\n' "$PUBLIC_HOST"
  if [ "$WITH_LIMITS" = "yes" ]; then
    printf '   7) 最大并发     %s\n' "$MAX_CONNS"
    printf '   8) 来源 IP 数   %s\n' "$MAX_IPS"
    printf '   9) 配额 GB      %s\n' "$QUOTA_GB"
    printf '  10) 配额周期     %s\n' "$QUOTA_PERIOD"
    printf '  11) 下行限速     %s\n' "$DOWN_MBPS"
    printf '  12) 上行限速     %s\n' "$UP_MBPS"
  fi
  printf '  13) 控制 API     %s（0 = 关掉）\n' "$API_PORT"
  printf '  14) systemd     %s\n' "$USE_SYSTEMD"
  printf '要改哪一项（回车或 q = 不改，回到摘要）: '
  ch=''; IFS= read -r ch || { echo; return 0; }
  case "${ch:-}" in
    ''|q|Q) return 0 ;;
    1) ask PORT '监听端口' "$PORT" '^[0-9]{1,5}$' "$H_PORT" ;;
    2) ask LISTEN_IP '绑定地址' "$LISTEN_IP" '' "$H_LISTEN" ;;
    3) ask MODE '模式 secure | secure+classic | classic' "$MODE" '^(secure|secure\+classic|classic)$' "$H_MODE" ;;
    4) ask USERNAME '用户名（仅用于管理）' "$USERNAME" '^[A-Za-z0-9_-]{1,32}$' "$H_USER" ;;
    5) edit_secret ;;
    6) ask PUBLIC_HOST '客户端要连的地址（IP 或域名）' "$PUBLIC_HOST" '' "$H_HOST" ;;
    7)  [ "$WITH_LIMITS" = yes ] && ask MAX_CONNS '单用户最大并发 TCP 连接数' "$MAX_CONNS" '^[0-9]{1,4}$' "$H_CONNS" ;;
    8)  [ "$WITH_LIMITS" = yes ] && ask MAX_IPS '同一 secret 允许的不同来源 IP 数' "$MAX_IPS" '^[0-9]{1,4}$' "$H_IPS" ;;
    9)  [ "$WITH_LIMITS" = yes ] && ask QUOTA_GB '每周期流量配额（GB，0=不限）' "$QUOTA_GB" '^[0-9]{1,6}$' "$H_QUOTA" ;;
    10) [ "$WITH_LIMITS" = yes ] && ask QUOTA_PERIOD '配额重置周期 daily|weekly|monthly|none' "$QUOTA_PERIOD" '^(daily|weekly|monthly|none)$' "$H_PERIOD" ;;
    11) [ "$WITH_LIMITS" = yes ] && ask DOWN_MBPS '下行限速 Mbps（0=不限）' "$DOWN_MBPS" '^[0-9]{1,5}$' "$H_DOWN" ;;
    12) [ "$WITH_LIMITS" = yes ] && ask UP_MBPS '上行限速 Mbps（0=不限）' "$UP_MBPS" '^[0-9]{1,5}$' "$H_UP" ;;
    13) ask API_PORT '控制 API 端口（仅绑 127.0.0.1，0=不启用）' "$API_PORT" '^[0-9]{1,5}$' "$H_API" ;;
    14) yn USE_SYSTEMD '安装 systemd 服务并开机自启？' "$USE_SYSTEMD" "$H_SYSTEMD" ;;
    *)  warn '没有这一项编号'; return 0 ;;
  esac
  validate_settings
}

edit_secret() {  # 摘要里改 secret：这一步必须把后果说清楚（换值 = 旧链接全作废）
  note 'no = 保持现在这把（已接入的客户端不受影响）'
  note 'yes = 换新的（下方打印的旧链接立刻作废，客户端要重新导入）'
  yn NEW_SECRET '换成新 secret？' no
  [ "$NEW_SECRET" = yes ] || return 0
  yn ASK_SECRET '手工输入 secret？（选 no 则随机生成）' no "$H_SECRET"
  if [ "${ASK_SECRET:-no}" = "yes" ]; then
    ask SECRET '32 位十六进制 secret' '' '^[0-9a-f]{32}$' "$H_HEX"
  else
    SECRET=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
    ok "已随机生成新 secret：$SECRET"
  fi
}

confirm_plan() {
  local in
  while :; do
    printf '确认执行？ [yes]: '
    in=''; IFS= read -r in || { echo; in=yes; }        # EOF：非交互进不到这儿，兜底按默认 yes
    case "$in" in
      ''|y|Y|yes|YES) return 0 ;;
      n|N|no|NO) echo '已取消，未改动系统'; exit 0 ;;
      b|B) edit_one; print_plan; continue ;;
      *) warn '回答 yes / no / b（b = 回头只改其中一项）' ;;
    esac
  done
}

print_plan
if [ "$YES" != "yes" ]; then confirm_plan; fi
[ "$DRY" = "yes" ] && { log "dry-run：到此为止，不写盘"; exit 0; }

# ---------------------------------------------------- middle-end 可达性 --
log '探测 Telegram middle-end（8888）'
ME=true
for h in 149.154.175.100 149.154.167.91 149.154.171.5 149.154.175.50; do
  if timeout 6 bash -c "echo > /dev/tcp/$h/8888" 2>/dev/null; then ok "$h:8888 可达"; break; fi
  note "$h:8888 不通"; ME=false
done
[ "$ME" = "false" ] && note '全部不通 → 用 Direct 直连 DC（8888 常被机房过滤，属正常）'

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
note "服务用户 $RUN_USER (uid $(id -u "$RUN_USER"))，数据目录 $DATA_DIR"

# ---------------------------------------------------------------- 写配置 --
log '写配置'
# 从决定改配置这一刻起，任何失败都要把配置还原成原来的样子：此时服务还没被重启，
# 进程仍在跑旧配置，若留下新配置，下次重启就会用上一份没验证过的。
# 所以这两个helper要在备份之后就定义好，后面每一步（含写权限、装二进制、起服务）都用它。
restore_prestart() {
  if [ -n "$BAK" ]; then
    cp -a "$BAK" "$CONF"
    note "已恢复原配置文件（服务未被重启，仍在跑原来的二进制和配置）"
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
  note "已有配置，备份到 $BAK"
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
ok "配置 $CONF（$CONF_MODE $CONF_OWN，$READABLE）"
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
  ok "二进制未变化，跳过安装（SHA256 $NEW_SHA）"
else
  # 先写临时名再 rename：直接覆写正在运行的可执行文件会 ETXTBSY
  install -m 0755 "$BIN_SRC" "$BIN.new" || fail_prestart "写入 $BIN.new 失败（目录不可写？磁盘满？）"
  mv -f "$BIN.new" "$BIN" || fail_prestart "移动到 $BIN 失败"
  [ -x "$BIN" ] || fail_prestart "$BIN 不存在或不可执行"
  ok "已安装 $BIN（SHA256 $NEW_SHA）"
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
    note "端口 $PORT 是低位端口，已为服务加 CAP_NET_BIND_SERVICE"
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
  ok "单元 $UNIT 已就绪并设为开机自启"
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
  ok "监听正常（等 ${i}s）"
fi
# ---------------------------------------------------------------- 验证 --
log '验证'
if command -v openssl >/dev/null 2>&1; then
  # 反向验证：真做不出 TLS 握手才说明 tls = false 真的生效了（无 TLS，也无 fake TLS 外观）
  if printf 'Q' | timeout 8 openssl s_client -connect 127.0.0.1:$PORT >/tmp/$SERVICE-tls.log 2>&1; then
    warn "TLS 握手竟然成功，说明 tls 没关掉，检查 $CONF 的 [general.modes]"
  else
    ok '该端口上做不出 TLS 握手（符合无 TLS 要求）'
  fi
else
  note '提示：没有 openssl，跳过 TLS 反验（apt install openssl）'
fi
if [ "$API" = "yes" ]; then
  HJ=$(curl -s --max-time 5 "http://127.0.0.1:$API_PORT/v1/health" || true)
  HS=$(health_summary "$HJ")
  case "$HS" in
    ok:true*) ok "控制 API 健康检查 $HS" ;;
    取不到*)  warn "控制 API 健康检查 $HS" ;;
    *)        warn "控制 API 健康检查 $HS" ;;
  esac
fi

install_helper

log '接入信息（直接从写好的配置里读出来的，不是脚本里的变量）'
show_info
# 这一段刻意不用 端口/服务器/secret 作为行首标签（回归里「接入信息必须正好四行」是按
# ^  (链接地址|服务器|端口|secret) 计数的，摘要里再冒出同样的行首就会把四行判成六行）。
printf '\n  %s%s%s\n' "$C_D" "$RULE" "$C_0"
printf '  模式：  %s（tls 恒为 false：既不做真 TLS，也不做 fake TLS 外观）\n' "$MODE"
printf '  监听：  %s/tcp —— 云主机要在安全组放行同一个端口（本机没有 ufw/firewalld/iptables）\n' "$PORT"
printf '  网页版：把上面的 tg://proxy 换成 https://t.me/proxy?\n'
printf '  %s%s%s\n\n' "$C_D" "$RULE" "$C_0"
printf '  日常就用这台机器上的 mtp：\n'
cat <<EOF
    mtp status            运行状态 + 接入信息
    mtp link              只看接入信息这四行
    mtp doctor            只读自检：地址是不是内网、API 有没有外露、到 Telegram 通不通
    mtp port 9443         改端口（secret 不变）
    mtp secret            换 secret（旧链接作废）
    mtp logs / mtp restart / mtp stop / mtp start
    mtp uninstall         卸载（默认全删，交互会问你一句）
EOF
printf '\n'
printf '  %s%s%s\n' "$C_D" "$RULE" "$C_0"
printf '  改限速/配额/模式：重跑那一行安装命令并带对应参数（secret 会自动沿用）\n'
printf '  手工兜底（万一 mtp 被删了）：\n'
printf '    日志   journalctl -u %s -f\n' "$SERVICE"
if [ "$API" = yes ]; then
  printf '    健康   curl -s http://127.0.0.1:%s/v1/health\n' "$API_PORT"
else
  printf '    健康   本次没启用控制 API（想开就重跑安装命令带 --api-port 9091）\n'
fi
printf '    卸载   systemctl disable --now %s && rm %s && systemctl daemon-reload\n' "$SERVICE" "$UNIT"
