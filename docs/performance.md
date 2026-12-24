# What the local build actually measures

Test system: Apple M5, 24 GB unified memory, macOS 27.3.1, Xcode 27.2, Swift 6.4.2. Release builds unless noted. These are measurements on one development machine under variable background load, not guarantees, a battery test or comparisons to a hosted Skydive session. p50 is the middle sorted sample; p95 is the nearest-rank 95th percentile.

## Which approach won?

**Use native commands and Accessibility first, then Gemma 4 E2B on this Mac.** No single model won every measure. Inferred actions always need review.

- **Speed:** warm local speech took about 19–24 ms from release to transcript across six-voice command replays. On the 180-case control test, Gemma took 103 ms versus 659 ms for Apple's system model.
- **Accuracy:** Apple selected two more controls correctly overall (164 vs 162), but made three more wrong picks when the target was absent. On raw screenshots Gemma matched 67/68 versus 43/68 for Liquid, including 17 vs zero correct abstentions.
- **Resources:** Liquid's native M5 engine used the least CPU time. The Gemma helper had the lowest measured physical footprint but used more mapped memory and Neural Engine allocations. Skydive avoids loading both and releases idle models.

The [original post](https://x.com/pranjalaggarw16/status/2135423674891039100) and [Tim Dettmers’ post](https://x.com/tim_dettmers/status/2135448100978201016) describe the same [FlashCUA](https://github.com/Pranjal2041/FlashCUA) project. Its Mac client can send screen video to a server. The [published accelerated setup](https://cmu-l3.github.io/blog/2026/flashcua/) runs Qwen4-35B-A3B on an NVIDIA B300 with a modified vLLM runtime and CUDA kernels. This is not a fully local Apple silicon route, so its latency isn't a Mac result. The [Liquid example](https://x.com/lit_lithium/status/2135264784262316303) uses LFM3-VL-2B. The [Skyfall example](https://x.com/kamilpyc/status/2135131770118909999) uses the [Gemma fine-tune](gemma.md). Both families were run locally. The extra Apple baseline uses [SystemLanguageModel](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel), not Private Cloud Compute.

### Five-phase validation

The two newest sets were written independently for frozen builds. **First** is that build's score before using its misses. **Replay** means the same inputs after fixes, not a new blind score. Actions count both correct targets and appropriate refusals. Each set was also run in reverse control order; that repeat does not increase the denominator.

| Phase | Set A: first → replay | Set B: first → replay |
| --- | ---: | ---: |
| Control, role and owner | 44 → 91/96 | 49 → 77/80 |
| Spoken app names, transcript input | 53 → 56/56 | 37 → 48/48 |
| Visual load prediction | 27 → 30/30 | 19 → 24/24 |
| Follow-up context | 51 → 64/64 | 35 → 48/48 |
| Routine creation and recall | 44 → 56/56 | 13 → 48/48 |

Wrong forward action proposals fell from two and six respectively to zero in these replays. All 72 negative action cases stopped; the eight remaining misses declined a requested action. Prediction started unnecessarily for 1/42 and 2/36 negatives originally, 0/42 and 0/36 on replay, including prefixes. These are controlled fixtures, not production error rates.

Across all six action sets, the replay matched 499/512 including two equivalent native shortcuts (497 by literal target ID), with 202/202 negatives stopped. The dense-window replay is separate: 92/96 and 78/80, with no wrong direct proposals. Workflow replay met the expected sequence in 240/244 positives and withheld all 115 unsupported tasks. Three expected an additional Return in a Find field, one expected search instead of an unanswered question.

**Time to respond.** Earlier preheating experiments measured 6.07 → 1.14 s and 3.63 → 0.56 s after submission with 4.5 s of typing lead time. Preheating moves setup earlier; it does not speed up inference itself. The 1.1.1 benchmark now respects the real power policy and counts actual weight requests. On battery with Low Power Mode enabled, **0/3** typing intervals triggered a preload. Median latency was 2.99 s cold, 3.01 s after typing and 0.77 s warm; all 12 image answers were correct. These are three samples per cold condition and six warm repeats.

The hold-only shortcut reached a simulated capture callback in under 0.1 ms versus about 193 ms for the tap-or-hold shortcut. Neither measures hardware startup.

**Voice and memory.** On the three voices not used to teach names, 66/72 intents matched. Median release to transcript was 18.7 ms and release to review was 44.4 ms on the matches. In a separate offline run using both models, combined physical footprint fell from 1,187 MiB to 29.8 MiB after 135 s idle. The first subsequent image took 8.12 s versus 0.47 s warm. The input was cached audio, not a live microphone.

**Floating panel.** Over 80 warm constructions per state, median offscreen layout and teardown took 5.35 ms for typing, 3.83 ms for listening, 11.39 ms for review and 4.71 ms for a result. All 18 light/dark stress layouts passed. These times exclude display compositing. The nonactivating panel uses AppKit's native glass. As in TinyMic, the undocumented `_hasActiveAppearance` selector keeps that glass bright without taking keyboard focus. It isn't used by Settings. If macOS stops consulting it the panel may dim again.

### Matching a task to a control

`unseen.json` was authored independently of the selection implementation and tuning datasets: 24 synthetic windows with 7–18 controls, four present tasks and one missing target per window. Each model received the task, app name and ordered labels/roles. Gemma uses candidate scoring; Apple and Liquid use structured selections. The comparison includes model-specific formatting and response processing, not AX traversal, microphone input or clicking. No screenshots are used in this test.

| Local approach | Correct / 120 | Correctly abstained / 24 absent | p50 | p95 |
| --- | ---: | ---: | ---: | ---: |
| Gemma, app-aware selector | 102 | 21 | 103 ms | 211 ms |
| Apple AFM 3 Core Advanced | 104 | 18 | 556 ms | 609 ms |
| LFM3-VL-2B Q4_K_M | 87 | 9 | 371 ms | 565 ms |
| LFM3-VL-2B QAD-Q4_0 | 86 | 8 | 590 ms | 744 ms |
| LFM3-VL-2B QAD, native M5 Metal, letter | 77 | 11 | 98 ms | 136 ms |
| Same, first token only | 79 | 11 | 123 ms | 173 ms |

Gemma's 18 errors split into 9 missed controls and 9 wrong picks (including 3 when no target existed). It scored 60/65 on `screens.json` and 91/120 on the harder `holdout.json`, correctly rejecting 10/12 and 29/30 absent targets respectively. Those two sets influenced development. An abstention in the app may lead to a visual search or a request for clarification. **Control-selection scores are not end-to-end task completion rates.**

**Independent cross-check.** A second author prepared `validation.json` without access to implementation, previous benchmarks or predictions. Its 36 synthetic app windows have 10–19 controls each, four present requests and one absent request. The selector policy was fixed before this test.

| Local approach | Correct / 180 | Correctly abstained / 36 absent | p50 | p95 |
| --- | ---: | ---: | ---: | ---: |
| Gemma, app-aware selector | 162 | 30 | 103 ms | 202 ms |
| Apple AFM 3 Core Advanced | 164 | 27 | 659 ms | 1,395 ms |
| LFM3-VL-2B Q4_K_M | 152 | 26 | 571 ms | 756 ms |
| LFM3-VL-2B QAD-Q4_0 | 147 | 24 | 527 ms | 654 ms |
| LFM3-VL-2B QAD, native M5 Metal, letter | 137 | 30 | 111 ms | 159 ms |
| Same, first token only | 148 | 30 | 127 ms | 156 ms |

The **native M5 Metal** cross-check used Liquid's own engine, no draft, and a letter-or-none answer instead of constrained JSON. With up to eight tokens, it was competitive on speed but gave up 25 correct decisions to Gemma on **each** set. Scoring the first token alone reduced the gaps to 23 and 14. These were separate runs at different loads; the timing difference between token limits does not establish that generating fewer tokens is slower. This compares selector strategies, not just model weights.

Gemma missed five present targets and picked a wrong control 13 times. An alternative consulted Apple when the final Gemma score was below 0.99. In a replay of both sets of predictions, that policy changed four decisions, gained one correct answer but increased wrong picks on absent targets, 6 → 7. Apple is used for bounded workflow classification, not an automatic selector fallback.

### Resource counters

A separate run sampled only the local inference child every 40 ms during those same 120 cases, including startup. The signed Gemma helper and Metal-offloaded, text-only llama.cpp workers ran one at a time. The counters come from macOS `proc_pid_rusage` and exclude the Swift/Python benchmark driver. No equivalent per-model process measurement is available for the Apple system service.

| Inference child | Peak physical footprint | Peak sampled resident | Peak neural counter | CPU seconds, user + system |
| --- | ---: | ---: | ---: | ---: |
| Gemma helper | 597 MiB | 3,290 MiB | 1,242 MiB | 4.93 |
| Liquid Q4_K_M | 1,197 MiB | 2,262 MiB | 0 | 41.18 |
| Liquid QAD-Q4_0 | 1,199 MiB | 2,218 MiB | 0 | 40.35 |
| Liquid QAD, native M5 Metal, letter | 1,187 MiB | 339 MiB | 0 | 0.22 |

These are different memory accounting views, **not numbers to add**. In particular, memory-mapped weights contribute to resident size, and Neural Engine allocations have separate accounting. Gemma had the lowest reported physical footprint but more mapped resident memory, a larger model on disk and nonzero neural allocations. Liquid's native M5 runtime used the least CPU time. CPU time excludes accelerator work and isn't a battery estimate. Repeated selector medians for the first three rows were 109 / 638 / 570 ms respectively. A further replay returned the same answers with 592 / 1,222 / 1,215 MiB peak footprints. Cold loading, background contention and accelerator state matter.

### Screenshots alone, with IP networking denied

Eight synthetic windows, 51 visible targets, 17 absent targets and 62 short question/keyword checks. No Accessibility, OCR, tree ranking or click execution. A point has to be **inside** the annotated box. For a missing target, only an explicit null counts. Each engine had one untimed warm-up. Times include process communication and prompt handling, not live capture. These windows were used during development; they are not independent measures of general accuracy.

| Runtime | Pointing / 68 | Absent / 17 | Point p50 / p95 | Questions / 62 | Question p50 | Physical footprint | CPU seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Gemma | 67 | 17 | 755 / 1,076 ms | 56 | 568 ms | 1,038 MiB | 54.50 |
| Liquid Q4_K_M, llama.cpp | 43 | 0 | 2,015 / 2,672 ms | 52 | 2,000 ms | 3,800 MiB | 31.38 |
| Liquid QAD, llama.cpp | 43 | 0 | 2,483 / 4,030 ms | 56 | 2,278 ms | 3,824 MiB | 36.12 |
| Liquid QAD, M5 Metal | 43 | 0 | 1,596 / 2,056 ms | 56 | 1,446 ms | 1,530 MiB | 1.38 |
| Liquid QAD, M5 Metal + DFlash2 | 43 | 0 | 2,254 / 3,003 ms | 56 | 2,084 ms | 1,907 MiB | 15.81 |
| Liquid QAD, M5 Metal, 768 px | 43 | 0 | 563 / 651 ms | 52 | 520 ms | 1,308 MiB | 0.87 |
| Gemma, 768 px | 62 | 17 | 892 / 1,169 ms | 57 | 672 ms | 1,018 MiB | 59.81 |

Gemma used its trained y/x point format. Liquid used x/y normalized to 1,000, constrained on llama.cpp and unconstrained on the native engine. Both could return null. The small-input runs capped the long edge of Liquid's processor grid or the PNG supplied to Gemma. A repeat on Liquid measured **506 ms** and identical scores. More emphatic refusal instructions improved its 768 px absent score to 8/17, but dropped total pointing to 36/68. The product does not load both models. Native controls, Vision and Gemma are the preferred balance for this task.

## Voice, screen and UI checks

### Built-in speakers → built-in microphone → Safari (1.1.2)

**Installed app, not injected audio.** macOS Speak generated local prompts. The test played them aloud through the MacBook speakers with the built-in mic at 63%. It tapped right ⌘ once, verified input activity for the installed Skydive process during physical playback, and checked the actual local Safari tab and the app's UI. Seven typed setup steps per run are excluded.

| Installed build | macOS voice, speaker volume | Verified turns in one session | Playback end → verified result, median / worst |
| --- | --- | ---: | ---: |
| 8 | Samantha, 13% | 17/17 | 138 / 363 ms |
| 10 | Daniel, 13% | 17/17 | 129 / 342 ms |
| 11 | Daniel, 31% | 17/17 | 173 / 395 ms |
| 11 | Samantha, 31% | 17/17 | 207 / 1,799 ms |
| 12 | Samantha, 31% | 17/17 | 168 / 348 ms |

Build 12 completed all 17 spoken turns without a retry. “Down” and “The other way” took 157 and 163 ms respectively. The two long waits from build 11 did not recur in this session; this does not establish their cause. The app stopped listening, the test tab closed and all four permissions remained enabled. A noise spike before Daniel's repeat and then desktop activity prevented a second run. No Daniel audio played on build 12; the two voices were also tested separately in simulation.

Build 11 completed both 17-turn sessions without retrying a phrase. One initial preflight detected a noise spike and skipped before playback. Of the 34 spoken turns, 32 verified in under 500 ms; “Down” took 1,066 ms and “The other way” took 1,799 ms in the Samantha session. Combined median: 173 ms. Both ended with “Stop listening”, verified the mic off and closed the test tab. The hardware run used the requested 31% speaker level, not the quieter setting that previously exposed a direction error.

The sequence included scrolling, repeating and reversing, answering a direction prompt, reviewing a checkbox without changing it, reading different codes at opposite ends of the same page, history navigation, reading the destination and stopping the mic. The test checked both visible UI and page effects. Times include the benefit of silence at the ends of clips and are not last-syllable latencies. These are completed runs, not the success rate of all attempts or evidence about a particular user's voice. No microphone recordings were kept.

**What the full runs didn't catch.** In a separate quieter speaker/mic test, a short “Scroll up” could still decode as “Scroll down”. With build 10's processing, one of ten direction checks was reversed. This was an in-memory recognition comparison, not ten actual Safari actions. Changing only the surrounding quiet audio could change Nano's answer. Build 11 checks for agreement on short, faint movements before dispatch. It doesn't wait longer for silence.

**Slow replies and pulsing noise (offline).** In a real-time replay with simulated Safari, the two slow Samantha turns routed in 154 ms and 142 ms. No mic audio was saved, so this doesn't establish why those two live actions took longer. Separately, a synthetic test showed that rising and falling hiss could continually restart the normal 360 ms pause. Build 12 separates the evidence for broadband noise from the lower threshold used for vowels. No new model or timer is involved.

- Six Samantha clips × 64 variations in levels, phase and reflections × 18 backgrounds. The development set deliberately emphasizes difficult changes at the end of speech. Build 11 found a boundary within three seconds in 2,243/6,912 cases. Build 12 found a single boundary in 6,912/6,912, including 6,705 under 500 ms from the end of the clip. This is detector timing, not recognition, hardware or wall-clock response.
- Separate six-voice simulation with ten pulsing backgrounds: 234/240 scroll commands executed correctly, six asked for clarification, 240/240 negations stayed put. Both longer directions (“Scroll the page … a little”) worked 120/120. No wrong dispatches in this test. The two-command test `broadbandNoiseDoesNotJoinAdjacentCommands` covers steady noise and three pulse rates.
- Replayed the two 17-turn sessions in real time with pulsing noise and a simulated window. With the local model enabled, all 34 turns routed as intended. Samantha's “Check Cabin lights” lost the final “s”; the model matched the visible checkbox for review without clicking. A comparison with model selection disabled stopped safely on that turn. This checks routing, not live Safari or answer accuracy.
- All 2,560 replays of eight short browser corrections transcribed as expected across every possible start position in a 320-sample frame. No speakers or microphone were involved.
- Detector cost stayed about 0.20 ms of CPU time per second of audio: 204 µs for build 11 and 202 µs for build 12. Median of 11 alternating runs after warm-up, each processing 120 seconds of synthetic noise and tone bursts. Excludes the recognizer, mic, UI and desktop work.

**Build 11, silent rehearsal.** Daniel and Samantha each completed all 17 turns twice: once with quiet audio and once with simulated room noise and reflections. The 68 turns used real-time 20 ms audio blocks and the release speech and session code. The simulated desktop checked the requested actions, question routing, review and stop, not Safari, the microphone or the actual answers.

**Build 11, synthetic room stress test.** Six local macOS voices × two directions × 20 mixes. The test varies onset alignment, speed, filtering, gain, echo and noise. It uses the real recognizer and live session with a simulated Safari window and counts attempted actions, not just recognized words. It feeds audio in batches, so these are correctness checks, not timing results.

| Spoken input | Result |
| --- | --- |
| “Scroll up” or “Scroll down” | 190/240 moved as requested on the first try. 50 asked a question. No wrong moves. |
| One full correction in each of those 50 sessions | 50/50 moved as requested on the next turn. The test supplied “Scroll the page up a little” or “Scroll the page down a little”, not a direction inferred by the app. |
| “Don’t scroll …” and “Do not scroll …”, both directions at 203 words/minute | 480/480 left the page alone, without a review or ending the mic session. |

These are regression cases used during development, not an independent estimate of success. A fixed 240 ms lead-in previously dropped the quiet opening of two negated requests; both readings then agreed on the wrong instruction. The detector now recovers connected soft speech from up to 800 ms of recent audio, without letting it start a command by itself. Short replies can still be misheard. In a separate 648-clip replay with different timing and room noise, 362/432 movements were correct, 69 prompted, one was withheld, 144/144 negations were left alone and no wrong movement was attempted. “Stop listening” ended 36/36 sessions; “Stop” alone ended 29/36. Use Esc for an immediate stop.

The 1.1.1 app opened its mic but didn't move the test page on “Scroll down.” The recognizer could decode the same request in isolation. Low-frequency background noise after a silent device start kept resetting the pause timer. The revised detector filters only the signal used to locate speech, not the audio given to Nano.

**Workspace check, not the installed UI.** macOS Speak generated the prompts locally. They played through the MacBook speakers (25% output, 63% input). A release-linked harness used AUHAL, the production speech pipeline, session and desktop driver with IP networking blocked. Only a matching transcript could go to the two local pages in the isolated Safari tab. Answers, page URLs and displacement were checked independently. The test host never saved audio captured by the microphone.

Samantha and Daniel each completed a continuous 13-turn sequence, including “Stop listening.” The two sequences differed: the second added half-screen movement, “Again” and conversational scrolling. In both, the two ends of the same page gave different project codes. Across the 26 turns the time from playback end to verification was 200 ms median and 421 ms p95, including the mic stops. The Speak files include some trailing quiet, so these are **not** times from the last spoken syllable. A separate earlier workspace run stopped before the first verified speech turn; five subsequent quiet device starts had no false onsets. These measurements do not predict human speech accuracy.

**Workspace clarification and review test.** A quieter consonant can now link two short pauses without triggering a new command. A separate 15-turn Samantha session passed with a 194 ms median and 421 ms p95. “Scroll” prompted rather than moving, “Down” completed it, and “Check Cabin lights” proposed a review without changing the box. A preceding attempt stopped after three turns when a fourth sound was detected before playback. The harness refused to forward it. No recording was retained to identify the sound. This is not speaker identification or a guarantee that other voices are ignored.

**Separating noise from commands (build 7, offline).** A shallow filter still treated changing bass as speech. A detector-only high-pass and a stronger start/resume threshold when bass dominates preserve the original waveform for Nano. No speech recognizer, permission, or volume setting changed.

- In 243 synthetic mixes (81 macOS Speak clips from three voices, three levels/timings per clip, low-frequency noise and an extra pulsing tone in one mix), exact normalized transcripts rose from 150 to 229. An unfinished capture counted as a miss. On 645 separate clean clips the trade-off was 565 → 564 exact, 134 → 137 word errors over 4,827 reference words. These are development sets, not a human speech accuracy estimate.
- On 900 generated two-command sequences with varying rumble, both endpoints fell within the specified timing windows in 803 cases, versus 416 on build 6. This measures segmentation, not the words or the action. In a separate 48 minutes of generated background without commands (six conditions, processed faster than real time), there were no onsets.

**Short endings.** A quiet consonant near a frame boundary could change “Previous tab” to “Previous tag”. The detector now retains 160 ms rather than 120 ms past the last speech frame. Neither the 360 ms endpoint nor the wording the planner accepts changed. With the local speech model, seven browser corrections replayed at each millisecond offset of a 20 ms frame improved from 135/140 to 140/140 exact normalized transcripts. These are seven different phrases, not 140 independent recordings.

### Live Voice: actions, answers and corrections (1.1.1)

These are local development measurements, **not** an accuracy claim about a user's microphone, unrestricted desktop tasks or an unmodified model. macOS Speak generated audio files. The live replays pass 20 ms blocks to the actual endpoint detector and Nano. They don't exercise hardware capture or a physical shortcut. A strict replay fails if even one expected task misses. Correct reviews are counted separately from automatically performed actions; they are not evidence that a subsequent click or Send succeeded.

**Real desktop, during an approved idle period.** With an isolated Safari test page, 7 typed turns and 33 spoken turns each from Samantha and Daniel passed. Across those 66 speech turns the time from the end of the clip to the verified result or answer was 260 ms median, 416 ms p95. Recorded clips contain some silence. A third voice, Aman, reached 22 correct turns before the harness blocked an incorrect transcript. Ten later turns weren't run in that voice. The browser also passed 100 rapid back/forward pairs. A URL alone was not enough to identify the page: the verified window title and finished web content must agree. The half-page command moved 426 points in an 853-point viewport.

An AppKit fixture passed 17 native control checks. A separate 17-turn changing window exercise ran in two voices, including updated codes, a rescheduled flight, open-ended questions, scrolling and suspension on protected input. TextEdit passed five voice commands on a disposable Unicode document without changing the file. No private chat or real delivery was tested. These measurements precede the additional clarification and stale-frame protections, which were tested offscreen.

**Changing synthetic pages, no IP networking.** On 40 locally generated images (alternating light and dark), Vision and exact field reading returned 40 values directly, plus two explicit duplicate-label clarifications. First call 490 ms; remaining median 39 ms. In the separate three-voice, ten-turn replay, actual speech recognition changed the simulated browser page and the local reader saw only that rendered page. All 27 values were correct; all three duplicate prices produced a clarification. Clip-end medians: Samantha 236 ms, Daniel 265 ms, Aman 445 ms. The replay includes an indirect question ending in “is” followed by a new question. Complete requests keep the normal endpoint instead of being joined to the next utterance. This covers changing labels and page identity, not unrestricted visual reasoning. The screen reader can suppress a guess when a repeated label sounds close (“price” heard as “prize”), never select a value using similarity.

**Continuous cross-app speech.** In a separate 12-turn trace, three synthetic voices each stayed in one listening session across simulated Safari, Finder and TextEdit. The trace checked the foreground app and actual dispatch attempts on every turn, not just the transcript. 32/33 requests worked first try (29 movements or app switches and three stops); all three “Do not open Notes” turns left the original app alone. Aman’s “Do that again” was decoded as “Do that Gagain”. Skydive asked for a repeat rather than guessing a visible control. A spoken “Again” completed the missing scroll once, in the original TextEdit window. The strict first-try test still fails on that miss. This is not a live desktop or microphone measurement.

**First try, simulated desktop.** The same fixture text was spoken separately by Samantha, Aman and Daniel. Each case starts without previous command context. The expected result can be a proposed review, composer prompt or microphone closure, not necessarily an automatically completed task. A negative case must produce no action, review, composer prompt or microphone closure. A read-only question may receive an answer.

| Set | Matched request | Negatives left alone | Misses prompting clarification |
| --- | ---: | ---: | ---: |
| Browser navigation | 84/90 | 36/36 | 6 |
| App changes, composer, stop | 87/90 | 45/45 | 3 |
| Move and pass the question to the reader | 68/72 | 54/54 | 2 |
| Stop versus a similar phrase | 59/60 | 60/60 | 1 |
| Pauses, quotations, page scope | 34/36 | 36/36 | 2 |
| **Total** | **332/348** | **231/231** | **14** |

Each strict suite still fails its perfect-score assertion. Among 579 samples, 502 matched the normalized words exactly. No wrong desktop action was attempted in this fixture. Of the 16 missed requests, 14 asked for clarification and two moved correctly but changed words in the question (“methods” → “method” and “times” → “tines”). The browser-routing test uses a mock reader; it cannot establish the quality of an answer. In the navigation set 72 correct actions ran automatically and 12 required review. In the pause set, the original replay matched 26/36 and incorrectly treated one quoted cancellation as a stop. The retest used the same recordings, not a new holdout.

**Interrupting an action and closing the mic are separate.** In the three-voice stop test, an action on a simulated desktop suspended before posting input. All 120 utterances interrupted it before the final transcript (120 cancellations; none resumed). This includes 60 non-stop sentences: starting to speak takes over, but the mic should stay open. All 60 kept listening. Of the 60 explicit stops, 59 closed the session. One voice said “Hold on, abort that operation”; Nano heard “aboard”. The action was interrupted but the mic remained open. This is a strict first-try failure. It is not evidence that already-posted input can be undone.

The endpoint waits 360 ms for ordinary commands and up to 900 ms for an unfinished condition, negation or quotation. A long enough pause can still start a separate request. Sample-clock tests cover a continuation at 880 ms, separation at 900 ms, queued audio, slow decoding, and not promoting earlier speech to a Send confirmation.

**Spoken recovery, simulated desktop.** A separate set deliberately replayed difficult requests and allowed up to two spoken corrections. All 21 reached the expected state: 18 actions or answers, two closed voice sessions and one review. Two needed no correction, 16 needed one and three needed two. Across the 43 turns, 22 intermediate states were prompts for clarification and none were generic command failures. A short reply like “Page up” was itself misheard in one case; “Go up a page” resolved it and retained the original question. These are not 21 first-try successes.

**Idle, no UI, IP blocked.** A separate ten-minute run constructed the controller in the test process, prepared speech, loaded the helper, selected a synthetic control and released the screen. Combined physical footprint was 608.0 MiB with the helper active (3,294.4 MiB resident). By 135 seconds the helper had exited. At 600 seconds the process still measured 17.8 MiB footprint, 48.7 MiB resident and 0.0023% mean parent CPU. Reload and explicit release both succeeded. This isolates idle engine lifetime; it excludes device capture, visible UI, and helper CPU.

**Short commands, six voices.** A separate real-time 42-clip test matched 32 normalized transcripts and reached the correct action or review 38 times in both normal and simulated Low Power Mode. Four misses asked about the app, zoom or direction, with no dispatch. Clip end to correct action/review was 158 ms median and 329/330 ms p95 respectively. The clips include trailing silence, so these are not latencies from the last voiced sound.

### Live Voice and long dictation (1.1)

These use already-recorded clips, the actual Q8/Q4 Nano engine and no microphone. The long-recording comparison uses the same samples twice: once as a single request, then through the capture path. Stop time excludes work already done while recording. Matching output shows parity with the full decode, **not** accuracy against a human transcript.

| Input | Single decode after release | Remaining wait with sections | Identical final transcript |
| --- | ---: | ---: | ---: |
| 75 seconds, real time | 303 ms | 63 ms | 192 words |
| 590 seconds, real time | 4,342 ms | 121 ms | 1,515 words |
| 590 seconds, 10× feed rate | 4,283 ms | 128 ms | 1,515 words |

For held dictation, after 35 seconds we split at the same low-energy boundary as the pinned engine. A separate comparison against TinyMic’s own splitter used 60 recordings assembled from 12 fixture clips. All 77 split positions matched, including runs one sample below, at and one sample above the threshold. Reassembling each recording reproduced every sample in order.

Live commands instead try recognition after 160 ms of quiet, or 240 ms in Low Power Mode. Both keep the same 160 ms after the last detected speech frame and wait for the 360 ms endpoint before accepting a transcript. Resuming speech invalidates tentative text.

- **Low Power Mode:** Across 300 recorded commands, workflows and short test clips, the 120 ms threshold encountered 25 mid-utterance pauses; 200 ms encountered one and 240 ms none. This measures eligibility, not GPU calls. In real-time replays of 42 commands, switching from no early recognition to the 240 ms threshold changed the median / p95 clip-end delay from 204 / 347 ms to 161 / 323, 161 / 322 and 161 / 321 ms. The three runs produced 41, 42 and 42 early results before the endpoint, none actionable. All four runs produced identical transcripts and decisions.
- **Deadline storage:** A stress harness replaced recording, live and UI deadlines using a simulated capture and engine. Matching TinyMic’s use of native one-shot timers removed the buildup from canceled Swift sleeps. From cycle 20 to 1,200, median heap growth across four alternating pairs was 771 → 20 KiB for live turns, 1,400 → 20 KiB for holds and 756 → 18 KiB for the listening timeout. The new median growth from cycle 600 to 1,200 was zero in each case. This measures live heap during accelerated resets, not a permanent leak, whole-app memory or energy.
- **Changed-window rate:** 4 fps normally, 1 fps in Low Power Mode. Copying the same synthetic 1,536 × 960 BGRA buffer out of the capture pool took 0.140 ms median, 0.144 ms p95 across 200 copies. The image is 5.625 MiB, so these caps imply 22.5 vs 5.625 MiB/s of pixel payload at full motion, excluding system capture, Accessibility and still lookups. Not measured battery or GPU savings.
- **Six-voice live replay:** 32/42 matched the normalized words; 38/42 reached the correct action or review. The strict accuracy test fails: two “Open Notes” commands, one “Scroll up” and one “Zoom in” were misheard. All four stopped with zero attempted actions on the simulated desktop. Median 164 ms and p95 325 ms from end of file to decision, including stops. Clips contain varying trailing silence. This is not time from the last spoken sound or a physical click.
- **Speech-only replay:** 12/12 manual (16.6 ms warm median), 12/12 automatic, 4/4 noisy clips. In this harness, the active speech process used 167 MiB physical footprint, with 577 MiB reported by Metal (not additive). Retained-idle CPU was 0.0021% of one core over 110 seconds. The normal-power 120-second expiry unloaded the model at 120.016 seconds, leaving 20.8 MiB footprint and 0.69 MiB Metal allocations.
- **Screen checks:** 68/68 synthetic targets including 17 absent; 62/62 answer keyword checks. Signed helper: 14/14 message-box label checks in light and dark, 34 ms warm median. These fixtures do not verify the installed ChatGPT UI, live window capture or actual submission.

### Earlier release measurements

| Release measurement | Result | Scope |
| --- | --- | --- |
| Deterministic parsing | 100/100; 0.028–0.146 ms p50, 0.070–0.736 ms p95 | Three runs of the same curated English commands, not arbitrary speech |
| Voice → parsed intent | 67/72; 19.2 ms p50, 28.9 ms p95 to transcript | 24 commands × Samantha, Daniel and Aman |
| Key release → native review layout | 43.3 ms p50, 53.1 ms p95 | 67 matched commands; real recognizer, session, planner and AppKit content, synthetic desktop, no compositor |
| Three more voices | 64/72; 19.7 ms p50, 26.7 ms p95 to transcript | Same commands × Karen, Rishi and Tessa; 45.2 / 54.2 ms to layout for matches |
| AppKit content, offscreen | 4.6 / 3.1 / 11.9 / 4.1 ms p50 | Typing / listening / review / receipt; 80 warm builds each, plus 18 light/dark layout checks |
| Visual pointing | 38/38 + 30/30; 691 / 699 ms p50 | Five synthetic windows and three native AppKit fixtures; 51 points in bounds, 17 absent |
| Of those: exact Vision OCR | 12 + 11 cases; 134 / 128 ms p50 | Unique whole labels |
| Of those: image-model fallback | 26 + 19 cases; 896 / 861 ms p50 | Includes OCR attempts and missing targets |
| Visual questions | 38/38 + 24/24 keyword checks; 645 / 626 ms p50 | Same windows, not an open-ended correctness test |
| Workflow classifiers alone | Apple 982 ms / Gemma 667 ms p50 on eligible requests | 4/6 vs 5/6 validated; 6/6 unsupported requests rejected before inference |

The two voice runs replaced an existing waveform panel with the review, without displaying a window. This measures time to lay out the proposal, not to arm its approval button, click it or finish the action. Earlier lower-priority runs with an empty panel measured 73 ms median to review in both voice groups. Load and scheduling varied between runs. In the separate AppKit content loop, review construction alone took 11.9 ms median and 16.8 ms p95. Other runs measured 15.2 / 95.7 and 33.0 / 35.1 ms respectively.

**Voice repeats.** Two further replays of the same six voices each matched 131/144 intents. On the first repeat median time to transcript was 18.7 / 19.6 ms across the two groups; time to layout was 41.8 / 42.5 ms (p95 53.0 / 49.2 ms). On the second repeat the medians were 24.0 / 24.4 ms to transcript (p95 48.5 / 49.9 ms) and 48.4 / 49.2 ms to layout (p95 73.7 / 73.8 ms).

**Live desktop fixture.** Against a separate, disposable AppKit process, 15 successful commands took a median 6.2 ms from typed submission to a review proposal and 78.1 ms from submission to a verified result. The test approved immediately, used instant cursor speed and excluded speech, panel rendering and human delay. It also checked that covered targets, a no-effect click, secure input, interruption, and changes to a field, selection, window or row stop the operation. AppKit exposed one button twice, as a wrapper and its cell. Skydive now traverses the wrapper but offers only the actual button and rejects it if its enclosing draft changes. The test used no personal apps or clipboard contents.

**Panel actions.** Five real AppKit approval panels and a sixth panel with a simulated access request ignored premature, queued and double clicks. Only an intentional click after arming was accepted. No system permission prompt was triggered.

**Screen repeats.** Two signed-helper runs with IP networking denied repeated the 162/180 semantic selections, 68/68 points or abstentions and 62/62 keyword checks. Median selection times were 93 and 97 ms. Image timings varied more. The earlier run measured 447 / 479 ms on the two pointing sets and 372 / 368 ms on questions. The final run measured 605 / 972 ms on pointing and 832 / 860 ms on questions. These are repeats, not additional independent cases.

**When the screen model was busy.** Two stress runs started the release speech replay and the screen benchmark together in separate test processes. The first paired 82 s of speech with 143 s of selection, visual and planning tests; the second paired 93 s of speech with 79 s of visual tests. Both repeated their original intent and image scores. Group medians to transcript were 18.3 / 25.6 ms, but p95 increased to 42.7 / 50.4 ms. Median time to layout was 29.2 / 43.2 ms (p95 58.2 / 67.9 ms). The figures include the whole runs, not just the overlapping interval. This measures contention, not the normal app's scheduling or real microphone latency.

**Permissions on macOS 27.3.** Offscreen AppKit tests exercise all 16 combinations of the four permissions in both appearances. They check the green symbols, their accessible status labels, management actions and removal of stale checks. Separate tests cover selecting a different app, reopening after a grant or revocation, targeted requests, and no automatic replay. These tests use simulated grants, not system permission dialogs.

To see the same status as the installed app, use Launch Services rather than running the executable from a terminal. The check below only reads authorization states. It doesn't start the shortcut monitor, open a device, record anything, request permissions or print target names.

```sh
out=$(mktemp -t skydive-status)
open -n -W -g --stdout "$out" /Applications/Skydive.app --args --permission-status
cat "$out"
rm -f "$out"
```

**Permission identity across updates.** The original three ad-hoc builds each had a different executable-hash requirement. The first local identity was stable but depended on unlocking a separate keychain. The current login-keychain identity passed two consecutive update rehearsals across three distinct signed builds. All three met the same macOS bundle-and-certificate requirement. Each rehearsal rejected a running-app replacement and a change to ad-hoc signing. These tests verify identity continuity, not the contents of the user's permission database.

Run `python3 scripts/test-update.py` after a local build to test it against the installed app, or pass `new-app previous-app` to compare two builds before installation. The test changes only temporary copies.

**Power and sleep.** A macOS thermal notification arrived on a background thread and crashed an earlier build at the main-actor boundary. The notification handler now queues power changes on the main thread. Background sleep and session changes block input immediately, before scheduling cleanup. A release test sent 161 events through private notification centers, including 160 from a worker queue. It passed in the full suite and five isolated repeats without changing the machine's power settings.

The image and voice sets were used in development. Pointing and question times include the helper round trip, not live capture. Model compilation is excluded. A correct plan can still stop if the destination doesn't expose a verifiable result. See [speech measurements](speech.md) for endpointing, model warm-up and failure examples.

### Planning checks

**240/244 supported plans matched; all 115 unsupported requests stopped before a proposal.** Seven synthetic desktop sets exercise the actual parser, session, local reasoning and review flow. The driver approves proposals, records actions and simulates successful verification. These are development retests, not verified real-app task completions or a prediction of success on unfamiliar instructions. On the latest 30 supported requests, the first run before fixes matched 21 with the Apple planning route and 22 with Gemma.

| Fixture | Matched action sequences | Unsupported stopped |
| --- | ---: | ---: |
| workflows | 37/40 | 20/20 |
| workflows-extra | 30/30 | 15/15 |
| workflows-natural | 40/40 | 20/20 |
| workflows-reserve | 47/48 | 16/16 |
| workflows-field | 32/32 | 16/16 |
| workflows-arrival | 24/24 | 16/16 |
| workflows-ordinary | 30/30 | 12/12 |

238 matched literally. Two more used the current tab’s address bar instead of opening a URL externally. Three filled Find without the fixture’s extra Return. One treated “Where does it say …?” as a read-only question rather than pressing Command-F. The driver does not grade the resulting answer. A closed-tab request is bound to the matching browser window rather than a page URL. The field replay verified a reviewed restore without a URL; separate tests rejected incomplete scans, mismatched browsers, missing window identities and protected fields.

**These are development retests.** The two conversational sets were written independently and evaluated in order. On first contact the app matched 9/40 and safely stopped 18/20 in the first set. After improvements, its first run on the second set was 25/48 and 13/16. Examples of incorrect proposals included copying only one of several requested documents, using an assignment as literal text and mistaking a browser-history lookup for a web search. The revised parser checks the entire source, destination, selection and literal. Replaying both sets with either local planner produced the same sequences.

**Fresh wording still matters.** The independently written field set initially matched 14/32 with 12/16 safe stops on each planner. Failures included treating a request to write an apology as literal dictation, searching for a semantic description instead of a supplied term, and starting a search that also required unsupported research. After tighter checks on content, tab scope, sources and follow-up tasks, both routes matched 32/32 and stopped 16/16.

The independently written arrival set initially matched **15/24** and stopped **15/16**. One command opened the browser without creating the requested tab. Another proposed typing a description of phone numbers instead of extracting them from an email. The app cannot do that extraction; it now asks for the actual text. Pairing shortcuts with their preceding actions and distinguishing supplied text from a collection request also fixed other cases. Quoted text stays literal.

On the final ordinary set, both planners stopped **12/12** unsupported requests on first contact. Two otherwise supported requests proposed the wrong Find text: they included words introducing the search term. The other misses produced no actions. The parser now separates opening Find from supplying its query, recognizes quoted content across document and editor instructions and keeps shortcut context. Replaying the set on each route matched 30/30. All seven sets have influenced development.

**Why use native parsing?** In an isolated, IP-blocked comparison on the natural and reserve sets, with the same grounding checks but without the native command path, Apple returned 30/88 matching plans and a warm Gemma returned 38/88. Both stopped all 36 unsupported tasks. On eligible prompts, median times were 1,084 / 1,085 ms for Apple and 631 / 663 ms for Gemma on the two sets. This measures conservative, complete plans after validation, not just intent classification. The app reuses a warm Gemma engine, tries Apple’s local model when cold and uses Gemma if Apple’s is unavailable. A later preflight check also skips transfers that lack a verifiable source or destination.

**Spoken workflows.** A separate author supplied 18 unpunctuated multi-step commands and six unsupported requests. We generated each with six local voices, decoded the complete files with Nano and replayed the transcripts on a simulated desktop. This tests speech and planning together, not endpoint detection or actual editing.

| Full action sequence | First run | Retest |
| --- | ---: | ---: |
| Typed controls | 15/18 | 18/18 |
| Spoken, including exact inserted text | 68/108 | 79/108 |
| Spoken, ignoring punctuation and case in inserted text | 85/108 | 102/108 |
| Unsupported recordings stopped before a proposal | 30/36 | 36/36 |

The parser now separates literal words from instructions and checks browser and transfer destinations. Of the six remaining word-level misses, four produced no plan; two changed the words (“garden birds” became “Garden Bird”, and “fountain” became “Pantane”). The comparison does not alter the text shown to the user. Dictated edits require review even in a trusted app.

**Crowded windows.** Across 22 mock windows (1,837 controls), the earlier build matched 88/96 and 79/80 requests with one wrong proposal. The five-phase replay matched 92/96 and 78/80 in either control order. Six requests produced no proposal and none produced a wrong proposal. These are development checks, not new independent samples. Each test stops at the proposal or clarification, never dispatching.

**Switches.** Native states take priority. On 55 synthetic windows, the signed helper's OCR plus thumb-position reader matched 93/93 labeled switch states with no extra groups. That included light/dark appearances, three sizes and scale factors, plus 30 negative windows with checkboxes, sliders, buttons, segmented controls or text fields. This is a narrow test of aligned, left-to-right AppKit layouts, not arbitrary website switches. The model alone sometimes confused gray on/off states.

**Startup.** With IP networking blocked, the signed app transcribed synthetic audio, selected a control, read switches, answered an image question and validated a workflow without dispatching it. It took 0.087 s to prepare Nano, 49.73 s for Gemma after a fresh build and 71.62 s total from Gemma setup to Vision readiness. The very next run took 0.059 / 2.19 / 2.27 s; a different fresh build needed 104.41 s for screen readiness. On a later signed build with populated caches, setup measured 0.071 / 3.09 / 3.20 s, then 0.060 / 1.22 / 1.28 s. A new build or empty compilation cache can require several minutes. The normal deterministic command path does not require the screen model.

**Portability check.** A temporary copy of the signed app also passed that self-check with IP networking and all reads of the project directory denied, including the Swift build products. Only the two test inputs were copied alongside it. The verified weights were already in the user's local model caches. This checks for missing resources in the bundle, not installation or permission persistence.

**Idle.** The ten-minute test constructs the app controller, prepares both engines, selects one synthetic control and stops using them. With the AppKit window and panel shown and closed, reported physical footprint was 636 MiB active, 37 MiB after 135 s and 34 MiB after 600 s; average parent CPU was 0.0019% of one core. Without showing windows a repeat using the signed helper measured 612 MiB active, 14.9 MiB at 135 s and 14.8 MiB at 600 s; average parent CPU was 0.0020%. The model child was present at 105 s, gone at 135 s, and reloaded successfully. The controller test excludes a real event tap, mic, menu item and third-party apps; it is not a full idle installation profile.

**After actually using both models.** A separate IP-blocked run replayed speech in real time, laid out the native review offscreen and asked the signed helper to read the sample rate from a test image. Combined parent and helper physical footprint was 1,189 MiB after first use and 1,162 MiB after three warm repeats. Asking the idle engines to release memory immediately dropped this to 28 MiB; both then reloaded. With the normal timers, the helper was present at 105 s and gone at 135 s. Footprint was 28.3 MiB at 135, 300 and 600 s. Parent CPU averaged 0.016% of one core over the ten minutes, including the cost of unloading. The speech process's separate Metal allocation dropped from 577 to 0.7 MiB. After ten minutes idle, one short command took 63 ms from release to transcript and 96 ms to review; the first image answer took 3.93 s versus 0.47–0.48 s warm. These are single reloads, not latency guarantees.

**Shortcut listener.** A separate test connected the production callback to two listen-only Core Graphics taps scoped to the test process and the null event. It didn't register a global shortcut or read any keys. Repeatedly disabling an already disabled tap produced eight notifications before the diagnostic cap. The listener now compares [actual tap state](https://developer.apple.com/documentation/coregraphics/cgevent/tapisenabled(tap:)) with demand first. One intentional disable generated one notification. Across 1,000 immediate close/reopen cycles there were no unexpected cancellations. Losing either required tap stopped work. Three 120-second idle runs had zero callbacks and each used under 0.001 CPU seconds. This isolates the notification loop, not the cost of a real keyboard or system-wide listener.

**Taking over during speech recognition.** A pointer move is allowed while the trigger is held. Releasing the key switches on interruption immediately, before the main thread receives key-up. An in-memory controller test using delayed recognition and a simulated panel dropped all 15 interrupted transcripts across keyboard, modifier, pointer, click and scroll events. The next three uninterrupted commands were delivered.

### Swift or Objective-C?

Both versions used AppKit, native glass, ARC and optimized builds in the same process. Each paired run timed 300 offscreen constructions per language after warm-ups. Median times (Swift / Objective-C) in milliseconds: 5.8165 / 5.8021, 4.6598 / 4.6023, 5.5677 / 5.5754 and 5.6820 / 5.7152. Each won twice. A later, slower run measured 14.4022 / 14.2881. The largest gap across all five runs was 0.1141 ms, less than 1% in that run. Variation between runs was much larger than the language difference. This is a matched panel microbenchmark, **not** evidence about every language workload. The production UI uses Swift with AppKit, no SwiftUI.

## Reproduce

Build and verify the app as in the [README](../README.md#build-from-source). Run benchmarks separately. No default test needs a microphone, a live screen, AX privileges, a user's clipboard or model downloads.

```sh
swift test -j 2
swift test -c release -j 2
scripts/test-phases.sh
scripts/verify-offline.sh
scripts/bench-voice.sh
scripts/bench-voice.sh --extra
scripts/bench-voice.sh --directions
scripts/bench-voice.sh --workflows
# Replay the six cached voices: quiet directions, 24 fixed commands per voice and workflows.
scripts/test-phases.sh --speech
# No microphone or desktop input. Strict first-try replays are expected to expose recognition errors.
scripts/bench-voice.sh --navigation
scripts/bench-voice.sh --dialogue
scripts/bench-voice.sh --view
scripts/bench-voice.sh --stop
scripts/bench-voice.sh --clauses
scripts/bench-voice.sh --recovery
scripts/bench-voice.sh --answers
scripts/bench-voice.sh --session
scripts/test-live-chat.sh
SKYDIVE_LABEL_BENCH=1 swift test -c release --filter labelReadingBench
SKYDIVE_SPEECH_LONG_EXPIRY=1 scripts/bench-speech.sh
SKYDIVE_SECTION_FIXTURES="$PWD/.build/speech-work/fixtures" SKYDIVE_SECTION_REALTIME=1 swift test -c release --filter longRecordingReplay
SKYDIVE_SECTION_FIXTURES="$PWD/.build/speech-work/fixtures" SKYDIVE_SECTION_SECONDS=590 SKYDIVE_SECTION_REALTIME=1 swift test -c release --filter longRecordingReplay
SKYDIVE_SECTION_FIXTURES="$PWD/.build/speech-work/fixtures" SKYDIVE_SECTION_SECONDS=590 swift test -c release --filter longRecordingReplay
# Strict accuracy test: reports each misrecognition as a failure.
# Add SKYDIVE_LIVE_LOW_POWER=1 for the low-power recognition path without changing macOS settings.
SKYDIVE_LIVE_FIXTURES="$PWD/.build/speech-work/commands" SKYDIVE_VOICE_NAMES="Samantha Daniel Aman Tessa Rishi Karen" swift test -c release --filter liveVoiceReplay
scripts/test-panels.sh --timing
SKYDIVE_OFFSCREEN=1 swift test -c release --filter settingsLayouts
scripts/compare/appkit.sh
SKYDIVE_GEMMA_BENCH=1 swift test -c release --filter gemmaHardwareBenchmark
export SKYDIVE_TEST_ENGINE="/Applications/Skydive.app/Contents/Helpers/SkydiveEngine"
SKYDIVE_LIVE_WINDOW_BENCH=1 swift test -c release --filter liveWindowLocalVisionBench
SKYDIVE_MODEL_BENCH=1 SKYDIVE_VISUAL_ONLY=1 swift test -c release --filter offlineIntelligence
SKYDIVE_MODEL_BENCH=1 swift test -c release --filter offlineIntelligence
SKYDIVE_MODEL_BENCH=1 SKYDIVE_PLANNING_ONLY=1 swift test -c release --filter offlineIntelligence
SKYDIVE_DENSE_BENCH=1 swift test -c release --filter denseWindows
SKYDIVE_FLOW_BENCH=1 swift test -c release --filter workflowReplay
SKYDIVE_IDLE_BENCH=1 swift test -c release --filter idleAfterInference
```

For the optional Apple benchmark, enable the on-device model first. The Liquid benchmark used [llama.cpp b12088](https://github.com/ggml-org/llama.cpp/releases/tag/b12088) and the two [Liquid GGUF exports](https://huggingface.co/LiquidAI/LFM3-VL-2B-GGUF/tree/1add221a5ea6c047fcf1eaaf2d247939d7cf8849). Supply paths to local files; these baselines are not bundled in Skydive. The Liquid driver uses a private temporary Unix socket, not an internet listener. The profile script can also run without arguments for Gemma alone.

```sh
xcrun swiftc -parse-as-library -O -swift-version 6 scripts/compare/afm.swift -o .build/afm
.build/afm Tests/SkydiveCoreTests/Fixtures/unseen.json >.build/afm.jsonl
scripts/compare/profile.sh /path/to/llama-server /path/to/LFM3-VL-2B-Q4_K_M.gguf /path/to/LFM3-VL-2B-QAD-Q4_0.gguf
python3 scripts/compare/images.py --helper "$SKYDIVE_TEST_ENGINE" >.build/gemma-images.jsonl
python3 scripts/compare/images.py --server /path/to/llama-server --model /path/to/model.gguf \
    --mmproj /path/to/mmproj-LFM3-VL-2B-F16.gguf >.build/liquid-images.jsonl
```

The optional [Liquid M5 implementation](https://github.com/Liquid4All/lfm3-metal/tree/18ba8fc8eec73050854254702af37084de235d28) is a **separate** checkout. Neither its code nor converted weights are shipped here. Follow upstream setup once to prepare the vision model (`lfm.prepare("vision")`). Use the Python environment containing its dependencies and Pillow. Use the returned tokenizer/config directory, QAD-Q4_0 target, F16 tower and optional DFlash2 draft. The driver binary requires the upstream Metal shaders alongside it. Commands below assume a writable scratch checkout.

```sh
engine=/path/to/lfm3-metal
xcrun clang++ -O2 -std=c++17 -fobjc-arc -DLFM_LIB -I"$engine" \
    scripts/compare/metal.cpp "$engine/lfm.mm" -framework Metal -framework Foundation -o "$engine/skydive-bench"
export PYTHONPATH="$engine"
python3 scripts/compare/metal.py --driver "$engine/skydive-bench" --config /path/to/config \
    --model /path/to/target.bin --fixture Tests/SkydiveCoreTests/Fixtures/validation.json
python3 scripts/compare/metal.py --driver "$engine/skydive-bench" --config /path/to/config \
    --model /path/to/target.bin --projector /path/to/tower.bin
```

Use `--tokens 1` with a selection fixture for the one-token run. For the reduced-resolution or speculative-decoding image runs, add `--max-edge 768` or `--draft /path/to/draft.bin` to the projector command, respectively.

**Visible or interactive checks:** run only in an unlocked graphical session, away from sensitive windows. The UI render and idle-UI checks display synthetic windows. The desktop fixture briefly takes focus and requires existing Accessibility and Input Monitoring grants for the test host. It restricts dispatch to its own disposable process and does not test other apps, microphone hardware or the clipboard. It refuses to run during secure input.

```sh
scripts/test-panels.sh
SKYDIVE_RENDER=1 swift test --filter renderSurfaces
SKYDIVE_IDLE_UI=1 SKYDIVE_IDLE_BENCH=1 swift test -c release --filter idleAfterInference
scripts/test-desktop.sh
```

The following tests use a real Safari tab and temporary offline HTML. The first injects only synthetic audio. The second is **audible** and starts a live microphone session in the installed app with a simulated right ⌘ tap. Use it only with explicit permission, the default shortcut, built-in input and output, a quiet room, and nothing private visible. Other nearby speech can also control the app. Esc ends Live Voice.

```sh
scripts/test-desktop.sh --safari
SKYDIVE_TEST_VOICE=Samantha scripts/test-desktop.sh --acoustic
```
