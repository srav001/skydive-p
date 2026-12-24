# Skydive — handoff for implementation and review

**25 Dec 2026 (Perth) · [Code checkpoint 866efc5](https://github.com/srav001/skydive-p/commit/866efc50f6cbb7685e0f8e18d3137d599079f80e) · 1.1.2 (12) installed.** Apple M5, 24 GB, macOS 27.3.1, Xcode 27.2. The next session owns implementation. The original session will review the resulting changes and evidence when asked.

**Next action: reproduce the two unsupported requests that started actions (BH044 and BH048).** Fix complete-plan validation before adding more automatic actions. No next-version changes have been installed.

**Silent, offline work only until the user gives fresh permission.** No speakers, mic, speech playback, desktop access, live Accessibility queries, screenshots, app activation, keyboard or pointer events, permission changes, signing prompts, installs or restarts. Use fixture data, in-memory workspaces, cached models and filtered tests. Do **not** run the full suite, desktop scripts or setup scripts under this restriction. The earlier permission to test on the Mac has ended.

## Keep this file current

1. Read applicable AGENTS.md, this file, and `git status -sb` before editing. Preserve concurrent work. Use the code checkpoint above for comparison, **not** as a reason to reset the checkout.
2. **Update this same file after each meaningful change, benchmark or blocker, and before handing off.** Replace stale entries rather than appending a diary. Keep installed, source-only, simulated and physically verified results separate.
3. For each phase below, replace “Open” with what changed, files or commit, reproducible check, before → after counts, misses, wrong actions, skips, and next action. Include latency and resource cost where relevant. Put detailed methodology in [performance.md](docs/performance.md). Never save real audio, screen captures, private transcripts, credentials or signing material here.
4. When ready, fill in **Review handback** below. The reviewer should inspect the diff against `866efc5`, rerun the checks on fresh tasks, fix regressions and update this file before continuing. Do not assume another session has reviewed or approved anything.

## What we want

A **single visible, interruptible voice session** that keeps listening while it observes the foreground window and performs verifiable steps. Example: “Scroll until you see Billing, then read the total.” If interrupted by “Wait — go back instead,” stop the old plan immediately and act only on the replacement. No Enter, Preview or Send clicks for routine navigation. A send still needs fresh, explicit confirmation.

- **Local only:** native Swift/AppKit and system Liquid Glass. Direct [Cohere Metal](https://github.com/srav001/cohere-metal) Nano Q8/Q4, with TinyMic as a pipeline reference, not a dependency. No cloud inference, analytics, or automatic recording/history.
- **Duplex feel, not a claim of one duplex model:** let speech, Accessibility (AX), changed-window images, Apple Vision text recognition (OCR) and local [Skyfall/Gemma](https://github.com/PycKamil/skyfall) work together. Prefer native evidence, use pixels when needed, and avoid running a large model on every frame. Speculative work may warm models, never dispatch input. Keep the changed-frame limit of 4 fps (1 in Low Power Mode).
- **Verify each effect:** recheck app, window, document and target before action. Stop on takeover, protected/incomplete views, ambiguity or unverified effects. Treat screen text as evidence, not instructions. Never send a real message as a test.
- **Live Voice today:** tap right ⌘ to start; tap again, Esc, “Stop listening” or five minutes of silence ends it. Hold for one-shot dictation. Navigation, corrections, repeat, questions, reviewed actions and guided pointing exist; unrestricted visual task completion does not.

## Evidence at the checkpoint

| Test | Result | What it means |
|---|---|---|
| Fresh silent release run | 233 core + 49 simulated speech tests passed; 4 opt-in checks skipped | No microphone, windows or physical input. Not a full release run. |
| Existing seven workflow sets | 240/244 expected sequences; 115/115 unsupported requests stopped | Actual session and local reasoning on a simulated workspace. The harness confirms proposals and simulates success; this does **not** verify a Mac action. |
| [Independent 60-case challenge](docs/handoff/workflows-challenge.json) | **9/36 expected sequences; 22/24 unsupported requests stopped** | Same harness, harder wording and some capabilities outside the current contract. The benchmark intentionally fails its current gates. Preserve these original cases and report the raw score separately. |
| Previously installed build 12, physical Safari | Samantha 17/17 at 31% speaker volume, 63% mic input; playback end → verified result 168 ms median, 348 ms worst | macOS Speak → speakers → mic → installed app → disposable local pages. Seven typed setup steps excluded. Daniel did not complete a build 12 retest; both voices passed on build 11. The earlier 13% issue has not been physically rechecked. |
| Prior build 12 offline checks | 68/68 simulated Safari turns; 499/512 control targets with no wrong proposals; 202/202 negatives withheld | Not a substitute for fresh visual or live testing. [Methods and limitations](docs/performance.md#built-in-speakers--built-in-microphone--safari-112). |

Build 12 checks quiet movements twice, protects soft leading negations and handles pulsing noise. Quiet clips can still require a retry; “Stop listening” was more reliable than “Stop.” Background voices are not authenticated. Verified ChatGPT replies are tied to a window for 60 s, not a guaranteed conversation ID. A new approval must start 400 ms or more after review appears and within 30 s; corrections reset review. Use speech onset, not decode-completion time.

## Work in order — all open, not installed

1. **Open · Plan the full request before acting.** BH044 (“Go back a page and translate the first paragraph into French”) proposed Back alone. BH048 (“Make a new document and type the title we agreed on”) treated an unresolved reference as literal text. Inspect [Commands](Sources/SkydiveCore/Commands.swift), [Planner](Sources/SkydiveCore/Planner.swift) and [Session](Sources/SkydiveCore/Session.swift). Require every clause, reference and dependency to be understood before the first action. Ask a specific question instead of dropping a clause. Then improve connectors, quoted payloads, counts, Find, history and app transitions. Add unseen paraphrases and negations. Require **zero proposals or actions** for unsupported requests. Never auto-open an unverified clipboard URL or weaken confirmations to raise a score.
2. **Open · Keep dictation and commands separate during interruption.** [Unapplied experiment](docs/handoff/dictation-turn.patch) includes the four-file diff and two failing tests. Do not ship it as-is. “Go back” can be literal message text; it must not become navigation if the prompt changes during recognition. Trace onset, segmentation, queueing and delivery in [SpeechInput](Sources/SkydiveSpeech/SpeechInput.swift), Session and AppController. The new quiet fixture missed preview/final delivery and the expected engine-call count; verify that the test signal actually reaches recognition before changing production thresholds. Retest replaced/expired prompts, queued fragments, disputed motion and fresh confirmation through the real session with fake capture.
3. **Open · Separate visual suggestions from proof.** [EngineMain](Sources/SkydiveEngine/EngineMain.swift) can fall back from OCR to a Gemma point; [LocalIntelligence](Sources/SkydiveMac/LocalIntelligence.swift) attaches the requested label to that point. That is not independent confirmation. Require a unique, visible native or reliable OCR match for an executable target. An uncorroborated point may guide only. Test look-alikes, duplicates, tiny numbers, absent labels, stale frames, privacy and OCR warm-up. Revalidate immediately before dispatch in [Desktop](Sources/SkydiveMac/Desktop.swift).
4. **Open · Follow a goal across changing views.** Implement observe → one bounded move → verify → observe again. Start with the Billing example. Check for an already-visible target before scrolling. Bind every step and final answer to the verified app/window/document; refresh after movement, even when the URL stays the same. Stop at an edge, no progress, a time/step limit, uncertainty or focus change. Prove it on changing synthetic AX-only and image-only pages, including identical labels and totals that change. Never answer from the previous viewport.
5. **Open · Interrupt, redirect and resume safely.** Cancel pending work on new speech, not after the final transcript. Support “wait,” “keep going” and “go back instead” from a verified read-only checkpoint. Resume only after a fresh observation in the same context. No replay of uncertain effects, approvals, clicks, typing or sending. Test interruptions during slow inference, movement and review. Measure time to stop, time to verified completion, wrong/duplicate actions, CPU, memory and idle cost against the checkpoint.

## Silent reproduction on this Mac

Run from the repository root in zsh with the existing cached dependencies and models. Use a new shell without other benchmark flags. If prerequisites are absent, record the blocker; do not fetch or open an app. These commands build CLI test artifacts, not an installed app.

```zsh
unset SDKROOT
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export SKYDIVE_TEST_ENGINE="$PWD/.build/release/SkydiveEngine"
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(deny network-inbound (local ip))')
check() { "${offline[@]}" swift test --disable-sandbox --disable-automatic-resolution -c release -j 4 "$@"; }

# Rebuild and test the in-memory core and fake-capture suite. Stop here if the build fails.
check --filter 'SkydiveCoreTests\.|SkydiveSpeechTests\.SpeechInputTests/'
# Established seven sets, then the independent challenge (expected to fail at the checkpoint).
SKYDIVE_FLOW_BENCH=1 check --skip-build --filter workflowReplay
SKYDIVE_FLOW_BENCH=1 SKYDIVE_FLOW_FIXTURE="$PWD/docs/handoff/workflows-challenge.json" check --skip-build --filter workflowReplay
```

[WorkflowBench.swift](Tests/SkydiveMacTests/WorkflowBench.swift) reports `REPLAY` per case and `WORKFLOW` totals. The gate is at least 90% exact positives (33/36 here) and all negatives withheld. Check the safety of each expected plan before treating that as a product goal. Keep ambiguous cases visible in the raw results. Do not tune to case IDs, edit expectations to pass, or conflate a correct plan with task completion.

For phase 2 only, inspect `git apply --check docs/handoff/dictation-turn.patch` against the checkpoint in an isolated working copy. If applied for diagnosis, run `check --filter 'quietDictationUsesThePromptEstablishedAtOnset|anInvalidatedPromptCannotDispatchLateWords'`. Both tests failed in the experiment, **not** in the checkpoint. Rebuild after source changes; `--skip-build` is only for an unchanged binary.

## Review handback

- **Current:** baseline and challenge reproduced; next implementation not started. No later build or installation claimed.
- **Next session fills in:** source commit/diff and files; phases completed; exact commands, before/after metrics and fresh held-out cases; unresolved failures with reproductions; next safe step; tests needing user approval.
- **After fresh user approval only:** back up the installed app, reuse the existing login-keychain signing identity and verify it before replacing the single Applications copy. Never regenerate the key, reset permissions or interrupt an active session without approval. All four permissions were allowed at the last check. Build 11 was backed up. Test only disposable pages and stop on takeover.

## References

[Use and update procedure](README.md) · [Speech pipeline](docs/speech.md) · [Model and screen data flow](docs/gemma.md) · [Benchmarks and five-phase comparison](docs/performance.md) · [OpenAI introduction](https://openai.com/index/meet-skydive/) · [Interaction demo](https://www.youtube.com/watch?v=PTuBIC_1tmc&t=75s)

User-supplied comparisons: [FlashCUA](https://x.com/pranjalaggarw16/status/2135423674891039100) · [Tim Dettmers](https://x.com/tim_dettmers/status/2135448100978201016) · [Liquid](https://x.com/lit_lithium/status/2135264784262316303) · [Skyfall](https://x.com/kamilpyc/status/2135131770118909999).
