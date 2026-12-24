import CoreText
import Foundation
import ImageIO
import SkydiveGemma
import UniformTypeIdentifiers
import Vision

/// This process has no app controls, hotkey, screen capture or microphone.
/// Closing the parent's private pipe releases even the native runtime's
/// allocator and accelerator caches, not just the model handles.
@main
enum EngineMain {
    static func main() async {
        do {
            let io = try Messages(input: .standardInput, output: .standardOutput)
            let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            let directory = exe.deletingLastPathComponent()
            let runtime = directory.lastPathComponent == "Helpers" ?
                directory.deletingLastPathComponent().appending(path: "Frameworks") : nil
            let model = GemmaModel(runtimeDirectory: runtime)
            while let command = try io.receive(Inquiry.self) {
                do { try io.send(try await respond(to: command, with: model)) }
                catch let error as GemmaError { try io.send(Reply.failed(error.message)) }
                catch { try io.send(Reply.failed("I couldn’t read that window on this Mac.")) }
            }
            await model.unload()
        } catch { exit(EXIT_FAILURE) }
    }

    private static func respond(to job: Inquiry, with model: GemmaModel) async throws -> Reply {
        switch job {
        case .loadWeights:
            try await model.loadWeights()
            return .ready
        case .prepareImages:
            // Allocate the visual path on a blank tile. This helper has
            // neither screen access nor the text of the user's draft.
            let data = NSMutableData()
            guard let context = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let tile = context.makeImage(),
                  let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return .ready }
            CGImageDestinationAddImage(dest, tile, nil)
            if CGImageDestinationFinalize(dest) { _ = try await model.answer(image: data as Data, question: "Color?", maxTokens: 1) }
            return .ready
        case .prepare:
            let ocr = TextReader.warmup
            _ = try await model.prepare()
            guard TextReader.ready(within: .milliseconds(0)) else { return .preparingOCR }
            try await ocr.value
            return .ready
        case let .select(options, task, app):
            return .selection(try await model.decide(options: options, task: task, in: app))
        case let .locate(data, phrase, alias):
            if TextReader.ready(within: .milliseconds(250)),
               let exact = try TextReader.match(phrase, alias: alias, in: data) { return exact }
            return .point(try await model.ground(image: data, target: phrase))
        case .highlightedRow(let data):
            guard TextReader.ready(within: .milliseconds(250)) else { return .point(nil) }
            let (pixels, labels) = try TextReader.layout(in: data)
            guard let index = HighlightedRow.index(in: pixels, boxes: labels.map(\.1)) else { return .point(nil) }
            return .textBox(labels[index].0, labels[index].1)
        case .singleLabel(let data):
            guard TextReader.ready(within: .milliseconds(450)) else { return .preparingOCR }
            return .singleLabel(try TextReader.singleLabel(in: data))
        case .switches(let data):
            guard TextReader.ready(within: .milliseconds(250)) else { return .switches([:]) }
            let (pixels, labels) = try TextReader.layout(in: data)
            var states = [String: Bool]()
            for (i, on) in SwitchRows.read(pixels, boxes: labels.map(\.1)) {
                guard states.updateValue(on, forKey: labels[i].0) == nil else { return .switches([:]) }
            }
            return .switches(states)
        case let .answer(image, question, limit, read):
            if let image {
                if let read, TextReader.ready(within: .milliseconds(300)),
                   let value = try? TextReader.value(read, in: image) { return .readValue(value) }
                return .answer(try await model.answer(image: image, question: question, maxTokens: limit))
            }
            return .answer(try await model.generate(prompt: question, maxTokens: limit))
        case .forget:
            model.forgetScreen()
            return .ready
        }
    }
}

enum TextReader {
    // Vision can take minutes to compile after signing a new binary. Don't
    // block the request pipe or the unrelated text model on that work.
    private static let finished = DispatchGroup()
    static let warmup: Task<Void, Error> = {
        finished.enter()
        return Task.detached(priority: .utility) {
            defer { finished.leave() }
            try prime()
        }
    }()

    static func ready(within delay: DispatchTimeInterval) -> Bool {
        _ = warmup
        return finished.wait(timeout: .now() + delay) == .success
    }

    // Fast OCR gave the same 0.5 confidence for both correct and badly
    // garbled labels on the M5. Use accurate, matching whole labels only.
    private static func recognize(_ handler: VNImageRequestHandler) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try handler.perform([request])
        return request.results ?? []
    }

    static func singleLabel(in image: Data) throws -> String? {
        let lines = try recognize(VNImageRequestHandler(data: image))
        guard lines.count == 1, let text = lines[0].topCandidates(1).first, text.confidence > 0.5 else { return nil }
        return text.string
    }

    static func value(_ question: ScreenReading, in image: Data) throws -> String? {
        let lines = try recognize(VNImageRequestHandler(data: image))
        return question.read(lines.compactMap { line in
            line.topCandidates(1).first.map { ($0.string, $0.confidence, line.boundingBox) }
        }, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    static func match(_ target: String, alias: String?, in image: Data) throws -> Reply? {
        let labels = try recognize(VNImageRequestHandler(data: image)).compactMap { observation in
            observation.topCandidates(1).first.map { ($0, observation.boundingBox) }
        }
        for name in [target, alias].compactMap({ $0 }) {
            let matches = labels.filter { $0.0.string.compare(name, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
            guard matches.count < 2 else { throw GemmaError("Multiple labels match. Choose a more specific target.") }
            if let (text, rect) = matches.first {
                return text.confidence > 0.5 ? .textBox(text.string, rect) : nil
            }
        }
        return nil
    }

    static func layout(in image: Data) throws -> (CGImage, [(String, CGRect)]) {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw GemmaError("Unreadable window image.") }
        let labels = try recognize(VNImageRequestHandler(cgImage: pixels)).compactMap { observation -> (String, CGRect)? in
            guard let text = observation.topCandidates(1).first, text.confidence > 0.5 else { return nil }
            return (text.string, observation.boundingBox)
        }
        return (pixels, labels)
    }

    /// Compile Vision's first-use resources with a synthetic label, not
    /// anyone's screen. No Screen Recording permission is required.
    private static func prime() throws {
        guard let canvas = CGContext(data: nil, width: 320, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 320, height: 96))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Skydive", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 22, nil)
        ]))
        canvas.textPosition = CGPoint(x: 24, y: 44)
        CTLineDraw(line, canvas)
        if let image = canvas.makeImage() { _ = try recognize(VNImageRequestHandler(cgImage: image)) }
    }
}
