#!/bin/bash
# Run from a clean copy of the B handoff or the local prototype. No downloads.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p data/local
out="$PWD/data/local"
sources=(src/NotesTypes.swift src/MeetingHistory.swift src/MeetingProduct.swift src/MeetingView.swift src/LocalBrief.swift src/GemmaNotes.swift)
xcrun --sdk iphoneos swiftc -swift-version 5 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -target arm64-apple-ios27.0 -typecheck "${sources[@]}"
echo 'PASS · six product files type-check for iOS without microphone or speech dependencies'
./tests/product.sh
printf '%s\n' 'import Foundation' '@main enum Runner { static func main() async throws { try await BriefTests.run() } }' > "$out/BriefRunner.swift"
xcrun swiftc -swift-version 5 -DLOCAL_BRIEF_TESTS src/LocalBrief.swift tests/LocalBriefTests.swift "$out/BriefRunner.swift" -o "$out/brief-check"
"$out/brief-check"
xcrun swiftc -swift-version 5 -DLOCAL_BRIEF_TESTS -DGEMMA_NOTES_TESTS \
  src/LocalBrief.swift src/GemmaNotes.swift tests/LocalBriefTests.swift tests/GemmaNotesTests.swift -o "$out/gemma-check"
"$out/gemma-check"
if [[ "${1:-}" == "--model" ]]; then "$out/brief-check" --handoff; fi
