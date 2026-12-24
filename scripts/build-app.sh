#!/bin/bash
# Personal build. Only --install writes to Applications. Never launches or requests permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
config=${CONFIGURATION:-release}
case "$#:${1:-}" in
    0:) out="$PWD/build"; mkdir -p "$out" ;;
    1:--install) out=/Applications ;;
    *) echo "Usage: $0 [--install]" >&2; exit 2 ;;
esac
[[ -w "$out" ]] || { echo "Cannot write to $out" >&2; exit 1; }
runtime="$PWD/.build/gemma/runtime"
libs=(liblitert-lm.dylib libLiteRtDispatch_AppleCoreAI.dylib)
for lib in "${libs[@]}"; do
    if [[ ! -f "$runtime/$lib" ]]; then
        echo "Missing local runtime. Run scripts/setup-gemma.sh first." >&2
        exit 1
    fi
done
swift build -c "$config"
bin=$(swift build -c "$config" --show-bin-path)
work=$(mktemp -d "$out/.skydive-staging.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Skydive.app"
bundle="$app/Contents"
mkdir -p "$bundle"/{MacOS,Resources,Frameworks,Helpers}
cp Resources/Info.plist "$bundle/"
cp "$bin/Skydive" "$bundle/MacOS/"
cp "$bin/SkydiveEngine" "$bundle/Helpers/"
cp -R "$bin/cohere-metal_CohereMetal.bundle" ThirdParty "$bundle/Resources/"
xcrun actool --compile "$bundle/Resources" --platform macosx --minimum-deployment-target 27.0 \
    --target-device mac --app-icon AppIcon --output-format human-readable-text \
    --output-partial-info-plist "$work/icon.plist" Resources/AppIcon.icon
for lib in "${libs[@]}"; do
    cp "$runtime/$lib" "$bundle/Frameworks/$lib"
done
scripts/setup-gemma.sh --check-libraries "$bundle/Frameworks"
scripts/sign-app.sh "$app"
xcrun swift scripts/promote.swift app "$app" "$out/Skydive.app"
echo "$out/Skydive.app"
