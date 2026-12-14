#!/bin/zsh
# Runs the test suite on both full Xcode and Command Line Tools-only Macs.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(xcode-select -p 2>/dev/null || true)" == "/Library/Developer/CommandLineTools" ]]; then
    DEV=/Library/Developer/CommandLineTools/Library/Developer
    swift test \
        -Xswiftc -F -Xswiftc "$DEV/Frameworks" \
        -Xlinker -F -Xlinker "$DEV/Frameworks" \
        -Xlinker -rpath -Xlinker "$DEV/Frameworks" \
        -Xlinker -rpath -Xlinker "$DEV/usr/lib" "$@"
else
    swift test "$@"
fi
