import Foundation

/// Sample-clock based endpoint detection: no polling or wall-clock timers, and no microphone dependency.
/// The short ring preserves consonants before the onset decision; trailing silence is trimmed before inference.
struct SpeechSegmenter {
    static let sampleRate = 16_000
    private static let frameSize = 320  // 20 ms
    private static let prerollFrames = 12  // normally 240 ms, including the onset frames
    private static let historyFrames = 40  // up to 800 ms for quiet leading words
    private static let endFrames = 18 // 360 ms pause
    private static let clauseFrames = 45 // 900 ms for an unfinished clause
    private static let trailingFrames = 8  // 160 ms: keep quiet word endings across frame boundaries
    static let maximumSamples = 30 * sampleRate // below the engine's 35-second window
    static let minimumSamples = 2 * frameSize

    enum Event {
        case onset(offset: Duration, adjoining: Bool)
        case utterance([Float])
        case tooLong
    }

    private var meterPhase = 2
    private var peak: Float = 0
    private var pendingLevel: Float?
    private let continuous: Bool
    private var frame = [Float](repeating: 0, count: frameSize)
    private var filled = 0
    private var frames = 0
    private var onsetFrame = 0
    private var boundary: Int?
    private var history = [Float](repeating: 0, count: historyFrames * frameSize)
    private var levels = [Float](repeating: 0, count: historyFrames)
    private var historyWrite = 0
    private var historyCount = 0
    private var audio: [Float] = []
    private var active = false
    private var voiced = 0
    private var quiet = 0
    private var high1 = HighPass(), high2 = HighPass(), high3 = HighPass(), high4 = HighPass()
    private var inputPower: Float = 0
    private var power: Float = 0
    private var bandFiltered: Float = 0
    private var bandPower: Float = 0
    private var noise: Float = 0.000001
    private var bandNoise: Float = 0.000001
    private var lastFramePower: Float = 0

    init(continuous: Bool) { self.continuous = continuous }

    // One biquad with two zeros at DC. Keep filter state across drains
    // and utterances so a new buffer doesn't create a transient.
    private struct HighPass {
        var first: Float = 0, second: Float = 0

        mutating func apply(_ x: Float, _ a: Float, _ b: Float) -> Float {
            let y = x + first
            first = second + a * y - 2 * x
            second = x - b * y
            return y
        }
    }

    // A delayed main actor can receive both halves in a single drain.
    // Mark proximity on the sample clock, not on decoder completion.
    var canContinue: Bool { boundary != nil }
    mutating func acceptBoundary() { boundary = nil }

    mutating func consume(_ input: UnsafeBufferPointer<Float>, emit: (Event) -> Void) {
        if !continuous { audio.append(contentsOf: input) }
        for x in input {
            frame[filled] = x
            filled += 1
            // Reject changing motor noise even after a silent mic start.
            // Chebyshev I high-pass, order 8, 318 Hz at 16 kHz, 0.4 dB
            // ripple, gain factored out. Never filter the recognizer input.
            let a = high1.apply(x, 1.420805694, 0.543205801)
            let b = high2.apply(a, 1.834722049, 0.874415914)
            let c = high3.apply(b, 1.936634847, 0.956983360)
            let voice = high4.apply(c, 1.973506545, 0.988712254) * 0.632710037
            inputPower += x * x
            power += voice * voice
            // Lower formants carry more energy below ~1 kHz than fan hiss.
            bandFiltered += 0.35 * (voice - bandFiltered)
            bandPower += bandFiltered * bandFiltered
            if filled == Self.frameSize {
                processFrame(emit: emit)
                filled = 0
                inputPower = 0
                power = 0
                bandPower = 0
            }
        }
    }

    // Between onset and reset the buffer is append-only. Equal prefix lengths within one
    // onset therefore identify exactly the same samples, even if speech resumes mid-drain.
    func tentativeCount(lowPower: Bool = false) -> Int? {
        // Keep the same trailing samples in both modes. Waiting
        // 240 ms on battery saver avoids decoding brief mid-sentence pauses.
        guard continuous, active, quiet >= (lowPower ? 12 : Self.trailingFrames) else { return nil }
        return retainedCount
    }

    private var retainedCount: Int {
        audio.count - (quiet - Self.trailingFrames) * Self.frameSize
    }

