#!/usr/bin/env bash
# One test command for every agent and both machines.
# With Xcode present: plain `swift test`. With Command Line Tools only: add the Swift Testing framework path.
set -euo pipefail
cd "$(dirname "$0")/.."
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
if xcode-select -p 2>/dev/null | grep -q CommandLineTools && [ -d "$F/Testing.framework" ]; then
  # CLT 6.2 ships Testing without the _Testing_Foundation cross-import overlay.
  exec swift test -Xswiftc "-F$F" -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker "-F$F" -Xlinker -rpath -Xlinker "$F" "$@"
else
  exec swift test "$@"
fi
