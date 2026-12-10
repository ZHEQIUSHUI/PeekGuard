#!/bin/bash
# 在 Mac 上构建 PeekGuard.app（临时签名）。用法：./build.sh [debug]
set -euo pipefail
cd "$(dirname "$0")"
OUT=build/PeekGuard.app
OPT=-O; [ "${1:-}" = debug ] && OPT=-Onone
if [ ! -d Resources/FaceNet.mlpackage ]; then
    echo "缺少 Resources/FaceNet.mlpackage，请先按 README 转换人脸识别模型" >&2; exit 1
fi
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
swiftc $OPT -swift-version 5 -target arm64-apple-macos14.0 -module-name PeekGuard \
    Sources/*.swift -o "$OUT/Contents/MacOS/PeekGuard"
cp Resources/Info.plist "$OUT/Contents/"
xcrun coremlcompiler compile Resources/FaceNet.mlpackage "$OUT/Contents/Resources/" >/dev/null
codesign --force --deep -s - "$OUT"
echo "built $OUT"
