#!/usr/bin/env bash
# 在 Debian 编译机上把 telemt 编译成 x86_64 静态单文件二进制（无 TLS 模式版本）
#
#   用法:  sudo bash build-telemt.sh
#   可选:  REF=v3.5.17  bash build-telemt.sh     # 锁定到某个 release tag 以便复现
#
# 产物:  /opt/telemt-build/artifacts/telemt-<版本>-x86_64-linux-musl-static
set -euo pipefail

REPO=${REPO:-https://github.com/telemt/telemt.git}
REF=${REF:-}                                   # 留空 = 跟默认分支
SRCDIR=${SRCDIR:-/opt/telemt-build/telemt}
OUTDIR=${OUTDIR:-/opt/telemt-build/artifacts}
TARGET=x86_64-unknown-linux-musl

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

# --- 1. 系统依赖 -------------------------------------------------------------
# musl-tools 提供 musl-gcc：ring  crate 里有 C/汇编，cc 编译需要目标 C 编译器
log "安装系统依赖"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends \
  build-essential git curl ca-certificates musl-tools file
# xxd 只在生成 secret 时用得到，包名在不同 Debian 版本上不一样，装不上不影响编译
apt-get install -y --no-install-recommends xxd 2>/dev/null \
  || apt-get install -y --no-install-recommends vim-common 2>/dev/null \
  || echo "提示: xxd 没装上，稍后生成 secret 改用 od -An -tx1 -N16 /dev/urandom | tr -d ' \n'"

# --- 2. Rust 工具链 ----------------------------------------------------------
# telemt 的 Cargo.toml 要求 rust-version = 1.88 / edition 2024
# cargo 位置不写死 /root：非 root 构建、或自定义 CARGO_HOME 时同样能用
CARGO_BIN="${CARGO_HOME:-$HOME/.cargo}/bin"
if ! command -v "$CARGO_BIN/cargo" >/dev/null 2>&1 && ! command -v cargo >/dev/null 2>&1; then
  log "安装 rustup（minimal profile）"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain stable
fi
export PATH="$CARGO_BIN:$PATH"
log "rustc: $(rustc --version) / cargo: $(cargo --version)"
rustup target add "$TARGET"

# --- 3. 取源码 ---------------------------------------------------------------
log "获取源码 ${REPO} ${REF:-(默认分支)}"
if [ -d "$SRCDIR/.git" ]; then
  git -C "$SRCDIR" fetch --tags --force origin
else
  mkdir -p "$(dirname "$SRCDIR")"
  git clone "$REPO" "$SRCDIR"
fi
if [ -n "$REF" ]; then
  git -C "$SRCDIR" checkout --detach "$REF"
else
  git -C "$SRCDIR" checkout .
  git -C "$SRCDIR" reset --hard origin/HEAD
fi
git -C "$SRCDIR" submodule update --init --recursive || true
log "commit: $(git -C "$SRCDIR" rev-parse HEAD)  describe: $(git -C "$SRCDIR" describe --tags --always 2>/dev/null || echo none)"

cd "$SRCDIR"

# --- 4. 交叉编译静态 musl ----------------------------------------------------
# 显式告诉 cc 用 musl-gcc 编 ring 的 C 部分；crt-static 保证不依赖任何 .so
export CC_x86_64_unknown_linux_musl=musl-gcc
export CXX_x86_64_unknown_linux_musl=musl-g++
export AR_x86_64_unknown_linux_musl=ar
export RUSTFLAGS="-C target-feature=+crt-static"
export CARGO_NET_RETRY=5
export CARGO_TERM_COLOR=never

log "编译（release，-j$(nproc)）—— lto=fat 比较慢，耐心等"
build() {
  cargo build --release --locked --target "$TARGET" "$@"
}
if ! build; then
  # Cargo.toml 里 lto = "fat" + codegen-units = 1 在 <=1GB 内存的机器上容易 OOM。
  # 降级成 thin LTO 重跑，产物功能完全一致，只是体积/性能略差。
  log "首次编译失败，多半是 LTO 内存不够；降级 lto=thin 重试"
  build --config 'profile.release.lto="thin"' --config 'profile.release.codegen-units=16'
fi

# --- 5. 验证真的是静态 ELF ---------------------------------------------------
BIN="$SRCDIR/target/$TARGET/release/telemt"
[ -x "$BIN" ] || { echo "找不到产物: $BIN" >&2; exit 1; }

log "验证产物"
echo "--- file ---";    file "$BIN"
echo "--- ldd ---";     ldd "$BIN" 2>&1 || true
echo "--- readelf -d ---"; readelf -d "$BIN" 2>&1 | head -20 || true
echo "--- 本机实跑 ---";  "$BIN" --version

# readelf 若报出 Dynamic section 说明没静态成功，直接失败退出，别把半成品交出去
if readelf -d "$BIN" 2>/dev/null | grep -q 'NEEDED'; then
  echo "产物仍在动态依赖库，静态化没成功：" >&2
  readelf -d "$BIN" | grep NEEDED >&2
  exit 1
fi

# --- 6. 归档 -----------------------------------------------------------------
# `telemt --version` 输出形如 "telemt 3.5.17"，取第二段作为版本号，
# 直接去掉空格会得到 "telemt3.5.17" 这种重复前缀的名字
VER=$("$BIN" --version 2>&1 | awk '{print $2}' | head -1)
mkdir -p "$OUTDIR"
ART="$OUTDIR/telemt-${VER:-unknown}-x86_64-linux-musl-static"
cp -f "$BIN" "$ART"
strip "$ART" || true
sha256sum "$ART" | tee "$ART.sha256"

log "完成"
printf '产物: %s\n大小: %s\nSHA256: %s\n' "$ART" "$(du -h "$ART" | cut -f1)" "$(awk '{print $1}' "$ART.sha256")"
echo "取回 Windows:  scp root@<这台机器IP>:$ART ."
