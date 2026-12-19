#!/bin/bash
# Compile the Mac-only projection. No iPhone, signing, package install or network.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
product="$root/MeetingProduct/src"
ios="$root/BuddyNotesIOS"
cache="$HOME/Library/Caches/BuddyConnector/phone"
if [[ -n "${BUDDY_PRODUCT_SRC:-}" ]]; then product="${BUDDY_PRODUCT_SRC:-}"; fi
if [[ -n "${BUDDY_IOS_SRC:-}" ]]; then ios="${BUDDY_IOS_SRC:-}"; fi
if [[ -n "${BUDDY_PHONE_BUILD_DIR:-}" ]]; then cache="${BUDDY_PHONE_BUILD_DIR:-}"; fi
sources=("$product"/{NotesTypes,LocalBrief,MeetingHistory,MeetingView}.swift
         "$ios"/{BetaSettings,BetaActions,BetaTaskState}.swift "$ios/Features/MeetingProjection.swift" "$here/LibrarySnapshot.swift")
name=library-snapshot
flags=()
if [[ "${1:-}" == "--tests" ]]; then
    name=library-snapshot-tests
    flags=(-DLIBRARY_SNAPSHOT_TESTS)
    sources+=("$here/BetaSample.swift" "$here/LibrarySnapshotTests.swift")
elif [[ $# != 0 ]]; then
    echo "Usage: compile.sh [--tests]" >&2
    exit 2
fi
[[ ! -L "$cache" ]] || exit 1
mkdir -p "$cache"
[[ -O "$cache" && -d "$cache" ]] || exit 1
fingerprint=$(cat "$0" "${sources[@]}" | /usr/bin/shasum -a 256 | /usr/bin/cut -d ' ' -f 1)
if [[ -x "$cache/$name" && ! -L "$cache/$name" && -f "$cache/$name.sha256" ]] &&
   [[ $(cat "$cache/$name.sha256") == "$fingerprint" ]]; then
    exit 0
fi
temp=$(mktemp -d "$cache/.compile.XXXXXXXX")
trap 'if [[ -d "$temp" ]]; then /usr/bin/find "$temp" -depth -delete; fi' EXIT
xcrun swiftc -swift-version 5 -parse-as-library ${flags[@]+"${flags[@]}"} "${sources[@]}" -o "$temp/$name"
printf '%s\n' "$fingerprint" > "$temp/$name.sha256"
mv "$temp/$name" "$cache/$name"
mv "$temp/$name.sha256" "$cache/$name.sha256"
