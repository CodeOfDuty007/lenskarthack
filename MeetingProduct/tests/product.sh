#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p data/local
xcrun swiftc -parse-as-library -swift-version 5 src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift tests/MeetingProductTests.swift -o data/local/notes-product-tests
data/local/notes-product-tests
