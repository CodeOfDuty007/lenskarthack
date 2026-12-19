#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Keep fixture-only inputs outside the shipping target. Parallel clean checks
# get their own executable and never inspect a real meeting history.
out="$(mktemp -d -t meeting-product-tests)"
trap 'rm -f "$out/check"; rmdir "$out"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -DWORKSHEET_TESTS \
  src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
  tests/{WorksheetInput,MeetingProductTests}.swift -o "$out/check"
"$out/check"
