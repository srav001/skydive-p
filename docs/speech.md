# Local speech input

Skydive links [cohere-metal](https://github.com/srav001/cohere-metal/tree/7106cb6117c6bc922780ef7d456ee28f545f141a) directly. It uses the same Nano q8 encoder / q4 decoder export as TinyMic, not its process, preferences, database, network services or hotkey. Speech is English, on Metal. It does not use Apple's cloud dictation service.

## Setup

`scripts/setup-speech.sh` checks all four files in `~/.cache/cohere-metal/nano-q8q4` against pinned SHA-256 values. An existing mismatched export is left untouched. Only a missing bundle requires uv, Python 3.12 and the pinned [Cohere Nano checkpoint](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/tree/bb5db01cc62986c11ea68c7e141ca95a262cc35b). The exporter and requirements come directly from the pinned Git revision, not an edited checkout. The staged export is verified and promoted with an exclusive rename, so concurrent setup cannot replace an existing model. Running the app never initiates a download.

## Capture and recognition

- The app can prime Metal without microphone access. When permission exists, preparing the hardware configures AUHAL without starting a recording. Tap right Command for Live Voice; tap again or press Esc to stop. Five minutes of silence ends the session. Holding the key for 190 ms instead starts one request. Speak when the waveform appears and release to submit.
- AUHAL renders into preallocated storage. A bounded single-producer/single-consumer ring and a coalesced dispatch source keep model inference and GUI work out of the audio callback. The stream is 16 kHz mono Float32.
- A device can start at digital silence, then pick up changing low-frequency noise louder than a quiet command. Only the detector applies a 318 Hz high-pass filter. If that removes over two thirds of the energy, starting or resuming after 60 ms of quiet requires a stronger rise over background. Soft sounds can still bridge a pause; filter decay cannot prolong digital silence. This is not speaker isolation: other voices can still interrupt or trigger actions.
- The detector compares the first 5 ms with the whole first frame to distinguish a rising vowel from steady background. A clear rise above a low noise floor can start a quiet command.
- After onset, broadband noise and vowel-like frames use separate tests. Pulsing hiss must rise distinctly above background to restart the pause. A sharp “s” or “sh” can still bridge two short pauses. This changes neither the audio passed to Nano nor the normal 360 ms pause.
- Live Voice normally includes 240 ms before detection. A fixed 800 ms ring (50 KiB of samples) lets it recover a soft opening like “do not” before a louder verb. Only after a real onset does it look back for consecutive vowel-like frames above the settled noise floor. It uses the earlier onset for approval timing, stops at a full pause and clears history between utterances. Soft frames alone don't trigger an action.
- Nano gets unfiltered audio. For faint segments (peak ≥ 0.001 and < 0.05), gain is limited to 10× and a peak of 0.25. The decoder gets up to 300 ms of trailing zeros, bounded by a one-second total for short clips. Louder audio and signals below the model's silence threshold pass through unchanged. No gain or added silence is applied to the mic, speakers or endpoint detector.
- A short (≤ 1.5 s), faint live movement gets a second reading from the same local model with 300 ms of quiet context at each end. The original direction must agree with the second reading. Differing or missing directions prompt a question, not an alternative action. A pending message or unfinished condition never becomes a navigation prompt. No extra listening time is required, and the confirmed result can reuse the early check.
- The waveform uses the same audio frames, not a separate display timer. It delivers at most 30 updates per second of audio, combines queued frames and stops redrawing once the last signal has scrolled off.
- Recording limits, speech-model expiry and listening timeouts use cancelable native one-shot timers. Ending a session cancels its pending actions. Sleep, display sleep, lock and user switches end the session and request immediate model release.
- Long holds use TinyMic’s sectioning method. Beyond 35 seconds, the quietest eligible 100 ms window in the previous five seconds marks the split. One section at a time is decoded locally while recording. On release, the engine handles the tail and any failed section. Only the combined transcript can be submitted. An expired ten-minute hold discards the whole request.
- Live mode uses adaptive energy, 20 ms frames, 40 ms onset and a normal 360 ms pause. After 160 ms of quiet (240 ms in Low Power Mode) it can recognize the retained audio early. Both modes keep the same 160 ms of trailing audio so a soft ending has room on either side of a frame boundary. Only an eligible visual-model warm-up may use tentative text. Resuming speech invalidates it. A continuous utterance reaching 30 seconds is rejected, not divided into executable fragments.
- A short pause after a dependent phrase such as “If the connection drops…” must not turn the next words into a separate instruction. Skydive waits up to 900 ms of quiet for an unfinished clause. It uses the audio clock even if several parts arrive together or the decoder is busy. Each part is decoded separately. A superseded complete instruction is dropped, not joined to a new “Stop”. An adjoining fragment cannot reset the start time for Send approval. A longer pause can start a **new command**. Avoid reading instructions aloud while listening.
- Cancellation, overflow or a route/format change stops the session without submitting incomplete audio. A newer live utterance can interrupt previous work, including an in-flight decode. Live Voice permits limited direct navigation without borrowing app approvals. The only spoken approval is an explicit “Send it” for a verified ChatGPT draft, on a new turn starting at least 400 ms after its review appears and confirmed within 30 seconds. Saying “yes” or resuming that review never extends the deadline. Dictated edits require review in push-to-talk mode, even in a trusted app.
- A new trigger press cancels a pending transcription before waiting to distinguish a tap from a hold. You can move the pointer while holding the key. From release until the transcript is ready, physical input cancels the pending command, even when the main thread hasn't yet handled key-up.
- Before delivering a live result or error, Skydive drains audio already queued by the device. Regression tests delay capture notifications until an older decode finishes; the newer utterance wins, and a pending device failure prevents submission.
- **Right ⌥ + Right ⌘** is an optional hold-only trigger. It removes the single-key tap/hold decision; it cannot eliminate device latency. The waveform shows when capture is running. Typing is still available through the menu bar.
- The model warms every 900 ms only during a one-shot recording or an active live utterance under normal power, memory and thermal conditions. It unloads after 120 seconds idle, or 30 seconds under power or thermal constraints. During a memory warning, the models unload as soon as each request finishes; no early recognition or model warm-up resumes until macOS reports recovery. Serious heat also disables early recognition. A quiet live session keeps capture, not periodic GPU warm-up. New speech can reload a released model.
- No automatic transcript history or audio archive is written. The field can recall the last request until the session ends. **Saved** stores only names and routines the user explicitly approves. There is no speaker identification or acoustic echo cancellation. Background voices can trigger commands or confirm a displayed draft. Use push-to-talk where other people or media are audible.

See [live speech and long recording measurements](performance.md#live-voice-and-long-dictation-11) for the separate section, endpoint and six-voice replay results.

## Correcting a live request

- After a verified movement, say **“Again”** to repeat it. If the last few words were unclear, Skydive can ask you to say “Again” rather than treating them as a button name. That prompt preserves the original window and deadline. Saying “Yes” is not a repeat command.
- A missing direction, page step, tab, zoom, history direction, app name or control label can prompt for just that detail. The microphone stays open. Short unclear replies don't extend the original 20-second deadline. A new, complete instruction can replace the old one. Replying with a name is not persistent training.
- Try “Scroll the page up a little” or “Scroll the page down a little” for a small scroll. For a tab question, try “The previous one” or “The next one.” The examples use extra context words because the local model had trouble with “up” and “tab” at the end of short, quiet phrases.
- A scroll or browser navigation request can carry one final read-only question. A matching correction can retain that question, never a second action. The original app, window and browser document must still match. Skydive needs evidence of the movement before reading. A recovered label is looked up again and reviewed, even if it sounds like a shortcut.
- **Interrupting isn't the same as closing the mic.** Detected speech interrupts an active action before the words are known. Say **“Stop listening”** to also close the mic. If a pause request is unclear, Skydive can ask you to repeat the stop or give a new instruction instead of searching for a button. A bare “yes” does not end listening. Already-posted input cannot be undone this way. Use **Esc** to stop without waiting for recognition.
- “Type stop” and “Don't stop” are not stop commands. To use a literal cancellation as an entire ChatGPT reply, type it into the message prompt.

## Spoken app names

This is an intent correction, not a change to the acoustic model. After an unsuccessful launch, edit the spoken command, verify the resulting app and explicitly choose to remember the name. Alternatively, use **Settings → Saved**. The correction applies to spoken launch requests, not typed instructions, arbitrary dictation or a conflict with a real installed app. Skydive checks the installed identity again before relying on a binding. Saving a name does not approve an action.

The six-voice command replay matched 131/144 intents without corrections and 139/144 after teaching the profile from all six voices. This is a replay, not a held-out result. Teaching only from Samantha, Daniel and Aman improved the remaining three voices from 64/72 to 66/72. These are synthetic intent matches, not a word error rate or a claim about a physical microphone.

## Measured on this M5

Run `SKYDIVE_SPEECH_LONG_EXPIRY=1 scripts/bench-speech.sh` and `scripts/bench-voice.sh` separately, with the release toolchain. They create synthetic files using `say -o`, never play audio or open the microphone, and replay 20 ms frames in real time. The shorter run without the long-expiry flag intentionally shortens the retention timer.

| Measurement | Result |
| --- | ---: |
| Manual / live / four noisy short clips | 12/12 · 12/12 · 4/4 |
| Priming with populated Metal disk cache | 43.1 ms |
| First short command after priming | 16.8 ms |
| Warm release → transcript, 11 samples | 16.6 ms median (10.8–24.5 ms) |
| Live clip start → detected speech | 22–64 ms |
| Live clip end → transcript | 44–163 ms |
| Retained-idle test process CPU | 0.0021% of one core |
| Actual unload after session end, normal policy | 120.016 seconds |
| Physical footprint, primed / retained / unloaded | 17.7 / 166.8 / 20.8 MiB |
| Metal allocation, retained / unloaded | 576.6 / 0.7 MiB |

Clips include trailing silence, so the clip-end measurements are shorter than the configured 360 ms pause. The noisy clips test four one-word commands attenuated and mixed with deterministic broadband noise, not room acoustics. Metal resource allocations and physical memory footprint overlap; do not add them. Other warm medians ranged from 17.9 ms to 51.5 ms under different load and scheduling priority. The numbers above are from a single run at normal priority.

The command replay measured **67/72** intent matches across Samantha, Daniel and Aman. A separate run with `scripts/bench-voice.sh --extra` measured **64/72** with Karen, Rishi and Tessa. All six missed “Open Ardia”; **“Open Chrome” resolved to Ardia in all six**. Other misses involved Notes, scrolling and keyboard commands. The app does not silently correct a similar sounding name to a different application. Use “Open Chrome” or type the exact name. See [performance](performance.md) for release-to-review timing. These checks do not measure a real input device, microphone permission prompts, live switching of hardware, room noise or the user's accent.

For multi-step requests, `scripts/bench-voice.sh --workflows` runs those same six voices through Nano and a simulated desktop. It decodes whole files, not live frames. It checks the full action sequence, including the words to insert, with exact and punctuation-insensitive results reported separately.

`scripts/bench-voice.sh --session` instead keeps a live stream open across simulated Safari, Finder and TextEdit, checks the active app after every turn and records first-try misses even when a spoken retry succeeds.
