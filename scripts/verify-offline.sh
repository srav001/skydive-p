#!/bin/bash
# Test the built, signed app from outside the repo. Deny IP networking only
# for this test and its helper. No live UI, mic, or TCC permission requests.
set -euo pipefail
[[ $# -le 1 ]] || { echo "Usage: $0 [path/to/Skydive.app]" >&2; exit 2; }
app=${1:-}
if [[ -n "$app" && "$app" != /* ]]; then app="$PWD/$app"; fi
cd "$(dirname "$0")/.."
if [[ -z "$app" ]]; then
    app="$PWD/build/Skydive.app"
    [[ -d "$app" ]] || app=/Applications/Skydive.app
fi
window="$PWD/Tests/SkydiveCoreTests/Fixtures/recorder.png"
codesign --verify --strict --deep -R='identifier "dev.srav001.Skydive"' "$app"
echo "Checking $app"
profile='(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))'
clip="$PWD/.build/speech-work/commands/Samantha/Open Notes.aiff"
if [[ ! -s "$clip" ]]; then
    mkdir -p "$(dirname "$clip")"
    /usr/bin/sandbox-exec -p "$profile" /usr/bin/say -v Samantha -o "$clip" -- "Open Notes"
fi
cd /tmp
/usr/bin/sandbox-exec -p "$profile" "$app/Contents/MacOS/Skydive" --self-check "$clip" "$window"