    func tentativeAudio() -> [Float]? {
        guard let tentativeCount = tentativeCount() else { return nil }
        // Make the snapshot only once the GPU is free. Don't share storage with the
        // growing buffer, which would force a full copy on the next frame.
        return Array(audio.prefix(tentativeCount))
    }

    /// Match the pinned English Nano Engine.split: only >35 seconds seals a section.
    /// First minimum RMS wins; the last 100 ms window is deliberately excluded.
    mutating func takeSection() -> [Float]? {
        let limit = 35 * Self.sampleRate, window = Self.sampleRate / 10
        guard !continuous, active, audio.count > limit else { return nil }
        var cut = limit - 5 * Self.sampleRate, best = Float.infinity
        for i in stride(from: cut, to: limit - window, by: window) {
            var energy: Float = 0
            for j in i..<(i + window) { energy += audio[j] * audio[j] }
            let rms = (energy / Float(window)).squareRoot()
            if rms < best { best = rms; cut = i }
        }
        let section = Array(audio.prefix(cut))
        audio.removeFirst(cut)
        return section
    }

    mutating func takeLevel() -> Float? {
        defer { pendingLevel = nil }
        return pendingLevel
    }

    private mutating func processFrame(emit: (Event) -> Void) {
        frames += 1
        // Filter decay must not extend speech past a silent frame.
        let meanPower = min(power, inputPower) / Float(Self.frameSize)
        let meanBand = min(bandPower, inputPower) / Float(Self.frameSize)
        // 30 meter updates per 50 audio frames. Preserve short peaks and
        // coalesce a delayed drain into one update instead of redrawing stale data.
        peak = max(peak, meanPower)
        meterPhase += 3
        if meterPhase >= 5 {
            meterPhase -= 5
            pendingLevel = max(pendingLevel ?? 0, min(1, peak.squareRoot()))
            peak = 0
        }
        defer { lastFramePower = meanPower }
        // If the filter rejected most power, require a stronger rise over
        // room noise to start or resume, not to finish a quiet syllable.
        let rumbling = power * 3 < inputPower && (!active || quiet >= 3)
        let rise: Float = rumbling ? 12 : (continuous ? 4 : 2.5)
        if frames == 1 {
            // Calibrate stationary noise, bounding the initial trigger
            // level rather than treating a moving motor as loud speech.
            noise = max(1e-8, min(meanPower, 0.000036))
            bandNoise = max(1e-8, min(meanBand, 0.00048 / rise))
            // A vowel can start inside the first frame. Use the quieter
            // first 5 ms to estimate the floor in that case, not the vowel.
            let head = frame.prefix(Self.frameSize / 4).reduce(Float(0)) { $0 + $1 * $1 } * 4
            if head < inputPower * 0.15, head == 0 || (meanBand > meanPower * 0.4 && power * 8 > inputPower) {
                bandNoise = max(1e-8, bandNoise * (head / inputPower))
            }
        }

        // High-frequency consonants ("s", "sh") may precede their voiced vowel by 150–200 ms.
        // Admit a growing, spectrally sharp onset as well as low-band speech; stationary broadband
        // sound alone cannot satisfy this repeated rise criterion.
        let sharp = meanBand < meanPower * 0.13
        let fricative = sharp
            && meanPower > max(0.000004, noise * 4)
            && meanPower > lastFramePower * 1.35

        if active {
            guard continuous else { return }
            audio.append(contentsOf: frame)
            // Only vowel-like frames get the lower continuation threshold.
            // Otherwise each peak of cycling fan noise can restart the pause.
            let isVoiced: Bool
            if meanBand < meanPower * 0.35 {
                // A distinct sibilant can still bridge two short pauses.
                isVoiced = meanPower > max(8e-8, noise * (sharp ? 2 : 4))
                if !fricative {
                    noise = adapt(noise, to: meanPower)
                    bandNoise = adapt(bandNoise, to: meanBand)
                }
            } else {
                isVoiced = meanPower > max(8e-7, noise * (rumbling ? 12 : 1.4))
                    || meanBand > max(2.1e-7, bandNoise * (rumbling ? 12 : 2))
            }
            quiet = isVoiced ? 0 : quiet + 1
            if quiet >= Self.endFrames {
                audio.removeLast(audio.count - retainedCount)
                emit(.utterance(audio))
                boundary = frames + Self.clauseFrames - quiet
                resetUtterance()
            } else if audio.count >= Self.maximumSamples || (frames - onsetFrame) * Self.frameSize >= Self.maximumSamples {
                // A forced split could run a partial command or let its
                // continuation supersede it. The input session rejects the
                // entire overlong utterance instead.
                emit(.tooLong)
                resetUtterance()
            }
            return
        }

        // A slow-rising, fast-falling background estimate supports changing ambient levels without
        // inflating the threshold during speech. The absolute floor excludes digital silence.
        // A soft vowel can fall below the normal power floor even in a
        // quiet room. Only lower it for an exceptionally clear rise.
        let clear = meanBand > max(1.3e-6, bandNoise * rise) || meanBand > max(7e-7, bandNoise * 16)
        let strong = fricative || (clear && meanBand > meanPower * 0.25)
        if !strong {
            noise = adapt(noise, to: meanPower)
            bandNoise = adapt(bandNoise, to: meanBand)
        }
        if continuous {
            // The first strong frame owns the onset. Give it the second
            // frame needed for detection even if it straddles the deadline.
            if let boundary, frames >= boundary, !strong { acceptBoundary() }
            levels[historyWrite] = meanBand > meanPower * 0.4 ? meanBand : 0
            frame.withUnsafeBufferPointer { source in
                history.withUnsafeMutableBufferPointer { dest in
                    (dest.baseAddress! + historyWrite * Self.frameSize).update(from: source.baseAddress!, count: Self.frameSize)
                }
            }
            historyWrite = (historyWrite + 1) % Self.historyFrames
            historyCount = min(historyCount + 1, Self.historyFrames)
        }
        voiced = strong ? voiced + 1 : 0
        guard voiced >= 2 else { return }
        active = true
        quiet = 0
        let lead = leadingFrames()
        if !canContinue { onsetFrame = frames - lead }
        if continuous {
            audio.reserveCapacity(Self.sampleRate)
            // Include 120 ms before a soft vowel for its initial consonant.
            let keep = min(historyCount, max(Self.prerollFrames, lead + 6))
            let first = (historyWrite + Self.historyFrames - keep) % Self.historyFrames * Self.frameSize
            let firstCount = min(history.count - first, keep * Self.frameSize)
            audio.append(contentsOf: history[first..<(first + firstCount)])
            audio.append(contentsOf: history[..<(keep * Self.frameSize - firstCount)])
        }
        // Still interrupt immediately. Until both fragments are classified
        // a pause must not make pre-review speech into new consent.
        emit(.onset(offset: .milliseconds(onsetFrame * 20), adjoining: canContinue))
        boundary = nil
    }

