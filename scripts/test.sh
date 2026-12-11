#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

PLUGIN_ARGS=()
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
CLT_PLUGIN_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ "$DEV_DIR" == "/Library/Developer/CommandLineTools" && -d "$CLT_PLUGIN_DIR" ]]; then
    PLUGIN_ARGS=(-Xswiftc -plugin-path -Xswiftc "$CLT_PLUGIN_DIR")
fi

swift test --disable-xctest --enable-swift-testing ${PLUGIN_ARGS[@]+"${PLUGIN_ARGS[@]}"} "$@"
