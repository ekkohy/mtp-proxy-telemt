#!/usr/bin/env bash
# 把静态二进制塞进 install-telemt.sh，产出一个可以直接 scp 到 VPS 的单文件安装器。
# 用法： bash pack-install.sh [源脚本] [二进制] [输出]
set -uo pipefail

SRC=${1:-install-telemt.sh}
BIN=${2:-telemt-3.5.17-x86_64-linux-musl-static}
OUT=${3:-mtp-proxy-install-bundled.sh}

[ -f "$SRC" ] || { echo "找不到源脚本: $SRC" >&2; exit 1; }
[ -f "$BIN" ] || { echo "找不到二进制: $BIN" >&2; exit 1; }
command -v base64 >/dev/null || { echo "需要 base64（coreutils）" >&2; exit 1; }

# 必须锚定整行判重：源脚本里本来就有含这个字符串的 grep/awk 语句，
# 不加锚点会把未打包的源脚本误判成"已打包"
if grep -q '^# __TELEMT_PAYLOAD_BEGIN__$' "$SRC"; then
  echo "$SRC 已经带负载了，请用它打包前的源脚本" >&2
  exit 1
fi
if grep -q '^# __TELEMT_BODY_END__$' "$SRC"; then
  echo "$SRC 已经带正文结束标记了，请用它打包前的源脚本" >&2
  exit 1
fi

bash -n "$SRC" || { echo '源脚本语法有问题，先修它' >&2; exit 1; }
SRC_SHA=$(sha256sum "$SRC" | cut -d' ' -f1)
BIN_SHA=$(sha256sum "$BIN" | cut -d' ' -f1)

cp "$SRC" "$OUT"
{
  # 正文结束标记：安装器留底时读到这一行就停，机器上留的那份于是与仓库里这份逐字节相同。
  # 标记之后才是 `exit 0` 与 base64 负载 —— 那些是打包产物才该有的东西，不该混进留底
  echo '# __TELEMT_BODY_END__'
  echo ''
  echo '# ========================================================================'
  echo '# 单文件模式：脚本正文到此结束，下面 base64 负载之前先 exit 0，'
  echo '# 正常执行永远不会走到负载；负载行全部带 "# " 前缀，纯注释，语法检查也不炸。'
  echo '# ========================================================================'
  echo 'exit 0'
  echo ''
  echo '# __TELEMT_PAYLOAD_BEGIN__'
} >> "$OUT"

base64 -w 76 "$BIN" | sed 's/^/# /' >> "$OUT" || { rm -f "$OUT"; echo 'base64 失败' >&2; exit 1; }
echo '' >> "$OUT"
echo '# __TELEMT_PAYLOAD_END__' >> "$OUT"
chmod 0755 "$OUT"

# 校验一：打包后仍能通过语法检查（负载是注释，所以整文件可查）
bash -n "$OUT" || { rm -f "$OUT"; echo '打包后 bash -n 失败，已删除产物' >&2; exit 1; }

# 校验二：从产物里把负载解出来，SHA 必须和原二进制一致；否则装上去就是坏文件
TMP=$(mktemp)
awk '/^# __TELEMT_PAYLOAD_BEGIN__$/{f=1;next} /^# __TELEMT_PAYLOAD_END__$/{exit} f{sub(/^# /,"");print}' "$OUT" \
  | base64 -d > "$TMP"
OUT_BIN_SHA=$(sha256sum "$TMP" | cut -d' ' -f1)
rm -f "$TMP"
if [ "$OUT_BIN_SHA" != "$BIN_SHA" ]; then
  rm -f "$OUT"
  echo "负载校验不一致（$OUT_BIN_SHA != $BIN_SHA），已删除产物" >&2
  exit 1
fi

# 校验三：正文必须与源脚本逐字节一致。打包是 `cp 源脚本 产物` 再追加，
# 所以产物前 stat(SRC) 个字节就该等于源脚本；cmp -n 直接按字节比，不用 awk 猜边界
SRC_BYTES=$(stat -Lc '%s' "$SRC")
cmp -n "$SRC_BYTES" "$SRC" "$OUT" || { echo '注意：产物正文与源脚本不一致，检查打包逻辑' >&2; rm -f "$OUT"; exit 1; }
echo '正文逐字节一致'

# 校验四：安装器留底用的就是这条 awk（读到正文结束标记就停）。在打包机上先按同样的切法切一次，
# 结果必须与源脚本逐字节相同 —— 这样"装完机器上那份的哈希 == 仓库里那份"是机器保证，不靠人记
TMP2=$(mktemp)
awk '/^# __TELEMT_(BODY_END|PAYLOAD_BEGIN)__$/{ exit } { print }' "$OUT" > "$TMP2"
if ! cmp -s "$TMP2" "$SRC"; then
  rm -f "$TMP2" "$OUT"
  echo '留底切法切不回源脚本（正文结束标记不对），已删除产物' >&2
  exit 1
fi
rm -f "$TMP2"
echo '留底切法可复现源脚本（装完机器上那份与仓库这份逐字节相同）'

echo "完成: $OUT ($(du -h "$OUT" | cut -f1))"
echo "  正文 SHA256 $SRC_SHA"
echo "  负载 SHA256 $OUT_BIN_SHA"
echo "用法: 把 $OUT 单个文件传到目标机，chmod +x 后 sudo bash $OUT"
