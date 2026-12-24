import CoreText
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SkydiveCore
import SkydiveGemma
import Testing
@testable import SkydiveMac

@Test func liveWindowAcceptsOnlyNewAuthorizedFramesAndRevokesSynchronously() throws {
    var gate = LiveWindow.Gate(authorizedAt: 101)
    #expect(!gate.current(0))
    #expect(gate.startFrame(displayedAt: 100, now: 106) == nil)
    #expect(gate.startFrame(displayedAt: 108, now: 106) == nil)
    let initialID = gate.startFrame(displayedAt: 101, now: 106)
    let first = try #require(initialID)
    #expect(gate.current(first))
    #expect(gate.startFrame(displayedAt: 101, now: 110) == nil)
    let nextID = gate.startFrame(displayedAt: 110, now: 110)
    let second = try #require(nextID)
    #expect(!gate.current(first) && gate.current(second))
    gate.close()
    #expect(!gate.current(second))
    #expect(gate.startFrame(displayedAt: 120, now: 130) == nil)
    gate.close(retarget: true)
    #expect(!gate.retarget)
    let feed = LiveWindow()
    feed.close(retarget: true)
    feed.close()
    #expect(feed.retarget)
}

@Test func aVerifiedActionInvalidatesCachedAndInFlightPixelsEvenOnTheSamePage() throws {
    var gate = LiveWindow.Gate(authorizedAt: 100)
    let first = gate.startFrame(displayedAt: 103, now: 105)
    let before = try #require(first)
    gate.invalidate(through: 110)
    #expect(!gate.current(before))
    for tick: UInt64 in [104, 109, 110] {
        #expect(gate.startFrame(displayedAt: tick, now: 120) == nil)
    }
    let second = gate.startFrame(displayedAt: 111, now: 120)
    let after = try #require(second)
    #expect(gate.current(after))
    gate.close()
    gate.invalidate(through: 130)
    #expect(!gate.current(after))
    #expect(gate.startFrame(displayedAt: 131, now: 132) == nil)
}

@Test(.timeLimit(.minutes(1))) func protectedWindowWaitsForChangeAndCancellationCannotRestartIt() async {
    let paused = LiveWindow()
    let wake = Task { await paused.waitForChange() }
    paused.close(retarget: true)
    #expect(await wake.value)
    let stopped = LiveWindow()
    let wait = Task { await stopped.waitForChange() }
    wait.cancel()
    #expect(await !wait.value)
    let denied = LiveWindow()
    denied.close()
    denied.close(retarget: true)
    #expect(await !denied.waitForChange())
}

private func buffer(width: Int, height: Int, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
    var pixels: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, format, nil, &pixels)
    try #require(status == kCVReturnSuccess)
    return try #require(pixels)
}

@Test func lowPowerReducesChangedWindowRateWithoutChangingTheImage() {
    let config = SCStreamConfiguration()
    config.width = 1536
    config.height = 960
    for lowPower in [false, true, false] {
        LiveWindow.configure(config, lowPower: lowPower)
        #expect(config.minimumFrameInterval.seconds == (lowPower ? 1.0 : 0.25))
        #expect(config.queueDepth == 3 && config.width == 1536 && config.height == 960)
    }
}

@Test func liveWindowReadsRealSampleAttachmentsAndRetiresRevokedFrames() throws {
    // Empty filter, no output attached, never started. Only the delegate
    // receives frames made here; this needs neither a screen nor permission.
    let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
    let feed = LiveWindow()
    let pixels = try buffer(width: 120, height: 80)
    let format = try CMVideoFormatDescription(imageBuffer: pixels)
    let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    func deliver(_ status: SCFrameStatus, at tick: UInt64 = mach_absolute_time()) throws {
        let sample = try CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: timing)
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary]
        let metadata = try #require(info?.first)
        metadata[SCStreamFrameInfo.status.rawValue] = status.rawValue
        metadata[SCStreamFrameInfo.displayTime.rawValue] = tick
        feed.stream(stream, didOutputSampleBuffer: sample, of: .screen)
    }
    try deliver(.started)
    try deliver(.complete, at: 0)
    let first = mach_absolute_time()
    try deliver(.complete, at: first)
    try deliver(.idle)
    try deliver(.complete, at: first)
    #expect(feed.current(1))
    try deliver(.complete)
    #expect(!feed.current(1) && feed.current(2))
    try deliver(.suspended)
    try deliver(.complete)
    #expect(!feed.current(2) && !feed.current(3) && feed.retarget)
}

@Test func liveWindowRetriesTransientStartupButNeverPollsAStalledWindow() {
    var recovery = LiveWindow.Recovery()
    #expect(recovery.delay(after: .unsettled) == .milliseconds(160))
    #expect(recovery.delay(after: .unsettled) == .milliseconds(320))
    #expect(recovery.delay(after: .unsettled) == nil)
    #expect(recovery.delay(after: .changed) == .milliseconds(160))
    #expect(recovery.delay(after: .unsettled) == .milliseconds(160))
}

