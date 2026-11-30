#!/bin/sh
# ============================================================================
# 一键交叉编译 ettsc → MDZ-25-DA（A113X，32位 armhf，全静态 musl）
# 支持 macOS / Linux / Windows(Git Bash 或 WSL)
#
# 原理：Rust 代码 + zig 作为 C 链接器（cargo-zigbuild），
#       target = arm-unknown-linux-musleabihf，产物约 1MB 全静态 ELF。
#
# 用法：
#   sh 编译ettsc.sh           # 完整流程：装工具链（如需）→ 编译 → 校验
#   sh 编译ettsc.sh build     # 只编译（假设工具链已装好）
#   sh 编译ettsc.sh check     # 只校验已有产物
# ============================================================================
set -e
cd "$(dirname "$0")/ettsc源码"
TARGET=arm-unknown-linux-musleabihf
OUT="dist/ettsc"
MODE="${1:-all}"

echo "=============================================="
echo " ettsc 交叉编译  target=$TARGET"
echo "=============================================="

need_install_tools(){
  echo "[检查工具链]"
  MISSING=0
  command -v rustup >/dev/null 2>&1 || { echo "  ✗ rustup 缺失"; MISSING=1; }
  command -v cargo  >/dev/null 2>&1 || { echo "  ✗ cargo 缺失"; MISSING=1; }
  command -v zig    >/dev/null 2>&1 || { echo "  ✗ zig 缺失"; MISSING=1; }
  if command -v cargo >/dev/null 2>&1; then
    cargo zigbuild --version >/dev/null 2>&1 || { echo "  ✗ cargo-zigbuild 缺失"; MISSING=1; }
  fi
  echo "  MISSING=$MISSING"
  return $MISSING
}

install_tools(){
  echo "[安装工具链 —— 请按你的系统选择对应命令手动执行]"
  cat <<'EOF'

  ┌─ macOS ─────────────────────────────────────────────┐
  │ brew install rustup zig                              │
  │ rustup default stable                                │
  │ rustup target add arm-unknown-linux-musleabihf        │
  │ cargo install cargo-zigbuild                         │
  └──────────────────────────────────────────────────────┘

  ┌─ Linux (Debian/Ubuntu) ──────────────────────────────┐
  │ curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
  │ source $HOME/.cargo/env                              │
  │ rustup target add arm-unknown-linux-musleabihf        │
  │ # zig: 从 https://ziglang.org/download/ 下载解压到 PATH
  │ cargo install cargo-zigbuild                         │
  └──────────────────────────────────────────────────────┘

  ┌─ Windows (Git Bash) ─────────────────────────────────┐
  │ # 用 winget（管理员 PowerShell）:
  │ winget install Rustlang.Rustup                       │
  │ winget install zig.zig                               │
  │ # 重启终端后：
  │ rustup default stable                                │
  │ rustup target add arm-unknown-linux-musleabihf        │
  │ cargo install cargo-zigbuild                         │
  └──────────────────────────────────────────────────────┘

  Windows 注意：winget 装的 zig 可能需手动把 zig.exe 所在目录加入 PATH。
  装完后重新运行本脚本 build。

EOF
}

do_build(){
  echo "[编译]"
  echo "  cargo zigbuild --release --locked --target $TARGET"
  cargo zigbuild --release --locked --target "$TARGET"
  BIN="target/$TARGET/release/ettsc"
  [ -f "$BIN" ] || { echo "编译失败：未找到 $BIN"; exit 1; }
  mkdir -p dist
  cp "$BIN" "$OUT"
  echo "  ✓ 产物: $(pwd)/$OUT"
}

do_check(){
  echo "[校验产物]"
  [ -f "$OUT" ] || { echo "  ✗ 无产物 $OUT"; return 1; }
  ls -lh "$OUT"
  sha256sum "$OUT" 2>/dev/null || shasum -a 256 "$OUT" 2>/dev/null || echo "  (无 sha256 工具)"
  # ELF 架构检查（Linux 有 file 命令时）
  if command -v file >/dev/null 2>&1; then file "$OUT"; fi
  echo "  期望：32-bit ARM / EABI5 / statically linked / 约 1,021,112 字节"
}

case "$MODE" in
  build)
    need_install_tools && do_build && do_check
    ;;
  check)
    do_check
    ;;
  all)
    if need_install_tools; then
      do_build && do_check
    else
      install_tools
      echo "请先按上面提示安装工具链，装好后执行: sh 编译ettsc.sh build"
    fi
    ;;
  *)
    echo "用法: sh $0 {all|build|check}"
    ;;
esac
