#!/bin/bash
# Synthetic screens and optional cached clips only. No live desktop approvals.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
case "${1:-}" in
    "") speech=false ;;
    --speech) speech=true ;;
    *) echo "usage: $0 [--speech]" >&2; exit 2 ;;
esac
# Don't inherit opt-ins for privileged device tests or in-session fixtures.
for key in "${!SKYDIVE_@}"; do unset "$key"; done
mkdir -p .build
work=$(mktemp -d "$PWD/.build/phases.XXXXXXXX")
echo "Test logs: $work"
base="$PWD/Tests/SkydiveCoreTests/Fixtures"
export SKYDIVE_TEST_ENGINE="$PWD/.build/release/SkydiveEngine"
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))')

run() {
    local log="$work/$1.log"
    echo "== $1 =="
    shift
    if ! "${offline[@]}" swift test --disable-sandbox --disable-automatic-resolution -c release -j 4 "$@" >"$log" 2>&1; then
        grep -E 'error:|^✘|recorded an issue' "$log" || tail -25 "$log"
        exit 1
    fi
    grep -E '^((GESTURE|ACTIVATION|INDEX|DIRECTIONS) |SCOPE reverse|DENSE total|WORKFLOW literal|VOICELEX total|VOICE (total|release-to-review)|FORECAST hits|CONTEXT matches|ROUTINE matches|PREDICT medians|✔ Test run with)' "$log"
}

SKYDIVE_OFFSCREEN=1 SKYDIVE_INDEX_BENCH=1 SKYDIVE_GESTURE_FIXTURE="$base/activation.json" \
SKYDIVE_CONTEXT_FIXTURE="$base/context.json" SKYDIVE_ROUTINE_FIXTURE="$base/routines.json" \
SKYDIVE_VOICE_NAMES_FIXTURE="$base/acceptance-names.json" SKYDIVE_FORECAST_FIXTURE="$base/forecast.json" \
    run release
for name in scope actions controls-release acceptance-actions; do
    SKYDIVE_SCOPE_FIXTURE="$base/$name.json" run "$name" --skip-build --filter scopeBenchmark
done
for name in audit independent; do
    SKYDIVE_SCOPE_FIXTURE="$base/$name-actions.json" SKYDIVE_CONTEXT_FIXTURE="$base/$name-context.json" \
    SKYDIVE_ROUTINE_FIXTURE="$base/$name-routines.json" SKYDIVE_FORECAST_FIXTURE="$base/$name-forecast.json" \
    SKYDIVE_VOICE_NAMES_FIXTURE="$base/$name-names.json" \
        run "$name" --skip-build --filter 'scopeBenchmark|conversationHoldout|routinesHoldout|screenDemandForecast|spokenNameBenchmark'
done
SKYDIVE_FLOW_BENCH=1 run workflows --skip-build --filter workflowReplay
SKYDIVE_DENSE_BENCH=1 run dense --skip-build --filter denseWindows
SKYDIVE_PREDICT_BENCH=1 run prediction --skip-build --filter coldAndAnticipatedImageLatency

if $speech; then
    clips="$PWD/.build/speech-work"
    first="Samantha Daniel Aman"
    extra="Karen Rishi Tessa"
    SKYDIVE_DIRECTION_FIXTURES="$clips/commands" run quiet-directions --skip-build --filter quietDirectionReplay
    SKYDIVE_VOICE_FIXTURES="$clips/commands" SKYDIVE_VOICE_LEARNED=first SKYDIVE_VOICE_NAMES="$extra" \
        run held-out-voices --skip-build --filter voiceCommandRecognition
    for group in "$first" "$extra"; do
        SKYDIVE_VOICE_FIXTURES="$clips/commands" SKYDIVE_VOICE_LEARNED=all SKYDIVE_VOICE_NAMES="$group" \
            run "taught-${group%% *}" --skip-build --filter voiceCommandRecognition
    done
    SKYDIVE_SPOKEN_FLOWS="$clips/flows" SKYDIVE_VOICE_NAMES="$first $extra" \
        run spoken-workflows --skip-build --filter spokenWorkflows
fi
