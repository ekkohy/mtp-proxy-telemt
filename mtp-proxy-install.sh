#!/usr/bin/env bash
# 一行安装引导器（专为 curl ... | sudo bash 设计）：
#
#   curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh | sudo bash
#
# 想改端口/限速，把参数从 -s -- 后面传进去（下面这些都可以任意组合，装完再改也行）：
#
#   curl -fsSL https://github.com/ekkohy/mtp-proxy-telemt/releases/latest/download/mtp-proxy-install.sh \
#     | sudo bash -s -- --port 20123 --down-mbps 30 --max-ips 5
#
# 有终端时它会先弹一个管理菜单：1 安装/重新配置、2 卸载、3 改端口、4 改 secret、5 看接入信息、
# 6 自检（只读体检：地址是不是内网、控制 API 有没有外露、这台机器到 Telegram 通不通）。
# 装完系统里多一个快捷命令，日常不用记路径也不用翻配置文件：
#
#   mtp status            运行状态（含监听、健康检查、接入信息）
#   mtp link              只看接入信息四行：链接地址 / 服务器 / 端口 / secret
#   mtp doctor            只读自检：地址是否内网 / API 是否外露 / 到 Telegram 的出站
#   mtp port 9443         改端口（secret 不变）        mtp secret   换 secret
#   mtp logs / mtp start / mtp stop / mtp restart      mtp uninstall [--purge]
#
# 批量场景不想弹菜单，就带 --yes（其余参数照常）：
#
#   curl -fsSL .../mtp-proxy-install.sh | sudo bash -s -- --yes --port 20123
#
# 想装指定版本（不跟 latest）：
#
#   curl -fsSL .../releases/latest/download/mtp-proxy-install.sh | sudo env TELEMT_TAG=v1.0.2 bash
#   （sudo 直接接 VAR=值 有时会被 env_reset 拦掉，用 sudo env 最稳）
#
# 它只做三件事：把 28MB 单文件安装器下到临时目录 → 用同一个 Release 的 SHA256SUMS.txt 校验
# → 把标准输入接回终端后交给安装器。为什么要有这一层：直接 curl|bash 那 28MB 就没法校验，
# 而"先下载再手动校验再执行"又变成三步。这一层把校验内置进一行命令里。
#
# 校验的实际含义要看清：它挡的是下载截断、CDN 返回半截文件、资产与清单不一致；
# 挡不住能同时替换 .sh 和 SHA256SUMS.txt 的攻击者（那种情况下传输层的 TLS 才是唯一凭据）。
# 要更强的保证，把安装器打印的 SHA256 与 Release 页面上显示的那个对照一次。
set -euo pipefail

REPO=${TELEMT_REPO:-ekkohy/mtp-proxy-telemt}
BASE=${TELEMT_BASE:-https://github.com/$REPO/releases}   # 内网镜像/离线场景可整体换成 file:/// 或 http://内网/
TAG=${TELEMT_TAG:-latest}
ASSET=${TELEMT_ASSET:-}
# 资产名统一带 mtp-proxy- 前缀。改名之前的 Release（v1.0.0/v1.0.1）里是无前缀的旧名，
# 而这里默认取 latest —— 留一个旧名候选，让"钉住旧 tag"（TELEMT_TAG=v1.0.0）也能装。
ASSET_CANDIDATES=${TELEMT_ASSET_CANDIDATES:-'mtp-proxy-install-bundled.sh install-telemt-bundled.sh'}
SUMS=SHA256SUMS.txt

# --help 不该为了看说明先下载 28MB，直接短路
for _a in "$@"; do
  case "$_a" in
    --help|-h)
      echo '本脚本是一行安装引导器：下载单文件安装器、校验 SHA256，然后交给它。'
      echo '全部安装参数见 README 的「安装器的全部选项」；想看来自主安装器的完整 --help，'
      echo '可以先只下载它：curl -fsSL <发布地址>/mtp-proxy-install-bundled.sh -o i.sh && bash i.sh --help'
      echo '常用：--port <端口> --api-port <端口|0> --mode secure|secure+classic|classic'
      echo '      --public-host <地址> --down-mbps N --up-mbps N --max-conns N --max-ips N'
      echo '      --quota-gb N --quota-period monthly|weekly|daily|none --no-limits --new-secret'
      echo '      --yes 非交互（不弹菜单）   --dry-run 只看摘要不落盘'
      echo '动作参数（不给就是安装；给了就不弹菜单）：--uninstall --change-port <端口> --rotate-secret --show-info'
      echo '卸载：默认全删（单元/二进制/配置/数据/账号/命令），只拆服务保留配置与数据用 --keep-data'
      echo '装完的日常快捷命令：mtp status｜mtp link｜mtp doctor｜mtp port <端口>｜mtp secret｜mtp logs｜mtp uninstall'
      exit 0 ;;
  esac
