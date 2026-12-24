import Carbon.HIToolbox
import Foundation
import IOKit.hidsystem
import Testing
@testable import Skydive
@testable import SkydiveMac
@testable import SkydiveSpeech

/// Includes the real gesture classifier, main actor delivery, decision
/// timer and SpeechInput start, not physical device or system event delay.
@MainActor @Test func shortcutToCapture() async throws {
    let capture = ReplayCapture()
    let input = SpeechInput(capture: capture, engine: FakeEngine())
    let command = UInt64(NX_DEVICERCMDKEYMASK | NX_COMMANDMASK)
    let option = UInt64(NX_DEVICERALTKEYMASK | NX_ALTERNATEMASK)
    for trigger in [Trigger.command, .instant] {
        var timings: [Double] = []
        for _ in 0..<(trigger == .instant ? 64 : 3) {
            var gesture = GestureState(trigger: trigger)
            if trigger == .instant {
                #expect(gesture.accept(.flagsChanged, key: Int64(kVK_RightOption), flags: option) == nil)
            }
            #expect(!capture.running)
            let start = ContinuousClock.now
            let event = gesture.accept(.flagsChanged, key: Int64(kVK_RightCommand),
                                       flags: command | (trigger == .instant ? option : 0))
            try #require(event == .down)
            let held = gesture.held
            let delay = await Task { @MainActor in
                VoiceShortcut.begin(trigger, held: { held }) {
                    input.start()
                    timings.append((ContinuousClock.now - start) / .milliseconds(1))
                }
            }.value
            if trigger == .instant {
                #expect(delay == nil && capture.running)
            } else {
                #expect(delay != nil && !capture.running)
                try #require(await eventually { capture.running })
                withExtendedLifetime(delay) {}
            }
            input.cancel()
        }
        timings.sort()
        try #require(!timings.isEmpty)
        let p50 = timings[timings.count / 2]
        let p95 = timings[Int(ceil(0.95 * Double(timings.count))) - 1]
        print("ACTIVATION \(trigger) n=\(timings.count) simulated-to-capture p50=\(p50) p95=\(p95) ms")
        #expect(trigger == .instant ? p95 < 50 : p50 >= 190)
    }
}

@MainActor @Test func lateVoiceStartCannotOpenCapture() async throws {
    var attempts = 0
    for key in [Trigger.none, .instant, .command, .control] {
        let deadline = VoiceShortcut.begin(key, held: { false }) { attempts += 1 }
        try await Task.sleep(for: key == .command || key == .control ? .milliseconds(215) : .zero)
        withExtendedLifetime(deadline) {}
    }
    #expect(attempts == 0)
}

@MainActor @Test func pressureDuringCaptureDoesNotTruncateOrRetainTheModel() async throws {
    let capture = ReplayCapture(), engine = FakeEngine()
    let input = SpeechInput(capture: capture, engine: engine, expiry: .seconds(60))
    input.start()
    try #require(await eventually { await engine.loaded })
    input.budget = .memoryPressure
    #expect(capture.running)
    #expect(await engine.loaded)
    input.finish()
    try #require(await eventually { await engine.unloads == 1 })
    #expect(!capture.running && input.status == .idle)
    #expect(!(await engine.loaded))
}
