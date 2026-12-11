#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
python3 Checks/fixtures.py "$work/files"
/usr/bin/sips -s format jpeg "$work/files/替换图.png" --out "$work/files/替换图.jpg" >/dev/null
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network-outbound (remote ip "*:*"))' \
  /Applications/LibreOffice.app/Contents/MacOS/soffice "-env:UserInstallation=file://$work/fixture-profile" \
  --headless --convert-to 'doc:MS Word 97' --outdir "$work/files" "$work/files/阅读样例.docx"
/usr/bin/swiftc -swift-version 5 Sources/{Storage,DocumentSearch,Workbook,SheetStyles,ClipboardGrid,Presentation,LocalTools,WordDocument}.swift Checks/main.swift -o "$work/check"
"$work/check" "$work/files"
