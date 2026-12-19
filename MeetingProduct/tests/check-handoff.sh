#!/bin/bash
# Run from the merged checkout. Only the actual contract and B's product are used.
set -euo pipefail
cd "$(dirname "$0")/.."
contract="${SPEECH_CONTRACT_PATH:-../Sources/MeetingContract}"
[[ -f "$contract/SpeechSession.swift" ]] || { echo "Run in the merged repository or set SPEECH_CONTRACT_PATH." >&2; exit 1; }
out="$PWD/data/local/handoff"
mkdir -p "$out"
xcrun swiftc -parse-as-library -swift-version 5 -package-name MeetingSpeechCore -module-name MeetingContract \
  -emit-library -static -emit-module -emit-module-path "$out/MeetingContract.swiftmodule" \
  "$contract"/*.swift -o "$out/libMeetingContract.a"
xcrun swiftc -parse-as-library -swift-version 5 -DWORKSHEET_TESTS -I "$out" -L "$out" -lMeetingContract \
  src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift integration/HandoffAdapter.swift \
  tests/{WorksheetInput,AdapterTests}.swift -o "$out/check"
cd "$out"
./check "$@"
