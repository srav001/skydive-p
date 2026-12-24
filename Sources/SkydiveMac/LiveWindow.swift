import AppKit
import ScreenCaptureKit
import SkydiveCore
import Synchronization

/// One visible voice session, one foreground window. The capture queue
/// neither walks Accessibility nor calls a model. It publishes only the
/// newest changed frame; a slow consumer cannot accumulate a video history.
final class LiveWindow: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    enum End { case stopped, changed, unsettled }

    /// The window server can suspend a new filter during a transition.
    /// After two empty restarts, wait for AX or speech, not a polling loop.
    struct Recovery {
        private var misses = 0

        mutating func delay(after end: End) -> Duration? {
            misses = end == .unsettled ? misses + 1 : 0
            guard misses <= 2 else { return nil }
            return .milliseconds(misses == 2 ? 320 : 160)
        }
    }

    struct Frame: Sendable {
        let image: CGImage
        let sequence: UInt64
        let received: ContinuousClock.Instant
    }

    struct Gate {
        private(set) var sequence: UInt64 = 0
        private(set) var closed = false
        private(set) var retarget = false
        private var earliest: UInt64

        init(authorizedAt: UInt64) { earliest = authorizedAt }

        mutating func startFrame(displayedAt time: UInt64, now: UInt64 = mach_absolute_time()) -> UInt64? {
            guard !closed, time >= earliest, time <= now else { return nil }
            sequence &+= 1
            earliest = time &+ 1
            return sequence
        }

        /// Delivery can lag display. Drop both the cached frame and any
        /// older pixels still on their way from WindowServer or AX.
        mutating func invalidate(through time: UInt64) {
            sequence &+= 1
            earliest = max(earliest, time &+ 1)
        }

        mutating func close(retarget: Bool = false) {
            guard !closed else { return }
            self.retarget = retarget
            closed = true
        }
        func current(_ id: UInt64) -> Bool { !closed && id != 0 && sequence == id }
    }

    private let gate: Mutex<Gate>
    private let channel = AsyncStream.makeStream(of: Frame.self, bufferingPolicy: .bufferingNewest(1))

    override init() {
        gate = Mutex(Gate(authorizedAt: mach_absolute_time()))
        super.init()
    }

    func current(_ sequence: UInt64) -> Bool { gate.withLock { $0.current(sequence) } }

    func didAct() { gate.withLock { $0.invalidate(through: mach_absolute_time()) } }

    var retarget: Bool { gate.withLock { $0.retarget } }

    func close(retarget: Bool = false) {
        gate.withLock { $0.close(retarget: retarget) }
        channel.continuation.finish()
    }

    /// NSWorkspace reports app switches but not a second window of the
    /// same app. Retire the filter immediately, even if that window has
    /// stopped drawing and will never deliver another complete frame.
    func observe(_ app: App, window: AXUIElement? = nil) -> AXObserver? {
        var observer: AXObserver?
        guard AXObserverCreate(app.pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<LiveWindow>.fromOpaque(context).takeUnretainedValue().close(retarget: true)
        }, &observer) == .success, let observer else { return nil }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var installed = false
        func watch(_ target: AXUIElement, _ names: [String]) {
            for name in names where AXObserverAddNotification(observer, target, name as CFString, context) == .success {
                installed = true
            }
        }
        let root = AXUIElementCreateApplication(app.pid)
        watch(root, [kAXFocusedWindowChangedNotification])
        if let window {
            watch(window, [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                           kAXTitleChangedNotification, kAXMovedNotification, kAXResizedNotification])
        } else {
            // While paused there is no SCStream. Wait for a signal that the
            // app may have a readable window, without polling or reading pixels.
            watch(root, [kAXWindowCreatedNotification, kAXFocusedUIElementChangedNotification,
                         kAXLayoutChangedNotification, kAXTitleChangedNotification])
        }
        guard installed else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return observer
    }

    func waitForChange() async -> Bool {
        var iterator = channel.stream.makeAsyncIterator()
        _ = await iterator.next()
        return !Task.isCancelled && retarget
    }

    func stopObserving(_ observer: AXObserver?) {
        guard let observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        // The callback uses unretained context and only runs on this loop.
        // A callback already in progress must outlive removal on the AX queue.
        DispatchQueue.main.async { [self] in withExtendedLifetime(self) {} }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { close() }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { close(); return }
        switch status {
        case .idle, .started: return
        case .complete: break
        case .suspended: close(retarget: true); return
        default: close(); return
        }
        guard let tick = info[.displayTime] as? UInt64, let pixels = buffer.imageBuffer else { close(); return }
        let now = mach_absolute_time()
        guard let sequence = gate.withLock({ $0.startFrame(displayedAt: tick, now: now) }) else { return }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let elapsed = Double(now - tick) * Double(timebase.numer) / Double(timebase.denom)
        guard elapsed < 550_000_000 else { return }
        let received = ContinuousClock.now - .nanoseconds(Int(elapsed))
        guard let image = Self.copyPixels(pixels), current(sequence) else { return }
        channel.continuation.yield(Frame(image: image, sequence: sequence, received: received))
    }

    /// Copy out of the WindowServer pool on its serial queue. No IOSurface
    /// or CMSampleBuffer is held while checking the AX tree or doing inference.
    static func copyPixels(_ pixels: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        guard width > 0, height > 0, width <= 1536, height <= 1536, stride >= 4 * width,
              let base = CVPixelBufferGetBaseAddress(pixels),
              let data = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), stride * height),
              let provider = CGDataProvider(data: data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    static func configure(_ config: SCStreamConfiguration, lowPower: Bool) {
        // Only changed frames incur a copy and a fresh AX check. Keep the
        // same pixels as a still so verification never depends on rescaling.
        config.minimumFrameInterval = CMTime(value: 1, timescale: lowPower ? 1 : 4)
        config.queueDepth = 3
    }

    @concurrent func run(_ screen: Screen,
                         consume: @escaping @Sendable (WindowImage, Frame) async throws -> Void) async throws {
        let (window, filter, config) = try await WindowImage.source(screen)
        Self.configure(config, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let queue = DispatchQueue(label: "Skydive.WindowFrames", qos: .utility)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try Task.checkCancellation()
        guard !gate.withLock({ $0.closed }) else { return }
        try await stream.startCapture()
        do {
            try Task.checkCancellation()
            for await frame in channel.stream {
                guard current(frame.sequence) else { continue }
                let image = WindowImage(image: frame.image, bounds: window.frame, id: window.windowID)
                try await consume(image, frame)
            }
        } catch {
            close()
            try? await stream.stopCapture()
            throw error
        }
        close()
        try? await stream.stopCapture()
    }
}
