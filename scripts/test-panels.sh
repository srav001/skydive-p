#!/bin/bash
# Only sends AppKit events inside the disposable process it launches.
# Pass --timing to measure real content setup with an offscreen window.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
case "${1:-}" in
    "") fixture=PanelInteraction;;
    --timing) fixture=PanelTiming;;
    *) echo 'usage: scripts/test-panels.sh [--timing]' >&2; exit 2;;
esac
bin=".build/panel-tests/$fixture"
mkdir -p "$bin"
swift=(xcrun swiftc -package-name skydive -swift-version 6 -parse-as-library -O)
"${swift[@]}" -module-name SkydiveCore -emit-module -emit-module-path "$bin/SkydiveCore.swiftmodule" \
    -whole-module-optimization -emit-object Sources/SkydiveCore/*.swift -o "$bin/SkydiveCore.o"
"${swift[@]}" -I "$bin" "$bin/SkydiveCore.o" Sources/Skydive/{Controls,Surfaces,CommandPanel}.swift \
    "Tests/Fixtures/$fixture.swift" -o "$bin/$fixture"
"$bin/$fixture"
