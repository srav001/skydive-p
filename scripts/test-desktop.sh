#!/bin/bash
# Opt in on an unlocked, idle Mac. Existing permissions only. The default
# target is a disposable AppKit app. --safari opens a tab with two local pages.
# --textedit moves the caret in a disposable, unchanged text document.
# --acoustic is the only option that plays speech and opens the real mic.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -d /Applications/Xcode.app/Contents/Developer && -z "${DEVELOPER_DIR:-}" ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
unset SDKROOT SKYDIVE_ACOUSTIC_VOICE
umask 077
configuration="${CONFIGURATION:-release}"
args=(--disable-automatic-resolution -c "$configuration" -j 4)
case "${1:-}" in
    "") ;;
    --live|--safari|--textedit|--acoustic)
        voice="${SKYDIVE_TEST_VOICE:-Samantha}"
        [[ "$voice" == Samantha || "$voice" == Daniel || "$voice" == Aman ]] || { echo "Choose Samantha, Daniel or Aman" >&2; exit 2; }
        export SKYDIVE_LIVE_DESKTOP="$PWD/.build/speech-work/desktop/$voice"
        mkdir -p "$SKYDIVE_LIVE_DESKTOP"
        phrases=("Scroll" "Down" "Scroll down" "Again" "Scroll up" "The other way"
                 "What is the project code" "Go to the top of the page")
        [[ "$1" == --acoustic ]] || phrases+=("Keep scrolling" "Scroll all the way down")
        if [[ "$1" == --safari || "$1" == --acoustic ]]; then
            phrases+=("Go back a page" "Which train is on time" "Go forward a page"
                      "Scroll to the bottom then read the project code" "Scroll to the top then read the project code"
                      "Go back a page then tell me which train is on time" "Go forward a page then read the project code")
        fi
        case "$1" in
            --acoustic) export SKYDIVE_ACOUSTIC_VOICE="$voice"; phrases+=("Check Cabin lights" "Stop listening") ;;
            --safari) phrases+=("Move down a little" "Go to the very top of this page" "Take me to the bottom please"
                                "Move the page up a bit" "Take me back to the start of the page"
                                "Scroll down half a screen" "Scroll up half a screen" "Scroll down as far as you can"
                                "Jump to the beginning of this web page" "Go back a page then go forward a page"
                                "Down a little" "Down a bit" "Up a little" "Up a bit") ;;
            --live) phrases+=("Which flight is delayed" "When does the bus leave") ;;
            --textedit) phrases=("Go to the end of the document" "Go to the beginning of the document"
                                  "Move to the end of the line" "Move to the start of the line"
                                  "Select to the end of the line") ;;
        esac
        for phrase in "${phrases[@]}"; do
            /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))' \
                /usr/bin/say -v "$voice" -o "$SKYDIVE_LIVE_DESKTOP/$phrase.aiff" -- "$phrase."
        done
        if [[ "$1" == --safari || "$1" == --acoustic ]]; then
            export SKYDIVE_SAFARI_TEST=1
            exec swift test "${args[@]}" --filter safariDesktopFixture
        fi
        if [[ "$1" == --textedit ]]; then
            export SKYDIVE_TEXTEDIT_TEST=1
            exec swift test "${args[@]}" --filter textEditDesktopFixture
        fi
        export SKYDIVE_TEST_ENGINE="${SKYDIVE_TEST_ENGINE:-$PWD/.build/$configuration/SkydiveEngine}"
        ;;
    *) echo "usage: $0 [--live|--safari|--textedit|--acoustic]" >&2; exit 2 ;;
esac
app="$PWD/.build/fixture/Skydive Fixture.app"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 6 -parse-as-library Tests/Fixtures/DesktopFixture.swift -o "$app/Contents/MacOS/Fixture"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Skydive Fixture</string>
<key>CFBundleIdentifier</key><string>local.skydive.DesktopFixture</string>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --timestamp=none --sign - "$app"
SKYDIVE_DESKTOP_TEST=1 swift test "${args[@]}" --filter nativeDesktopFixture
