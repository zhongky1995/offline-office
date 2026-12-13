#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
app="$PWD/dist/本地文档.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
icon_tmp="$(mktemp -d)"
trap 'rm -rf -- "$icon_tmp"' EXIT
mkdir "$icon_tmp/AppIcon.iconset"
/usr/bin/swift Design/render-icon.swift "$icon_tmp/AppIcon.iconset"
/usr/bin/iconutil -c icns "$icon_tmp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/ditto Resources/IronCalc "$app/Contents/Resources/IronCalc"
/usr/bin/ditto Resources/Layout "$app/Contents/Resources/Layout"
/usr/bin/swiftc -swift-version 5 -O -target "$(uname -m)-apple-macosx13.0" \
  Sources/*.swift -o "$app/Contents/MacOS/LocalDocuments"
/usr/bin/codesign --force --sign - "$app"
du -sh "$app"
