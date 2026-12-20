#!/bin/zsh
# 构建 DualRecorder.app
# 签名策略：优先使用项目自签证书（TCC 授权跨重编译保持有效）；无证书时回退 ad-hoc。
set -e
cd "$(dirname "$0")"

export TMPDIR="$PWD/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH"

swift build -c release --scratch-path .build --cache-path .build/swiftpm-cache

APP="build/DualRecorder.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/DualRecorder "$APP/Contents/MacOS/DualRecorder"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp ../IconSources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

CERT="DualRecorder Dev CodeSigning"
if codesign --force --deep --sign "$CERT" "$APP" 2>/dev/null; then
    echo "✅ 已用自签证书签名（授权可跨重编译保持）"
else
    codesign --force --deep --sign - "$APP"
    echo "⚠️ 未找到自签证书，回退 ad-hoc 签名（重编译后需重新授权）"
fi
echo "✅ 构建完成: $APP"