done

# 颜色同样只在终端里给（引导器被管道执行时 stdout 是管道，日志里不该有转义码）。
# 进度条走的是 stderr：curl|bash 时 stderr 仍是终端，所以下载 28MB 期间看得见动静 ——
# 以前用 curl -s 全程静默，网络慢的机器上像卡死了一样。
if [ -t 1 ]; then C_G=$'\033[1;36m'; C_R=$'\033[1;31m'; C_D=$'\033[0;90m'; C_0=$'\033[0m'
else C_G=; C_R=; C_D=; C_0=; fi
note() { printf '\n%s==> %s%s\n' "$C_G" "$*" "$C_0"; }
tip()  { printf '  %s%s%s %s\n' "$C_D" '*' "$C_0" "$*"; }
die()  { printf '%s错误：%s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die '需要 root。这样用：curl -fsSL <地址> | sudo bash'
[ -f "$0" ] || note '以管道方式运行（脚本自身不作为文件存在），参数请写在 bash -s -- 之后'

case $(uname -m) in
  x86_64) : ;;
  *) die "$(uname -m) 上没有对应的发布产物；发布的二进制只针对 x86_64，其他架构请按 docs/BUILD-NOTES.md 自行编译" ;;
esac

fetch() { # fetch <url> <落盘路径> [quiet]
  # 第二/三个参数决定进度可见性：28MB 那个资产在终端下给出进度条，校验清单太小、
  # 以及 stderr 不是终端（CI、留档）时保持安静。
  # 判据用 -t 2 而不是 -t 1：`curl … | sudo bash` 时 stdout 是管道、stderr 仍是终端，
  # 用 -t 1 会把进度条也一起关掉，等于白改。
  if command -v curl >/dev/null 2>&1; then
    if [ -z "${3:-}" ] && [ -t 2 ]; then
      curl -fSL --progress-bar --retry 3 --retry-delay 2 --connect-timeout 15 -o "$2" "$1"
    else
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$2" "$1"
    fi
  elif command -v wget >/dev/null 2>&1; then
    # wget 的 --show-progress 要 1.16+，老版本传这个参数会直接用法错误 —— 先探一次
    if [ -z "${3:-}" ] && [ -t 2 ]; then
      _wp=$(wget --help 2>&1 | grep -c -- '--show-progress' || true)
      if [ "${_wp:-0}" != 0 ]; then
        wget -q --show-progress -O "$2" "$1"; return
      fi
    fi
    wget -q -O "$2" "$1"
  else
    die '这台机器上既没有 curl 也没有 wget，无法自动下载'
  fi
}

url() { # url <资产名> —— GitHub 这两条路径不通用，别当成一条
  #   latest  ：releases/latest/download/<资产>
  #   具体 tag：releases/download/<tag>/<资产>
  # 之前一律拼成 latest 那种，TELEMT_TAG 钉版本其实一直 404（实测两种形式各返回 200/404）。
  if [ "$TAG" = latest ]; then
    printf '%s/latest/download/%s' "$BASE" "$1"
  else
    printf '%s/download/%s/%s' "$BASE" "$TAG" "$1"
  fi
}

