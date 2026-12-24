#!/bin/bash
# Generate a range of clean English command recordings without opening
# a microphone or speaker. The replay never performs a desktop action.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))')
replay() {
    exec "${offline[@]}" swift test -j 4 --disable-sandbox --disable-automatic-resolution -c release --filter "$1"
}
dir="$PWD/.build/speech-work/commands"
case "${1:-}" in
    "") voices=(Samantha Daniel Aman);;
    --extra) voices=(Karen Rishi Tessa);;
    --directions) voices=(Daniel Samantha Aman Karen Tessa Rishi);;
    --workflows|--navigation|--dialogue|--view|--recovery|--answers|--stop|--clauses|--session)
        export SKYDIVE_VOICE_NAMES="Samantha Daniel Aman Karen Rishi Tessa"
        if [[ "$1" != --workflows ]]; then
            export SKYDIVE_VOICE_NAMES="Samantha Aman Daniel"
            export SKYDIVE_SPOKEN_SET="$PWD/.build/speech-work/${1#--}"
        else
            export SKYDIVE_SPOKEN_FLOWS="$PWD/.build/speech-work/flows"
        fi
        "${offline[@]}" python3 - <<'PY'
import json, os, pathlib, re, subprocess

spoken = os.environ.get("SKYDIVE_SPOKEN_SET")
root = pathlib.Path(spoken or os.environ["SKYDIVE_SPOKEN_FLOWS"])
fixture = pathlib.Path("Tests/SkydiveCoreTests/Fixtures") / (f"spoken-{root.name}.json" if spoken else "workflows-spoken.json")
cases = json.loads(fixture.read_text())
recovery = root.name == "recovery"
for index, task in enumerate(cases):
    if not spoken and not re.fullmatch(r"V\d{3}", task["id"]):
        raise ValueError("Expected a numeric voice fixture identifier")
    phrases = task["turns"] if recovery else [task["phrase" if spoken else "request"]]
    voices = [task["voice"]] if recovery else os.environ["SKYDIVE_VOICE_NAMES"].split()
    for voice in voices:
        folder = root / voice
        folder.mkdir(parents=True, exist_ok=True)
        for turn, text in enumerate(phrases):
            stem = f"{index}-{turn}" if recovery else str(index) if spoken else task["id"]
            audio = folder / (stem + ".aiff")
            if audio.exists() and audio.stat().st_mtime >= fixture.stat().st_mtime and audio.stat().st_size:
                continue
            staging = audio.with_suffix(".partial.aiff")
            subprocess.run(["/usr/bin/say", "-v", voice, "-o", str(staging), "--", text], check=True)
            staging.replace(audio)
PY
        if [[ "$1" == --answers ]]; then
            export SKYDIVE_TEST_ENGINE="$PWD/.build/release/SkydiveEngine"
            replay spokenScreenAnswers
        fi
        [[ "$1" != --recovery ]] || replay nanoSpokenRecovery
        [[ "$1" != --workflows ]] || replay spokenWorkflows
        replay spokenIntentReplay
        ;;
    *) echo "usage: $0 [--extra|--directions|--workflows|--navigation|--dialogue|--view|--recovery|--answers|--stop|--clauses|--session]" >&2; exit 2;;
esac
generate() {
    local file="$dir/$voice/$1.aiff" speech="$2"
    shift 2
    [[ ! -s "$file" ]] || return 0
    "${offline[@]}" /usr/bin/say -v "$voice" "$@" -o "$file.partial.aiff" -- "$speech"
    mv "$file.partial.aiff" "$file"
}
for voice in "${voices[@]}"; do
    mkdir -p "$dir/$voice"
    if [[ "${1:-}" == --directions ]]; then
        for direction in up down; do
            generate "Scroll $direction" "Scroll $direction"
            generate "Scroll the page $direction a little" "Scroll the page $direction a little."
            for prefix in "Don't" "Do not"; do
                generate "$prefix scroll $direction" "$prefix scroll $direction." -r 203
            done
        done
    else
        while IFS= read -r phrase; do generate "$phrase" "$phrase"; done < Tests/SkydiveCoreTests/Fixtures/voice-commands.txt
    fi
done
if [[ "${1:-}" == --directions ]]; then
    export SKYDIVE_DIRECTION_FIXTURES="$dir"
    replay quietDirectionReplay
fi
export SKYDIVE_VOICE_FIXTURES="$dir"
export SKYDIVE_VOICE_NAMES="${voices[*]}"
replay voiceCommandRecognition
