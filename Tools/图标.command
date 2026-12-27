#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
temp="$(mktemp -d "${TMPDIR:-/tmp}/Sweeper.XXXXXXXX")"
app="$temp/扫地机器人.app"
target="$PWD/扫地机器人.app"
flags=(-module-cache-path "${TMPDIR:-/tmp}/SwiftGlassCheck" -swift-version 5 -target "$(uname -m)-apple-macosx26.0")
mkdir -p "$temp/Robot.iconset"
swiftc "${flags[@]}" -O Sources/App/{Typeface,Motion}.swift Sources/Pet/*.swift Tools/Icon.swift -o "$temp/Icon"
"$temp/Icon" "$temp/Robot.iconset"
iconutil -c icns "$temp/Robot.iconset" -o Tools/Robot.icns
