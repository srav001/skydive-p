#!/bin/bash
# Compare matched native AppKit view trees, not SwiftUI or end-to-end inference.
# One process, optimized builds, ARC, offscreen layout, no user input or windows shown.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
dir=scripts/compare/panels
out=.build/panel-bench
mkdir -p "$out"
xcrun clang -fobjc-arc -O3 -mmacosx-version-min=27.0 -c "$dir/Panel.m" -o "$out/Panel.o"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos27.0 -O \
    -import-objc-header "$dir/Panel.h" "$dir/Panel.swift" "$out/Panel.o" -o "$out/compare"
"$out/compare"
