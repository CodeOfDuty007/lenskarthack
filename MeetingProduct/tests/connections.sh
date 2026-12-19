#!/bin/bash
# Offline host checks for the app's real connector, ledger and sign-in protocol.
# No account, pairing, keychain access, network request or saved meeting required.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
out="$(mktemp -d -t buddy-connections)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 \
    MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingView}.swift \
    BuddyNotesIOS/{BetaSettings,BetaActions,BetaTaskState}.swift \
    BuddyNotesIOS/Features/{AgentProtocol,MeetingProjection,ChatGPTProtocol,ChatGPTSession}.swift \
    MeetingProduct/tests/ConnectionTests.swift -o "$out/check"
TMPDIR="$out/" "$out/check"
