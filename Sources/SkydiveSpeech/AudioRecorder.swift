import AudioToolbox
import AVFoundation
import CoreAudio
import Dispatch
import Synchronization

public enum SpeechError: LocalizedError {
    case microphonePermission
    case noInputDevice
    case audioFailure(OSStatus)
    case audioOverflow
    case inputChanged
    case utteranceTooLong
    case modelUnavailable(URL)

    public var errorDescription: String? {
        switch self {
        case .microphonePermission: "Microphone access is required."
        case .noInputDevice: "No microphone input device is available."
        case .audioFailure(let status): "Microphone audio failed (\(status))."
        case .audioOverflow: "Microphone audio could not be processed in time."
        case .inputChanged: "The microphone or its format changed. Start a new voice recording."
        case .utteranceTooLong: "That voice command was too long. Try a shorter command."
        case .modelUnavailable(let folder): "The local speech model is missing from \(folder.path)."
        }
    }
}

@MainActor
protocol SpeechCapture: AnyObject {
    var onAvailable: (() -> Void)? { get set }
    var firstSampleTime: ContinuousClock.Instant? { get }
    func prepare() throws
    func start() throws
    func stop()
    func drain(_ consume: (UnsafeBufferPointer<Float>) -> Void) throws
}

/// Direct AUHAL input, adapted from the measured TinyMic capture path. The converter and buffers
/// are set up only after permission is granted. The callback performs no allocation, logging or UI work.
/// A coalescing DispatchSource signals the consumer, and an SPSC ring decouples it from the audio thread.
@MainActor
final class AudioRecorder: SpeechCapture {
    var onAvailable: (() -> Void)?
    var firstSampleTime: ContinuousClock.Instant? { io.firstSampleTime }
    private let source = DispatchSource.makeUserDataAddSource(queue: .main)
    private let io: IOContext
    private struct InputRoute: Equatable, Sendable {
        let device: AudioDeviceID
        let rate: Double
        let channels: Int
    }
    private var configured: InputRoute?
    private var isRecording = false
    private var routeMonitor: RouteMonitor?
    private var routeGeneration = 0
    private var routeChanged = false
    private let stopQueue = DispatchQueue(label: "skydive.audio-stop", qos: .userInteractive)

    init() {
        io = IOContext(source: source)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.onAvailable?() }
        }
        source.activate()
    }

    deinit {
        source.cancel()
        io.closeGate()
        let io = io
        stopQueue.async { io.stopUnit() }
    }

    func prepare() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw SpeechError.microphonePermission
        }
        if !isRecording { _ = try configuredUnit() }
    }

    func start() throws {
        try prepare()
        guard !isRecording, let unit = io.unit, let configured else { return }
        routeChanged = false
        routeGeneration += 1
        let generation = routeGeneration
        let monitor = RouteMonitor { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRecording, self.routeGeneration == generation,
                      Self.currentRoute() != configured else { return }
                self.routeChanged = true
                self.configured = nil
                self.onAvailable?()
            }
        }
        // Only active capture observes the route; between sessions start() follows it lazily.
        try monitor.observe(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        try monitor.observe(configured.device, kAudioDevicePropertyNominalSampleRate)
        try monitor.observe(configured.device, kAudioDevicePropertyDeviceIsAlive)
        try monitor.observe(configured.device, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
        // Catch a change in the small interval between configuration and listener registration.
        guard Self.currentRoute() == configured else {
            self.configured = nil
            throw SpeechError.inputChanged
        }
        routeMonitor = monitor
        io.begin()
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            io.closeGate()
            routeGeneration += 1
            routeMonitor = nil
            self.configured = nil
            stopQueue.async { [io] in io.stopUnit() }
            throw SpeechError.audioFailure(status)
        }
        isRecording = true
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        io.closeGate()
        // A release can arrive before the asynchronously delivered route notification.
        // Validate the final recording before stopping the device (which may itself
        // change a Bluetooth microphone's format).
        if Self.currentRoute() != configured {
            routeChanged = true
            configured = nil
        }
        stopQueue.async { [io] in io.stopUnit() }
        routeGeneration += 1
        routeMonitor = nil
    }

    func drain(_ consume: (UnsafeBufferPointer<Float>) -> Void) throws {
        if routeChanged { throw SpeechError.inputChanged }
        do {
            try io.drain(consume)
        } catch {
            configured = nil  // rebuild converter/unit format on retry, rather than reuse a failed route
            throw error
        }
    }

    private func configuredUnit() throws -> AudioUnit {
        stopQueue.sync {}
        guard let route = Self.currentRoute() else { throw SpeechError.noInputDevice }
        let unit = try io.unit ?? makeUnit()
        if configured == route { return unit }
        configured = nil
        AudioUnitUninitialize(unit)

        var deviceID = route.device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)))
        var client = monoFloat(rate: route.rate)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))
        if route.channels > 1 {
            var firstChannel: Int32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, &firstChannel, 4))
        }
        try check(io.useConverter(from: client))
        try check(AudioUnitInitialize(unit))
        configured = route
        return unit
    }

    private func makeUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var created: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else { throw SpeechError.noInputDevice }
        try check(AudioComponentInstanceNew(component, &created))
        guard let instance = created else { throw SpeechError.noInputDevice }
        var on: UInt32 = 1, off: UInt32 = 0
        var frames = IOContext.scratchFrames
        var callback = AURenderCallbackStruct(inputProc: captureCallback, inputProcRefCon: Unmanaged.passUnretained(io).toOpaque())
        do {
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4))
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4))
            try check(AudioUnitSetProperty(instance, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, 4))
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        } catch {
            AudioComponentInstanceDispose(instance)
            throw error
        }
        io.unit = instance
        return instance
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw SpeechError.audioFailure(status) }
    }

    private static func currentRoute() -> InputRoute? {
        guard let device = defaultInputDevice(), let rate = sampleRate(of: device),
              rate.isFinite, rate > 0, let channels = inputChannels(of: device), channels > 0 else { return nil }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr, alive != 0 else { return nil }
        return InputRoute(device: device, rate: rate, channels: channels)
    }

    private static func inputChannels(of device: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                  mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return nil }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, memory) == noErr else { return nil }
        return UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func defaultInputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func sampleRate(of device: AudioDeviceID) -> Double? {
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr ? rate : nil
    }
}

