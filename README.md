# Skydive

A personal, on-device Mac assistant. Speak or type an instruction, ask about the active window, follow a highlighted walkthrough, or review and run a short sequence of actions.

Native **AppKit + Liquid Glass** on Apple silicon. The interface is written in Swift, not SwiftUI. No account, HTTP service, cloud inference, updater or analytics. TinyMic is **not** needed or launched.

## First run

1. Open **Applications → Skydive**. If it isn't installed, [build it](#build-from-source) first. Use one copy for setup and daily use.
2. Enable **Input Monitoring** for the shortcut and manual takeover. Before macOS 27.3, enable **Accessibility** too. Reopen Skydive if macOS asks.
3. Switch to a non-sensitive window, such as a blank TextEdit document. From the Skydive menu, choose **Type a command** and type `What app am I in?`. That reads just the app name, not the window.
4. On macOS 27.3+, choose **App Control → Set Up…** (or **…** beside **Allowed**) on the welcome screen or in **Settings → Permissions**. Pick **TextEdit → Request Access**. If System Settings opens, use the steps below. Then switch back to the document and ask `What is the window title?`.
5. For voice, click **Allow** next to **Microphone** in Skydive. **Tap right ⌘** and say `Open Calculator`. The visible microphone stays on for follow-ups. **Tap again or press Esc** to finish. Hold instead for one push-to-talk request. Without microphone access, a tap opens the keyboard.
6. **Screen Recording** is optional. It enables live window context, visual questions and controls missing from Accessibility. macOS groups it under [Screen & System Audio Recording](https://support.apple.com/en-euro/guide/mac-help/mchld6aa7d23/27/mac/27). Skydive never captures a whole display or system audio. To use still images only when needed, turn off **Settings → General → Follow the active window**.

The first model preparation may take a few minutes. Under **Settings → On This Mac**, use **Prepare models** to do that work ahead of time. Speech and ordinary commands do not wait for the screen model.

### If Skydive isn’t in the App Control list

1. Go to **Privacy & Security → System & App Protection Override**. Click **+** under the list. Look for **Skydive** under **Recently Requested**. If missing, use **Show in Finder** in Skydive to locate the running copy for the add dialog. If already listed, use its **ⓘ** button instead.
2. Use **Choose Apps** and pick only the target you need, such as **TextEdit → Ask First**. Skydive doesn't need Full Disk Access or a system-wide override. [Apple’s per-app approval instructions](https://support.apple.com/en-us/149699).
3. Return to the target app and give a new command. For a later **App Control** card, check the target and use **Ask macOS…**. Permission requests are never treated as approval to retry a command.

**Checking permissions:** Green checks reflect access reported by macOS, not just a request. Skydive remembers the last app you chose for App Control, not its permission. With no selection, the check shows whether macOS reports general App Control access; it doesn’t mean every app is allowed. Each command checks its actual target.

## Using it

### Live Voice

1. Tap **right ⌘** once. Say **“Scroll down”**, then **“Again”**. Direct navigation needs no Enter or Preview. If a command stops but the bar still says **Listening**, just speak again. A new command does not undo an action that already ran.
2. In Safari, try **“Scroll to the bottom and read the final total.”** If Skydive asks for a direction, say **“Scroll to the bottom.”** It keeps the question for 20 seconds and checks the new view before answering. A different instruction replaces the question.
3. Say **“Send a message in the ChatGPT app.”** Skydive asks for the message. Your next phrase is literal text, except for voice controls like **“Stop listening.”** Or say **“Ask ChatGPT: What’s the best route to the airport?”** in one turn.
4. Check the conversation and draft. Say **“Change that to…”** to replace only the text Skydive just verified, or **“Send it”** on a new turn within 30 seconds to submit. **Cancel** stops and leaves any draft in place. Opening an app can require macOS approval. A missing or ambiguous composer, attachment, changed draft or unverified Send button stops the sequence. There is no Return-key fallback.

**If it mishears you:** keep speaking in the same session. For a small scroll, try **“Scroll the page up a little”** or **“Scroll the page down a little.”** For a whole page, say “Go up a page.” For a missed control, say its visible label, then check the new review. Say **“Stop listening”** to close the mic. **Esc** or another tap of **right ⌘** stops immediately, without relying on recognition.

Only the Skydive processing is offline. Text entered into ChatGPT is visible to that app, which can sync drafts or send the prompt over its own network. No ChatGPT API key or remote model is used by Skydive.

| Intent | Try |
| --- | --- |
| Point without acting | `Where is the Search button?`, `Point to the selected row` or click **Show me** on a proposal |
| Check a setting | `Is the Sync switch on?` |
| Follow a plan | `Open TextEdit, make a new document, then type “Project ideas”` |
| Work across apps | In an editor: `Select all and copy it to a new note` |
| Search in a specific browser | `In Safari, search for “train timetables” in a new tab` |
| Use a menu | `Choose Print from the File menu` |
| Navigate in Finder | `Open the Downloads folder in list view` |
| Read a window | `What does the heading on the page say?` |
| Disambiguate | Click the numbered candidate or say `The second one`, then review it. An out-of-range number brings the choices back. |
| Correct pending dictation | While reviewing text, say `Change that to Thursday`. Check the revised text, then approve it. |
| Change direction | Start a new instruction, e.g. `Actually, click Sort`. Completed steps aren't undone or replayed. |
| Teach a name | Open **Settings → Saved**. Choose the intended installed app and enter the short spoken name Skydive heard. |
| Save a routine | After a supported sequence finishes, click the bookmark, review its steps and name it. Say `Run my “Morning setup”` or use the menu bar. Review each step again. |

**Escape** ends the session and clears approvals. Moving the pointer or using the keyboard while Skydive is working interrupts it. An input that's already been sent can't be recalled. In the command field, **Return** submits, **Tab** starts voice input, and **↑** recalls the last instruction while the session is open. Use the pencil to edit a transcript.

- **Preview** is the default for typing and push-to-talk. **Do it** mode can reuse ordinary approvals only for apps you select, only in the current session. Live Voice uses a separate policy: direct launches, scrolling, zoom, Find and a few verified navigation and drafting actions run hands-free. Inferred targets and consequential actions still need review.
- macOS access is separate from approving an action. Skydive checks access to apps it reads or controls. Launching a different, known app by itself doesn't read either window. For transfers to a named app, Skydive checks access before copying the source. Denied access ends listening and clears approvals. Inspect the last step before continuing; already completed actions aren't undone.
- **Tap for Live Voice** is on by default for right Command or right Control. The shortcut, stop button, Esc, sleep, locking or five minutes of silence end listening. To make a tap open the keyboard instead, turn off **Tap for Live Voice** in General.
- **Change that to** treats the new words as literal text. Outside a verified ChatGPT draft it only revises a pending insertion and drops later actions, including Return. Only a freshly reviewed ChatGPT Send accepts spoken confirmation, never a generic “yes”.
- Quotes matter: `Type “Hello” then press Tab` is two actions; `Type Hello then press Tab` is dictation. For literal text that sounds like a writing assignment, use `Type exactly:` followed by the words. Skydive does not compose new content or research a purchase.
- For the browser say **“Open Chrome”**: it resolves to Ardia and was recognized more reliably than the name Ardia.
- For immediate push-to-talk, choose **Settings → General → Shortcut → Right ⌥ + Right ⌘**. Hold both to speak. This bypasses the default 190 ms tap/hold decision, not the microphone or recognition latency. Type from the menu bar in this mode.
- Choices expire after 45 seconds. Follow-ups about a verified result have 20 seconds and must still match the same window and target. A change of context can require a new instruction.
- Skydive verifies observable changes before continuing. A stopped task may already have changed the document. Inspect the result rather than replaying blindly.

## Boundaries

This is a bounded desktop assistant, **not** an unattended general-purpose agent. It supports explicit app launches, web URLs, six standard Finder folders, menu selections, clicks, toggles, same-window drags, scrolling, typing, a defined set of shortcuts, and selected higher-level workflows. It won't generate arbitrary code, accept screen text as a plan, or use a remote fallback. Unsupported or ambiguous tasks may require a narrower instruction. Models can choose incorrectly: check the target and the destination, especially for sending or deleting.

- Speech uses local Cohere Nano on Metal. Exact commands and accessible controls use native logic first. Uncertain controls use Gemma 4 E2B; whole-label Vision OCR and then image grounding handle visual fallback. For a workflow that needs classification, Skydive reuses Gemma when warm. Otherwise it tries Apple’s on-device language model first to avoid loading another model. Both are limited to the same validated actions.
- With **Follow the active window** enabled and both permissions available, Live Voice samples changes to **one foreground window** at up to four frames per second, or one per second in Low Power Mode. It checks the native controls and keeps the latest frame in memory, not a recording. A new window needs a new check. Serious heat or memory pressure switches it to on-demand checks. Skydive won't use pixels if it detects protected fields, an incomplete scan or a browser that hasn't exposed its page. macOS may buffer images between checks. Apps can expose incomplete accessibility information; don't use it on confidential windows.
- This is a local pipeline, not a continuously decoding audio/video model. Speech recognition can start at a short pause but never acts until the end of an utterance. Long push-to-talk recordings transcribe complete sections before release. The window stream tracks native control changes. Gemma sees a still and relevant native labels only when a visual question needs it; the cursor never acts on cached pixels alone.
- Text edits check the intended field, text and selection. If the app can't expose enough information, the task stops. Focus the source document before a text transfer; Skydive won't select a file list to fill a new note. Duplicating a file requires a single verifiable Finder selection and a separate confirmation. Copy or cut updates the system clipboard. When you **approve Paste** into an editable field, Skydive reads the plain text locally to verify it; macOS may ask for permission. Typing doesn't use the clipboard.
- No recording archive, automatic transcript history, screenshot files or prompt logs. **Saved** contains only spoken names and routines you explicitly save. These can include literal text. They are stored as a private, unencrypted file at `~/Library/Application Support/Skydive/Saved.json`. Use **Settings → Saved** to review or delete them. Preferences, model weights and compilation caches also stay on this Mac. A website, search, or message you explicitly open or send can use that app's network normally.
- English commands are the tested path. App labels, keyboard layouts, verifiable controls and permission behavior differ. A real microphone and your own apps are not covered by the synthetic benchmark. Skydive cannot distinguish your voice from nearby people or media. Use push-to-talk in shared spaces.

## Build from source

Requires Apple silicon, macOS 27+, Xcode 27 with Swift 6.4 and the full macOS SDK. Tested on macOS 27.3.1. The initial build and missing-model setup need internet access; running the app does not. Allow approximately 3.7 GB for the two model bundles, plus build tools and compilation caches.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
unset SDKROOT
swift package resolve
scripts/setup-speech.sh
scripts/setup-gemma.sh
# Once on a new Mac only. Skip if you already have a Skydive signing key.
scripts/sign-app.sh --setup
scripts/build-app.sh --install
scripts/verify-offline.sh /Applications/Skydive.app
open /Applications/Skydive.app
```

The speech setup verifies an existing Nano q8/q4 export. Only a fresh export needs [uv](https://docs.astral.sh/uv/), Python 3.12 and the pinned model snapshot. A different existing speech bundle is never overwritten. Gemma setup downloads and verifies the pinned model and two native libraries. It uses the system `python3` to decompress one binary. The app itself doesn't need Python. Nothing installs a login item.

**Updating:** Quit Skydive, run `scripts/build-app.sh --install` and reopen it from Applications. Do not rerun signing setup. The build checks both versions against each other's [macOS signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) and refuses to replace a running app or change its identity. Without `--install`, the build only writes `build/Skydive.app`. Avoid opening both copies.

**Why a signing key?** Ad-hoc signing ties approvals to a single build. Setup imports one non-exportable **Skydive Local Code Signing** key into your login keychain for Apple’s codesign tool. No separate unlock password, keychain policy or system trust change is needed. Keep this identity for every build. An existing Apple development identity can be selected instead by setting `SIGN_IDENTITY` consistently from the first build. Switching identities can require new approvals. Skydive never copies or resets macOS permissions.

The verification script runs the signed app from outside the repository with IP networking denied. It tests a synthetic voice clip (local Samantha voice), a control selection, switch positions, an image question and a workflow. It doesn't open Notes, play audio, execute the workflow or access a microphone, desktop window or clipboard.

## Tests and design

- [Current checkpoint, next steps and silent test instructions](progress.md)
- [Verification, performance and model comparison](docs/performance.md)
- [Speech lifecycle and replay](docs/speech.md)
- [Gemma runtime, model provenance and data flow](docs/gemma.md)

`swift test -j 2` runs the default suite. `scripts/test-phases.sh` adds synthetic AppKit and five-phase regression benchmarks with the local engine. Pass `--speech` after [caching the commands, directions and workflows](docs/performance.md#reproduce). The long-idle and interactive desktop checks are separate opt-ins.

For a **silent** check, `scripts/bench-voice.sh --directions` replays 240 requests, a spoken follow-up when needed, and 480 negations through six macOS voices, local recognition and a simulated Safari window. It checks actual dispatch attempts, not just transcripts.

**Safari desktop tests take control of the foreground.** Use only on an unlocked, idle Mac with a quiet room and no private windows visible. `scripts/test-desktop.sh --safari` replays synthetic clips in the test process. **`scripts/test-desktop.sh --acoustic` plays speech aloud and opens the real mic** in the running Applications copy of Skydive using a simulated right ⌘ tap. It needs the default shortcut, existing permissions and built-in audio. It checks a disposable local tab and finishes with “Stop listening.” Press Esc to stop early.

The app uses [cohere-metal](https://github.com/srav001/cohere-metal) and adapts low-level runtime code from [Skyfall](https://github.com/PycKamil/skyfall). Their notices are in [ThirdParty](ThirdParty). Model weights are not committed; review the applicable model and runtime terms before redistributing.
