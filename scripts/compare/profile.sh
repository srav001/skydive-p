#!/bin/bash
# Optional: compare only local inference children over the same synthetic 120
# selections. Supply a llama.cpp binary and GGUF files, not model service URLs.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
if [[ $# == 1 ]]; then
    echo "usage: $0 [path/to/llama-server path/to/model.gguf ...]" >&2
    exit 2
fi
dir="$PWD/.build/profile"
mkdir -p "$dir"
xcrun clang -O2 -Wall -Werror scripts/compare/meter.c -o "$dir/meter"
app="$PWD/build/Skydive.app"
[[ -d "$app" ]] || app=/Applications/Skydive.app
export PROFILE_EXE="$app/Contents/Helpers/SkydiveEngine"
[[ -x "$PROFILE_EXE" ]] || { echo "Build Skydive.app first." >&2; exit 1; }
report() {
    for i in {1..50}; do
        if [[ -s "$PROFILE_OUTPUT" ]]; then cat "$PROFILE_OUTPUT"; return; fi
        sleep 0.1
    done
    echo "No counters recorded for $PROFILE_EXE" >&2
    exit 1
}
export PROFILE_OUTPUT="$dir/gemma.metrics"
rm -f "$PROFILE_OUTPUT"
SKYDIVE_SELECTION_ONLY=1 SKYDIVE_MODEL_BENCH=1 SKYDIVE_TEST_ENGINE="$dir/meter" \
    swift test -c release --filter offlineIntelligence > "$dir/gemma.log" 2>&1 ||
    { tail -20 "$dir/gemma.log"; exit 1; }
grep '^LOCAL ' "$dir/gemma.log"
report
if [[ $# == 0 ]]; then exit; fi
export PROFILE_EXE="$1"
shift
for file in "$@"; do
    name="$(basename "$file")"
    export PROFILE_OUTPUT="$dir/$name.metrics"
    rm -f "$PROFILE_OUTPUT"
    echo "$name"
    python3 scripts/compare/lfm3.py --server "$dir/meter" --model "$file" \
        Tests/SkydiveCoreTests/Fixtures/unseen.json >"$dir/$name.jsonl" 2>"$dir/$name.log" ||
        { tail -20 "$dir/$name.log"; exit 1; }
    report
done
