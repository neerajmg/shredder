#!/bin/bash
# Runs the unit tests. With only the Command Line Tools installed (no Xcode),
# SwiftPM doesn't find the Swift Testing framework by itself; point it there.
set -euo pipefail
cd "$(dirname "$0")/.."
DEV=/Library/Developer/CommandLineTools/Library/Developer
FW=$DEV/Frameworks
LIB=$DEV/usr/lib
if [ -d "$FW/Testing.framework" ] && ! xcode-select -p | grep -q Xcode.app; then
  exec swift test -Xswiftc -F -Xswiftc "$FW" -Xlinker -F -Xlinker "$FW" \
    -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$LIB" "$@"
fi
exec swift test "$@"
