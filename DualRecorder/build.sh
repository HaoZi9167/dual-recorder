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
# 用 actool 把 .icon 编译成 Assets.car（macOS 26 原生图标，避免系统灰框；旧系统回退到 icns）
ACTOOL=/Applications/Xcode.app/Contents/Developer/usr/bin/actool
if [ -x "$ACTOOL" ]; then
  TMPICONS="$(mktemp -d)"
  cp -R "../IconSources/new-icon/Dual Recorder.icon" "$TMPICONS/AppIcon.icon"
  "$ACTOOL" "$TMPICONS/AppIcon.icon" --compile "$TMPICONS" --app-icon AppIcon \
    --output-partial-info-plist "$TMPICONS/partial.plist" \
    --include-all-app-icons --enable-on-demand-resources NO \
    --development-region zh-Hans --target-device mac \
    --minimum-deployment-target 26.0 --platform macosx >/dev/null 2>&1
  [ -f "$TMPICONS/Assets.car" ] && cp "$TMPICONS/Assets.car" "$APP/Contents/Resources/Assets.car"
  rm -rf "$TMPICONS"
fi

CERT="DualRecorder Dev CodeSigning"

if security find-identity -v -p codesigning | grep -q "$CERT"; then
  echo "🔏 用自签证书签名：$CERT"
  codesign --force --sign "$CERT" --timestamp=none "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  echo "✅ 签名校验通过"
  echo "   当前签名身份（DR）："
  codesign -d -r- "$APP" 2>&1 | sed 's/^/     /'
elif [ "${ALLOW_ADHOC:-0}" = "1" ]; then
  echo "⚠️  ALLOW_ADHOC=1 → ad-hoc 签名（仅调试，禁止发布）"
  codesign --force --sign - "$APP"
else
  echo "❌ 找不到证书「$CERT」，构建中止"
  echo "   原因：ad-hoc 每次编译身份都变，TCC 会认不出同一个 App，屏幕录制授权每次失效。"
  echo "   只想本地临时调试：ALLOW_ADHOC=1 ./build.sh"
  exit 1
fi