@Test func liveWindowCopiesPixelsAndClipsOnlyTheEditor() throws {
    let pixels = try buffer(width: 120, height: 88)
    func fill(_ byte: UInt8) throws {
        try #require(CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixels))
        memset(base, Int32(byte), CVPixelBufferGetBytesPerRow(pixels) * CVPixelBufferGetHeight(pixels))
    }
    try fill(255)
    let image = try #require(LiveWindow.copyPixels(pixels))
    let bounds = CGRect(x: -400, y: 200, width: 60, height: 44)
    let screen = WindowImage(image: image, bounds: bounds, id: 45)
    let stamp = try screen.fingerprint()
    try fill(0)
    #expect(try screen.fingerprint() == stamp)
    let cleared = try #require(LiveWindow.copyPixels(pixels))
    #expect(try WindowImage(image: cleared, bounds: bounds, id: 45).fingerprint() != stamp)
    #expect(try WindowImage(image: image, bounds: bounds, id: 46).fingerprint() != stamp)
    let crop = try screen.crop(to: CGRect(x: -389.8, y: 220.4, width: 22.6, height: 13))
    #expect(crop.image.width == 44 && crop.image.height == 25 && crop.id == screen.id)
    #expect(throws: Guidance.self) { try screen.crop(to: bounds.offsetBy(dx: -0.5, dy: 0)) }
    #expect(throws: Guidance.self) { try screen.crop(to: .zero) }
    #expect(try LiveWindow.copyPixels(buffer(width: 64, height: 64, format: kCVPixelFormatType_32ARGB)) == nil)
    #expect(try LiveWindow.copyPixels(buffer(width: 1537, height: 64)) == nil)
    #expect(!Inquiry.singleLabel(Data()).mayLoadModel)
}

@Test func liveContextIgnoresTranscriptsFieldsAndStaleControls() throws {
    let app = App("Demo", bundle: "test.Synthetic")
    let now = ContinuousClock.now
    let input = Control(0, role: "AXTextField", label: "Private typing", focused: true)
    let transcript = Control(1, role: "AXStaticText", label: "Long conversation")
    let standard = Control(2, role: "AXButton", label: "Menu")
    let new = Control(3, role: "AXButton", label: "Sidebar")
    let initial = Screen(app: app, controls: [input, transcript, standard])
    let changed = Screen(app: app, controls: initial.controls + [new])
    var context = LiveContext()
    context.observe(initial, now: now)
    #expect(context.recent(on: initial, now: now).isEmpty)
    context.observe(changed, now: now)
    let names = context.recent(on: changed, now: now)
    #expect(names == ["Button Sidebar"])
    let prompt = try LiveContext.evidence(for: "What changed? Private typing? Long conversation?", screen: changed, changes: names)
    #expect(prompt.contains("Sidebar") && !prompt.contains("Private typing") && !prompt.contains("Long conversation"))
    #expect(context.recent(on: initial, now: now).isEmpty)
    #expect(context.recent(on: changed, now: now + .seconds(9)).isEmpty)
    for unsafe in [Screen(app: app, controls: changed.controls, secure: true),
                   Screen(app: app, controls: changed.controls, containsSecrets: true),
                   Screen(app: app, controls: changed.controls, scanComplete: false)] {
        #expect(try LiveContext.evidence(for: "Sidebar", screen: unsafe, changes: names).isEmpty)
        context.observe(unsafe)
        #expect(context.recent(on: changed).isEmpty)
    }
}

/// No actual windows or screen permissions. Draw both the potential
/// placeholder and a transcript decoy; only the native editor is readable.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_LIVE_WINDOW_BENCH"] == "1"))
func liveWindowLocalVisionBench() async throws {
    let path = ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"
    let brain = LocalIntelligence(executable: URL(filePath: path))
    var matched = 0, times = [Double]()
    let cases = [("Ask anything", true), ("Message ChatGPT", true), ("Ask ChatGPT", true),
                 ("What should we build?", false), ("Search", false), ("", false), ("Ask anything now", false)]
    for dark in [false, true] {
        for (label, expected) in cases {
            let canvas = try #require(CGContext(data: nil, width: 1200, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.setFillColor(gray: dark ? 0.1 : 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 1200, height: 700))
            for (text, y) in [("Ask anything", 460), (label, 64)] where !text.isEmpty {
                let font = CTFontCreateWithName("Helvetica" as CFString, 30, nil)
                let data = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 0.72 : 0.35, alpha: 1)
                ])
                canvas.textPosition = CGPoint(x: 70, y: y)
                CTLineDraw(CTLineCreateWithAttributedString(data), canvas)
            }
            let image = try #require(canvas.makeImage())
            let screen = WindowImage(image: image, bounds: CGRect(x: 10, y: 20, width: 600, height: 350), id: 1)
            let start = DispatchTime.now()
            let crop = try screen.crop(to: CGRect(x: 30, y: 310, width: 550, height: 50))
            var valid = true
            do { try await brain.verifyChatPlaceholder(in: crop) }
            catch let reason as Guidance {
                if reason.message.contains("warming") {
                    // A cold private helper may be compiling Vision resources.
                    let deadline = ContinuousClock.now + .seconds(90)
                    while true {
                        do { try await brain.verifyChatPlaceholder(in: crop); break }
                        catch let issue as Guidance where issue.message.contains("warming") && .now < deadline { continue }
                    }
                } else { valid = false }
            }
            if valid == expected { matched += 1 }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            #expect(valid == expected, "Editor label \(label), dark mode \(dark)")
        }
    }
    await brain.releaseIfIdle()
    let warm = times.dropFirst().sorted()
    print("LIVE-OCR matched=\(matched)/\(times.count) first=\(times[0])ms warmMedian=\(warm[warm.count / 2])ms")
}
