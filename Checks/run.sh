#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
/usr/bin/swiftc -swift-version 5 Sources/{Storage,DocumentSearch,Workbook,SheetEdits,SheetPreview,SheetCharts,SheetStyles,SheetFormatting,SheetSeries,ClipboardGrid,Presentation,LocalTools,OfficeLayout,PDFTextMap,WordDocument,WordTextRegions,WordReview,WordComparison,SpreadsheetCalculator}.swift Checks/main.swift -o "$work/check"
python3 Checks/fixtures.py "$work/calculation"
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network-outbound (remote ip "*:*"))
  (deny file-read* process-exec (subpath "/Applications/LibreOffice.app"))' \
  "$work/check" "$work/calculation" --calculation-only "$PWD/Resources/IronCalc"
if [[ "${1:-}" == "--calculation-only" ]]; then exit 0; fi
python3 Checks/fixtures.py "$work/files"
/usr/bin/sips -s format jpeg "$work/files/替换图.png" --out "$work/files/替换图.jpg" >/dev/null
/usr/bin/textutil -convert doc -output "$work/files/阅读样例.doc" "$work/files/阅读样例.docx"
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)
  (deny file-read* process-exec (subpath "/Applications/LibreOffice.app"))' \
  "$work/check" "$work/files" "$PWD/Resources/Layout"
