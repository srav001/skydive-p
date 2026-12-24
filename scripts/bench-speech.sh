#!/bin/bash
# Generate synthetic speech directly to files (no playback), then run offline Nano replay.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
work="$PWD/.build/speech-work"
fixtures="$work/fixtures"
mkdir -p "$fixtures"
phrases=('Stop' 'Yes' 'No' 'Go' 'Open settings' 'Show my recent files' 'Run the tests' 'What did you find?' 'Cancel that' 'Keep going' 'Please pause for a moment' 'The quick brown fox jumps over the lazy dog.')
for phrase in "${phrases[@]}"; do
    if [[ ! -s "$fixtures/$phrase.aiff" ]]; then
        /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))' \
            /usr/bin/say -v Samantha -o "$fixtures/$phrase.aiff" -- "$phrase"
    fi
done
export SKYDIVE_SPEECH_FIXTURES="$fixtures"
export SKYDIVE_SPEECH_PRIME="${SKYDIVE_SPEECH_PRIME:-1}"
swift test -c release --filter NanoReplayTests