/// Registers CoreAudio property-change callbacks only during an open recording. Its deinitializer
/// unregisters the exact blocks, including on a partial registration failure or recorder teardown.
private final class RouteMonitor: @unchecked Sendable {
    private var registrations: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private let block: AudioObjectPropertyListenerBlock

    init(changed: @escaping @Sendable () -> Void) {
        block = { _, _ in changed() }
    }

    func observe(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                  mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectAddPropertyListenerBlock(object, &address, .main, block)
        guard status == noErr else { throw SpeechError.audioFailure(status) }
        registrations.append((object, address))
    }

    deinit {
        for (object, address) in registrations {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
    }
}

private let targetSampleRate: Double = 16_000

private func monoFloat(rate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
}

/// One producer (AUHAL), one consumer (main actor). Publication of the write/read indices transfers
/// ownership of ring regions. Configuration and reset happen only with the capture gate closed.
private final class IOContext: @unchecked Sendable {
    static let scratchFrames: UInt32 = 4096
    private static let capacity = 65_536 // ~4 s main-actor scheduling headroom, 256 KiB
    var unit: AudioUnit?
    private let source: DispatchSourceUserDataAdd
    private var converter: AudioConverterRef?
    private var ratio = 1.0
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: Int(scratchFrames))
    private var converted: UnsafeMutablePointer<Float>?
    private var pendingFrames: UInt32 = 0
    private let ring = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let write = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    // Published with the first ring write. Convert once on the consumer,
    // never call Foundation or allocate on the real-time render thread.
    private var firstHostTime: UInt64 = 0
    private(set) var firstSampleTime: ContinuousClock.Instant?
    private let error = Atomic<OSStatus>(0)
    private let capturing = Atomic<Bool>(false)
    private let inCapture = Atomic<Bool>(false)

    init(source: DispatchSourceUserDataAdd) {
        self.source = source
        ring.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        if let unit { AudioComponentInstanceDispose(unit) }
        if let converter { AudioConverterDispose(converter) }
        converted?.deallocate()
        scratch.deallocate()
        ring.deinitialize(count: Self.capacity)
        ring.deallocate()
    }

    func useConverter(from format: AudioStreamBasicDescription) -> OSStatus {
        if let converter { AudioConverterDispose(converter); self.converter = nil }
        converted?.deallocate()
        converted = nil
        ratio = targetSampleRate / format.mSampleRate
        guard ratio.isFinite, ratio <= 8 else { return kAudio_ParamError }
        guard format.mSampleRate != targetSampleRate else { return noErr }
        var from = format
        var to = monoFloat(rate: targetSampleRate)
        let status = AudioConverterNew(&from, &to, &converter)
        if status == noErr {
            converted = .allocate(capacity: Int((Double(Self.scratchFrames) * ratio).rounded(.up)) + 1)
        }
        return status
    }

