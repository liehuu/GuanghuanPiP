#!/bin/sh
# GuanghuanPiP 构建 —— 零 Theos（照搬 AwemePipSwitch 1.0-3 的框架，
# 那套方案在抖音上实测生效，本插件沿用其全部关键约束）
#
# 用法：sh devkit/build.sh <arch-label> <version>
#   arch-label : iphoneos-arm64 | iphoneos-arm64e   （只影响 deb 的 Architecture）
#   version    : 1.0.1
#
# ★★★ 1.0.4 之前用 Theos 编译，装上「完全没反应」。逐条比对 AwemePipSwitch 后，
#   确认三个原因，本脚本全部修正：
#
#   ① install_name 写错。
#      Theos 默认给绝对路径 /Library/MobileSubstrate/DynamicLibraries/xxx.dylib。
#      RootHide 的加载器**不认这个**，它按 `@loader_path/.jbroot/...` 定位 dylib。
#      写法不对 → 静默跳过，不报错、不加载。（「deb 装了没反应」的经典根因）
#
#   ② 架构编错。
#      之前按「用户设备是 arm64e」把 dylib 编成了 arm64e。这是错的：
#      dylib 架构必须匹配**宿主进程**，不是设备 CPU。App Store 分发的 App
#      一律只有 arm64 切片，所以宿主进程是 arm64 进程。
#      arm64e dylib 带 ptrauth 指令，arm64 进程不会加载它 ——
#      表现就是「装了完全没反应，且没有任何报错」。
#      → dylib 固定编 arm64；arm64e 只作为 deb 的 Architecture 标签，
#        让 arm64e 设备上的 Sileo 愿意安装。dylib 本身字节不变。
#
#   ③ 没有自签。
#      RootHide / ellekit 会跳过没有 LC_CODE_SIGNATURE 的 dylib。
#      必须 codesign --force --sign - 临时签。
# ============================================================================
set -eu

ARCH_NAME="${1:?用法: build.sh <iphoneos-arm64|iphoneos-arm64e> <version>}"
VER="${2:?用法: build.sh <iphoneos-arm64|iphoneos-arm64e> <version>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build"
mkdir -p "$BUILD"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK : $SDK"

# ★★ 固定 arm64：宿主进程（光环 App）是 arm64 进程，跟设备 CPU 无关。
CPU="arm64"
TRIPLE="arm64-apple-ios14.0"

# ★ install_name 必须是 @loader_path/.jbroot/...（RootHide 的约定）
xcrun clang -target "$TRIPLE" -isysroot "$SDK" \
  -dynamiclib -fobjc-arc -Os -Wall -Wextra \
  -Wno-unused-parameter \
  -framework Foundation -framework UIKit \
  -framework AVFoundation -framework AVKit \
  -framework CoreGraphics -framework QuartzCore -framework CoreMedia \
  -framework CoreFoundation \
  -Xlinker -install_name -Xlinker \
    "@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/GuanghuanPiP.dylib" \
  "$ROOT/main.m" \
  -o "$BUILD/GuanghuanPiP.dylib"

# ★ 必须自签：RootHide / ellekit 会跳过没有 LC_CODE_SIGNATURE 的 dylib
codesign --force --sign - --timestamp=none "$BUILD/GuanghuanPiP.dylib"

# ---------- 产物闸门 ----------
xcrun lipo -info "$BUILD/GuanghuanPiP.dylib" | grep -q "arm64" \
  || { echo "✗ dylib 缺 arm64 切片（宿主进程是 arm64）"; exit 1; }

DTYPE=$(od -An -tu4 -j12 -N4 "$BUILD/GuanghuanPiP.dylib" | tr -d ' ')
[ "$DTYPE" = "6" ] || { echo "✗ dylib Mach-O 类型 $DTYPE != 6（MH_DYLIB）"; exit 1; }

xcrun otool -l "$BUILD/GuanghuanPiP.dylib" | grep -q "LC_CODE_SIGNATURE" \
  || { echo "✗ dylib 缺 LC_CODE_SIGNATURE（RootHide 会跳过不加载）"; exit 1; }

echo "=== 产物体检 ==="
echo "--- install_name ---"
xcrun otool -l "$BUILD/GuanghuanPiP.dylib" | grep -A2 LC_ID_DYLIB | head -4
echo "---------------"
/usr/bin/file "$BUILD/GuanghuanPiP.dylib"
ls -l "$BUILD/GuanghuanPiP.dylib"

sh "$ROOT/devkit/mkdeb.sh" "$ARCH_NAME" "$VER"