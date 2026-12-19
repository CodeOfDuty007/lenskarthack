#!/bin/bash
# Provider and fixtures are compiled only into this stand-alone Mac check.
set -euo pipefail
cd "$(dirname "$0")/.."
contract="${SPEECH_CONTRACT_PATH:-../Sources/MeetingContract}"
[[ -f "$contract/SpeechSession.swift" ]] || { echo "Run in the merged repository or set SPEECH_CONTRACT_PATH." >&2; exit 1; }
support="${SPEECH_TEST_SUPPORT_PATH:-$contract/../../Tests/MeetingTestSupport}"
[[ -f "$support/ScriptedSpeechSession.swift" ]] || { echo "Set SPEECH_TEST_SUPPORT_PATH to A’s Tests/MeetingTestSupport." >&2; exit 1; }
mkdir -p "$PWD/data/local"
out="$(mktemp -d "$PWD/data/local/handoff.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -package-name MeetingSpeechCore -module-name MeetingContract \
  -emit-library -static -emit-module -emit-module-path "$out/MeetingContract.swiftmodule" \
  "$contract"/*.swift -o "$out/libMeetingContract.a"
xcrun swiftc -parse-as-library -swift-version 5 -package-name MeetingSpeechCore -module-name MeetingTestSupport \
  -I "$out" -emit-library -static -emit-module -emit-module-path "$out/MeetingTestSupport.swiftmodule" \
  "$support"/*.swift -o "$out/libMeetingTestSupport.a"
xcrun swiftc -parse-as-library -swift-version 5 -DWORKSHEET_TESTS -I "$out" -L "$out" -lMeetingTestSupport -lMeetingContract \
  src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift integration/HandoffAdapter.swift \
  tests/{WorksheetInput,AdapterTests}.swift -o "$out/check"
cd "$out"
./check "$@"