# 临时目录：优先 /tmp，放不下 28MB 就换 /var/tmp（有些机器 /tmp 是小的 tmpfs）
if [ -n "${TELEMT_DIR:-}" ]; then
  DL=$TELEMT_DIR; KEEP=yes
else
  TMPBASE=/tmp
  free_kb=$(df -kP /tmp 2>/dev/null | awk 'NR==2{print $4}')
  [ -n "$free_kb" ] && [ "$free_kb" -lt 70000 ] && TMPBASE=/var/tmp
  DL=$(mktemp -d "$TMPBASE/telemt-bootstrap.XXXXXX") || die '创建临时目录失败'
  KEEP=no
fi
cleanup() { [ "$KEEP" = no ] && rm -rf "$DL" || true; }
trap cleanup EXIT
mkdir -p "$DL"

# 候选按顺序试：新名优先，旧名兜底；显式给了 TELEMT_ASSET 就只试那一个
note "下载单文件安装器（约 28MB，内含静态编译的 telemt）"
if [ -n "$ASSET" ]; then ASSET_CANDIDATES=$ASSET; fi
picked=''
tried=''
for cand in $ASSET_CANDIDATES; do
  tried="$tried $(url "$cand")"
  if fetch "$(url "$cand")" "$DL/$cand"; then picked=$cand; break; fi
  echo "    取不到 $cand，换下一个候选" >&2
done
if [ -z "$picked" ]; then
  printf '这些地址都取不到:%s\n' "$tried" >&2
  die '确认仓库有该 tag 的 Release（TELEMT_TAG 默认 latest），或用 TELEMT_ASSET 指定资产名'
fi
ASSET=$picked
tip "本次使用的资产：$ASSET（$(stat -c%s "$DL/$ASSET") 字节）"
fetch "$(url "$SUMS")" "$DL/$SUMS" quiet \
  || die "下载校验清单失败：$(url "$SUMS")。宁可不装，也不跑一个没校验过的 28MB 脚本"

want=$(awk -v f="$ASSET" '$2 == f || $2 == "./" f { print $1; exit }' "$DL/$SUMS")
[ -n "$want" ] || die "$SUMS 里没有 $ASSET 的条目（资产与清单不一致，先修仓库再装）"
have=$(sha256sum "$DL/$ASSET" | awk '{print $1}')
if [ "$want" != "$have" ]; then
  printf 'SHA256 不匹配\n  清单期望 %s\n  实际得到 %s\n' "$want" "$have" >&2
  die '多半是下载不完整（28MB 中断）或 Release 里的资产与清单对不上。重跑一次；反复如此就到 Release 页面人工对照'
fi
note "SHA256 校验通过：$have"
tip "文件大小 $(stat -c%s "$DL/$ASSET") 字节，暂存于 $DL"

note '交给安装器（下面就是安装器自己的输出与提问）'
# 关键一步：curl|bash 时标准输入是管道，安装器提问会直接读到 EOF。只要终端还在，
# 就把安装器的 stdin 接回 /dev/tty，引导式提问照常可用；真没终端才退回全自动默认值。
# 取返回码要写 `|| rc=$?`：本脚本开了 set -e，直接 `bash ...; rc=$?` 会在安装器非零退出时
# 先被 set -e 打死，永远走不到赋值那一行。
rc=0
if [ -e /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
  bash "$DL/$ASSET" "$@" </dev/tty || rc=$?
else
  tip '检测不到终端（无 /dev/tty），改用 --yes：全部取默认值 + 你显式给出的参数'
  bash "$DL/$ASSET" --yes "$@" || rc=$?
fi
cleanup
trap - EXIT
exit "$rc"
