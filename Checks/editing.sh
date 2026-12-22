#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
contents="$work/Workspace.app/Contents"
mkdir -p "$contents/MacOS"
cp Info.plist "$contents/Info.plist"
plutil -replace CFBundleExecutable -string Workspace "$contents/Info.plist"
ditto Resources "$contents/Resources"
files=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then files+=("$file"); fi
done
swiftc -whole-module-optimization -Onone -swift-version 5 -target "$(uname -m)-apple-macosx13.0" "${files[@]}" Checks/Editing/main.swift -o "$contents/MacOS/Workspace"
python3 Checks/fixtures.py "$work/files" --export
/usr/bin/textutil -noload -nostore -convert doc -output "$work/files/阅读样例.doc" "$work/files/阅读样例.docx"
sandbox-exec -p '(version 1) (allow default) (deny network*)
    (deny file-read* process-exec (subpath "/Applications/LibreOffice.app"))' \
    "$contents/MacOS/Workspace" "$work/files"