    func begin() {
        if let converter { AudioConverterReset(converter) }
        firstHostTime = 0
        firstSampleTime = nil
        write.store(0, ordering: .relaxed)
        read.store(0, ordering: .relaxed)
        error.store(0, ordering: .relaxed)
        capturing.store(true, ordering: .sequentiallyConsistent)
    }

    func closeGate() {
        capturing.store(false, ordering: .sequentiallyConsistent)
        while inCapture.load(ordering: .sequentiallyConsistent) { sched_yield() }
    }

    func stopUnit() {
        if let unit { AudioOutputUnitStop(unit) }
    }

    func drain(_ consume: (UnsafeBufferPointer<Float>) -> Void) throws {
        let status = error.load(ordering: .acquiring)
        if status == Self.overflow { throw SpeechError.audioOverflow }
        if status != noErr { throw SpeechError.audioFailure(status) }
        let start = read.load(ordering: .relaxed)
        let end = write.load(ordering: .acquiring)
        let count = end - start
        guard count > 0 else { return }
        if start == 0, firstHostTime != 0 {
            let now = ContinuousClock.now
            let tick = mach_absolute_time()
            if firstHostTime <= tick {
                firstSampleTime = now - .seconds(AVAudioTime.seconds(forHostTime: tick - firstHostTime))
            }
        }
        let index = start % Self.capacity
        let first = min(count, Self.capacity - index)
        consume(UnsafeBufferPointer(start: ring + index, count: first))
        if count > first { consume(UnsafeBufferPointer(start: ring, count: count - first)) }
        read.store(end, ordering: .releasing)
    }

    func capture(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>,
                 _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        inCapture.store(true, ordering: .sequentiallyConsistent)
        defer { inCapture.store(false, ordering: .releasing) }
        guard capturing.load(ordering: .sequentiallyConsistent), let unit,
              error.load(ordering: .relaxed) == noErr else { return noErr }
        guard frames <= Self.scratchFrames else { return report(Self.overflow) }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: scratch))
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
        guard status == noErr else { return report(status) }
        if write.load(ordering: .relaxed) == 0, firstHostTime == 0, timestamp.pointee.mFlags.contains(.hostTimeValid) {
            firstHostTime = timestamp.pointee.mHostTime
        }

        if let converter, let converted {
            pendingFrames = frames
            var produced = UInt32(Int((Double(frames) * ratio).rounded(.up)) + 1)
            var output = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: produced * 4, mData: converted))
            let result = AudioConverterFillComplexBuffer(
                converter, supplySlice, Unmanaged.passUnretained(self).toOpaque(), &produced, &output, nil)
            guard result == noErr || result == noMoreInput else { return report(result) }
            return append(converted, count: Int(produced))
        }
        return append(scratch, count: Int(frames))
    }

    private func append(_ samples: UnsafePointer<Float>, count: Int) -> OSStatus {
        guard count > 0 else { return noErr }
        let start = write.load(ordering: .relaxed)
        guard count <= Self.capacity - (start - read.load(ordering: .acquiring)) else { return report(Self.overflow) }
        let index = start % Self.capacity
        let first = min(count, Self.capacity - index)
        (ring + index).update(from: samples, count: first)
        if count > first { ring.update(from: samples + first, count: count - first) }
        write.store(start + count, ordering: .releasing)
        source.add(data: 1)
        return noErr
    }

    private static let overflow: OSStatus = -98760
    private func report(_ status: OSStatus) -> OSStatus {
        error.store(status, ordering: .releasing)
        source.add(data: 1)
        return noErr // consumer closes the capture gate and reports the error
    }

    func supply(_ packets: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        if pendingFrames == 0 {
            packets.pointee = 0
            return noMoreInput
        }
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: pendingFrames * 4, mData: scratch)
        packets.pointee = pendingFrames
        pendingFrames = 0
        return noErr
    }
}

private let noMoreInput: OSStatus = 1
private nonisolated let captureCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<IOContext>.fromOpaque(refCon).takeUnretainedValue().capture(flags, timestamp, bus, frames)
}

private nonisolated let supplySlice: AudioConverterComplexInputDataProc = { _, packets, data, _, userData in
    Unmanaged<IOContext>.fromOpaque(userData!).takeUnretainedValue().supply(packets, data)
}
