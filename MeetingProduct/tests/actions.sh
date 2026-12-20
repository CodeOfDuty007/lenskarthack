#!/bin/bash
# Offline native Mac checks. Only the isolated test directory is written.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$(mktemp -d -t buddy-actions)"
trap 'rm -rf "$out"' EXIT
compiler=(xcrun --sdk macosx swiftc -j 1 -swift-version 5 -parse-as-library)
sources=(MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingView}.swift
        BuddyNotesIOS/{BetaSettings,BetaActions,BetaTaskState}.swift)
for suite in TaskPolishTests TaskPolishDatesTests; do
  "${compiler[@]}" "${sources[@]}" "MeetingProduct/tests/$suite.swift" -o "$out/$suite"
  "$out/$suite"
done
"${compiler[@]}" "${sources[@]}" MeetingProduct/src/MeetingProduct.swift \
  BuddyNotesIOS/Features/MeetingProjection.swift MeetingProduct/tests/PersonalTaskTests.swift -o "$out/personal"
"$out/personal"
"${compiler[@]}" MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory}.swift \
  MeetingProduct/tests/TaskPolishHistoryTests.swift -o "$out/history"
"$out/history"
"${compiler[@]}" MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
  MeetingProduct/tests/TaskPolishLibraryTests.swift -o "$out/library"
"$out/library"
"${compiler[@]}" BuddyNotesIOS/Features/{VoicePeople,VoiceMemory}.swift \
  MeetingProduct/tests/TaskPolishVoiceTests.swift -o "$out/names"
"$out/names"
"${compiler[@]}" MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
  MeetingProduct/tests/TaskPolishEditTests.swift -o "$out/edits"
"$out/edits"
TZ=UTC "$out/edits"
"${compiler[@]}" -O -whole-module-optimization -num-threads 1 \
  MeetingProduct/src/{NotesTypes,LocalBrief}.swift MeetingProduct/tests/TaskPolishBriefCostTests.swift -o "$out/rules"
"$out/rules"
