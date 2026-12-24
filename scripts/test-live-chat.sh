#!/bin/bash
# Offline, file-only replay. Requires the local Nano model and cohere-metal checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
unset SDKROOT
umask 077
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))')
export SKYDIVE_CHAT_FIXTURES="${SKYDIVE_CHAT_FIXTURES:-$PWD/.build/speech-work/live-chat}"
mkdir -p "$SKYDIVE_CHAT_FIXTURES"
for phrase in "To send a message in ChatGPT app." "Send a message." "Open Notes." "Send it." "Change that to Open Mail." "Don't send it." "Stop."; do
    "${offline[@]}" /usr/bin/say -v Samantha -o "$SKYDIVE_CHAT_FIXTURES/$phrase.aiff" -- "$phrase"
done
exec "${offline[@]}" swift test --disable-sandbox --disable-automatic-resolution -c release --filter nanoLiveChatReplay "$@"
