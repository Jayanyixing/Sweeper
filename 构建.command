#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
temp="$(mktemp -d "${TMPDIR:-/tmp}/Sweeper.XXXXXXXX")"
app="$temp/扫地机器人.app"
target="$PWD/扫地机器人.app"
flags=(-module-cache-path "${TMPDIR:-/tmp}/SwiftGlassCheck" -swift-version 5 -target "$(uname -m)-apple-macosx26.0")
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
echo "正在编译扫地机器人…"
xcrun --sdk macosx swiftc "${flags[@]}" -O -whole-module-optimization -module-name Sweeper Sources/*/*.swift -o "$app/Contents/MacOS/Sweeper"
cp Tools/Robot.icns "$app/Contents/Resources/"
cp Tools/AppInfo.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
if [[ -e "$target" ]]; then
    [[ ! -L "$target" && "$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$target/Contents/Info.plist")" = "local.yixing.Sweeper" ]] || { echo "已有同名文件，已中止。"; exit 1; }
    if pgrep -x Sweeper >/dev/null; then echo "请先退出正在运行的扫地机器人。"; exit 1; fi
    mv "$target" "$temp/原构建.app"
fi
if ! mv "$app" "$target"; then
    if [[ -d "$temp/原构建.app" ]]; then mv "$temp/原构建.app" "$target"; fi
    exit 1
fi
echo "已生成 $target"
