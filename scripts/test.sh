#!/usr/bin/env bash
# Runs the test suite. With only the Command Line Tools installed (no Xcode),
# SwiftPM doesn't find the swift-testing macro plugin, so point it there.
set -euo pipefail
cd "$(dirname "$0")/.."

PLUGIN_DIR="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [[ -d "$PLUGIN_DIR" ]]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "$PLUGIN_DIR" "$@"
else
  exec swift test "$@"
fi