    // A quiet qualifier (“do not”) can precede the first strong syllable.
    // Only after a real trigger, look back for pairs of vowel-like frames
    // above the settled noise floor. Never reach across a full pause.
    private func leadingFrames() -> Int {
        let threshold = max(2.1e-7, bandNoise * 8)
        var lead = voiced, adjacent = false
        for depth in stride(from: voiced + 1, through: historyCount, by: 1) {
            if depth - lead > Self.endFrames + 1 { break }
            let index = (historyWrite + Self.historyFrames - depth) % Self.historyFrames
            let audible = levels[index] > threshold
            if audible && adjacent { lead = depth }
            adjacent = audible
        }
        return lead
    }

    private func adapt(_ estimate: Float, to power: Float) -> Float {
        // One sharp consonant must not raise the floor past the rest of a
        // quiet command. Sustained background changes still accumulate.
        max(1e-8, estimate + (power < estimate ? 0.24 : 0.07) * (min(power, estimate * 7) - estimate))
    }

    mutating func finish() -> [Float]? {
        guard active else { return nil }
        // A manual recording retains all samples (including very quiet initial words).
        // Only continuous segmentation needs the partial frame copied at the end.
        if continuous { audio.append(contentsOf: frame.prefix(filled)) }
        let result = audio
        resetUtterance()
        return result
    }

    private mutating func resetUtterance() {
        active = false
        voiced = 0
        quiet = 0
        // Older silence/speech must not leak into a new command.
        historyCount = 0
        historyWrite = 0
        audio = []
    }
}
