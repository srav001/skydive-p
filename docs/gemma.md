# Gemma offline inference

Skydive uses the **Gemma 4 E2B Skyfall 4k** fine-tune, with text on the Apple Neural Engine via Core AI, vision on Metal and the model's audio component configured for CPU. The app calls LiteRT-LM directly from Swift; no Python runtime, sidecar listener, cloud inference or automatic download is needed. The model does not perform UI actions itself.

## Local setup

```sh
scripts/setup-gemma.sh
```

The script verifies existing artifacts, downloads missing/invalid ones into temporary files, verifies SHA-256 before installation, and extracts only the two needed runtime dylibs. It does not install Python packages or execute downloaded scripts.

| Artifact | Pin / SHA-256 |
|---|---|
| [Skyfall 4k model](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/tree/3b011f7cc4efee7ea2b7d17cc629ec04f8060104) | 3,193,123,456 bytes; `205e18aeb786ebbc435af080a42545948f90e974969baae90482993c3fc57278` |
| [LiteRT-LM API nightly](https://pypi.org/project/litert-lm-api-nightly/0.21.0.dev20261217/) | 0.21.0.dev20261217; dylib `2cf700abd2b3ccce104a8728689c2e2e9ca2bdcbc530707f3ae6f132ad56c5a8` |
| [Apple Core AI dispatch nightly](https://pypi.org/project/ai-edge-litert-sdk-apple-coreai-nightly/2.6.0.dev20261218/) | 2.6.0.dev20261218; dylib `cbc11f6b32e828cf7664760e52b01db5e51fd0e012e2a0dfea034b26bb388f91` |

The model lives at `~/.cache/skydive/models/gemma-4-E2B-skyfall_coreai_4k.litertlm`. The two libraries in `.build/gemma/runtime` are copied to the app's `Contents/Frameworks` and signed at build time. The runtime here used roughly 32 MiB on disk and its model-specific compilation cache grew to 1.3 GiB. These are not idle RAM costs.

## What Live Voice streams

The microphone and the active-window stream run independently. **Gemma does not listen to the microphone or decode a video continuously.** Nano recognizes speech. A tentative question can warm the local vision engine without sending it audio, text or a window image. Only confirmed commands can start a task.

With Follow the active window enabled and the necessary macOS permissions, ScreenCaptureKit supplies changed frames for the foreground window at up to 4 fps (1 fps in Low Power Mode). A new frame supersedes the last one, including while Accessibility is busy. The app validates the window before accepting a frame and again before reuse. A frame over 550 ms old cannot answer a new request; Skydive takes a newly checked still instead. Window changes and ending the voice session invalidate the stream. Serious heat or a memory warning disables streaming until macOS reports recovery; on-demand checks still work.

For visual questions, Skydive may include up to six relevant native controls and the last four newly visible or changed control labels from a single recent update (at most eight seconds old and still visible). It excludes editable and static text from those labels. This filter **does not redact ordinary text in the image**. The local helper treats the image and labels as evidence, not commands. A cached image alone cannot authorize a click or text insertion.

### Reading after an action

After dispatch, Skydive drops the cached frame and rejects late frames displayed before or during the action, even when scrolling leaves the URL unchanged. Reading waits for verification of the expected destination. A changed foreground app, window or unexpected document interrupts the sequence.

Questions about short fields such as “What time is boarding?” first use complete, visible native lines, then Apple Vision when permitted. The fast path requires a unique label, a compact value of the right kind and high confidence. Repeated labels ask for more detail. A near-spelling match against a repeated label can only block a guess; it cannot supply a value or authorize an action. Open-ended visual answers still depend on the local model and may be wrong.

## What runs where

1. **Native first.** The app checks the active process. Asking for its name or launching a different known app needs no window contents. Other actions check permission, window identity and focus, then use the smallest suitable Accessibility observation. Exact labels (including role qualifiers), menu commands and deterministic shortcuts need no language model. Duplicate native matches present numbered choices. Window and focus questions, named switch states and a uniquely selected, named table row can be answered from this metadata alone.
2. **Semantic selection.** Up to 51 labels/roles and the user's target go through a private pipe to `SkydiveEngine`. In crowded windows, repeated controls share one slot per label and role. A model pick still has to identify one owner in the **full** list. Abbreviated row names require review. A LiteRT session prefills the controls, clones that state and scores one ID per control plus `none`. The first prompt includes the app; when its best relative score is below 0.99, a second prompt asks about synonyms. A final match below 0.85 is discarded. These scores are **not** calibrated probabilities. A high score does not authorize an action.
3. **Visual fallback.** For a target the native tree cannot resolve, ScreenCaptureKit can supply just the active window after a separate permission check. The app checks for protected inputs and incomplete scans before and after capture. Apple Vision tries exact whole-label recognition first. Duplicates require clarification. Otherwise Gemma may return a single normalized point or `null`; prose and malformed points are not input events. The app checks the window fingerprint again before a visual click. Visible changes can require a fresh request.
4. **Questions.** With a permitted complete scan the helper receives an in-memory image; otherwise the prompt includes only a bounded list of exposed control labels, roles and states. For a selected table row, it looks for the same distinctive tint behind multiple labels in repeated columns. For switches, it checks the white knob against the surrounding track in aligned rows, not just the accent color. If the user didn't specify a group size, the answer states how many switches could be read. Visual estimates do not authorize toggles. Colored content, nonstandard controls, right-to-left layouts or non-tabular selections may be misinterpreted. Explicit selected-row clicks require a single candidate and review. Question answers are never executed. A protected window cannot be queried.
5. **Unrecognized tasks.** Native rules first reject instructions that cannot match any supported workflow. A warm Gemma engine fills a fixed set of slots from the remaining intents, the instruction and the active app name. If cold, Skydive first tries the local [Apple system language model](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) using a constrained schema. If Apple’s model is unavailable it uses Gemma. An OCR-only lookup does not mark Gemma as warm. A deterministic check validates the intent, source, destination and literal text against the request, excluding the proposed payload as evidence of intent. A text transfer must resolve to one source, either the selection or all the text, and at most one new document. The interpretation must match independently of the classifier. Unsupported instructions stop. Model-derived steps always require review.

The helper has no desktop executor. It exchanges length-prefixed binary property lists over stdin/stdout, with a 24 MiB maximum per message, not TCP or a local server. Responses cannot directly grant access, choose another process or specify keys to inject. Window contents are untrusted data. Cancellation interrupts blocked inference; the first call has a six-minute ceiling to accommodate compilation, and subsequent requests have a 60-second ceiling.

The engine starts on demand or with explicit preparation. On AC power with normal thermal and power conditions, a likely visual question can start loading weights after 160 ms of typing. The speculative image pass uses synthetic input, never a draft or screenshot. A real query takes ownership of the pending load. An unused prediction expires 12 seconds after preparation, and editing away from a visual question cancels its work. A submission can start loading while the desktop is being checked.

Vision primes on a synthetic label independently of the text selector. An interactive visual lookup waits at most 250 ms for this primer before falling back to Gemma. The cached control prefix is discarded at session cleanup. After ordinary use the idle timeout is 120 seconds with unconstrained AC power, otherwise 30 seconds. Memory pressure retires idle models. Disk compilation caches remain. See [verification and measurements](performance.md).

The parent gives a new helper up to six minutes for first compilation and an existing helper up to one minute per request. Canceling a request or reaching its deadline invalidates the reply and stops that helper. If it hasn't exited within 250 ms, the parent forcibly stops its own child so a stuck pipe can't block a correction. Tests cover a stalled reader, a stalled writer and a helper that sends a valid answer only after the deadline.

## Provenance

The low-level runtime binding is adapted from [Skyfall](https://github.com/PycKamil/skyfall/tree/660335cb9220cb9ad1d5fc0aaf26fb249a54098d) under its [MIT notice](../ThirdParty/Skyfall-LICENSE.txt). Its synthetic `bench-ui.png` is a test fixture, not a user screenshot. The [LiteRT](https://github.com/google-ai-edge/LiteRT/blob/main/LICENSE) and [LiteRT-LM](https://github.com/google-ai-edge/LiteRT-LM/blob/main/LICENSE) runtime notices and Apache license are copied into the app's Resources/ThirdParty directory. Model weights are separate artifacts and not covered by the code license. Consult the upstream model and runtime terms before redistributing.
