#!/bin/bash
# Offline check for the app's real adapter and protected speaker memory.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$(mktemp -d -t buddy-voices)"
trap 'rm -rf "$out"' EXIT
if [ -z "${BUDDY_VOICE_MODULES_PATH:-}" ]; then
    swift build --scratch-path "$out/build" --target SpeechPipeline
    modules="$out/build/debug"
else
    modules="$BUDDY_VOICE_MODULES_PATH"
fi
xcrun swiftc -parse-as-library -swift-version 5 -DBUDDY_VOICE_TESTS -I "$modules" \
    "$modules"/{MeetingContract,SpeechPipeline,SpeakerAttribution,SpeechText,MeetingSession}.o \
    BuddyNotesIOS/Features/Voice*.swift BuddyNotesIOS/HandoffAdapter.swift \
    MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
    MeetingProduct/tests/VoiceTests.swift -o "$out/check"
"$out/check"
