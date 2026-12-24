import CryptoKit
import Foundation
import Synchronization

public struct GemmaError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct GemmaOption: Codable, Equatable, Sendable {
    public let role: String
    public let label: String
    public init(role: String, label: String) { self.role = role; self.label = label }
}

/// Confidence is conditional on the supplied options and "none"; it is not
/// calibrated certainty that an action is correct.
public struct GemmaDecision: Codable, Equatable, Sendable {
    public let index: Int?
    public let confidence: Double
    public let prefillMs: Double
    public let decideMs: Double
    public init(index: Int?, confidence: Double, prefillMs: Double = 0, decideMs: Double = 0) {
        self.index = index; self.confidence = confidence; self.prefillMs = prefillMs; self.decideMs = decideMs
    }
}

public struct GemmaPoint: Codable, Equatable, Sendable {
    /// Fractions of image width/height, respectively, from the top-left.
    public let x: Double
    public let y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// Gemma 4 E2B Skyfall, entirely local. Native engine calls are serialized off
/// the UI executor, and the engine is not loaded until first use.
public final class GemmaModel: Sendable {
    public static let modelFilename = "gemma-4-E2B-skyfall_coreai_4k.litertlm"
    public static let maximumOptions = Prompt.ids.count
    private static let queue = DispatchQueue(label: "Skydive.Gemma", qos: .userInitiated)
    private let state: InferenceState

    public init(modelURL: URL? = nil, runtimeDirectory: URL? = nil) {
        state = InferenceState(model: modelURL ?? Self.defaultModel, runtime: runtimeDirectory)
    }

    public static var defaultModel: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/skydive/models")
            .appendingPathComponent(modelFilename)
    }

    /// Load and warm the scoring path (compiling on the first run). Returns
    /// the initial setup time in milliseconds.
    public func prepare() async throws -> Double {
        try await perform { try $0.warm() }
    }

    /// No synthetic decision, OCR, image or prefix. A real query pays
    /// only for the path it actually needs.
    package func loadWeights() async throws {
        _ = try await perform { try $0.prepare() }
    }

    public func decide(options: [GemmaOption], task: String, in app: String? = nil) async throws -> GemmaDecision {
        try Task.checkCancellation()
        guard options.count <= Self.maximumOptions else {
            throw GemmaError("At most \(Self.maximumOptions) UI candidates can be scored in one decision")
        }
        if options.isEmpty { return GemmaDecision(index: nil, confidence: 1, prefillMs: 0, decideMs: 0) }
        let first = try await perform { try $0.decide(options: options, task: task, app: app) }
        // The compact app-aware prompt is better at paraphrases. When it
        // hesitates, ask the trained selector, which is better at abstaining.
        guard app != nil, first.confidence < 0.99 else { return first }
        let second = try await perform { try $0.decide(options: options, task: task, synonyms: true) }
        return GemmaDecision(index: second.index, confidence: second.confidence,
                             prefillMs: first.prefillMs + second.prefillMs, decideMs: first.decideMs + second.decideMs)
    }

    public func generate(prompt: String, maxTokens: Int = 256) async throws -> String {
        try await converse(image: nil, question: prompt, maxTokens: maxTokens)
    }

    /// Pass encoded PNG or JPEG data; the runtime receives the bytes in memory.
    public func answer(image: Data, question: String, maxTokens: Int = 256) async throws -> String {
        try await converse(image: image, question: question, maxTokens: maxTokens)
    }

    public func ground(image: Data, target: String) async throws -> GemmaPoint? {
        let name = target.lowercased().hasPrefix("the ") ? target : "the " + target
        // A pop-up often shows the value rather than its label, which can
        // be across the window. Aim inside the actual menu.
        let center = name.lowercased().hasSuffix(" dropdown") ? "the center of " : ""
        let query = "Point to \(center)\(name). Reply as {\"point\": [y,x]} or null, no markdown."
        let raw = try await answer(image: image, question: query, maxTokens: 32)
        if raw == "null" { return nil }
        return try Prompt.point(raw)
    }

    /// Drop the last screen's prompt and KV cache without reloading weights.
    public func forgetScreen() {
        let state = state
        Self.queue.async { state.base = nil; state.baseKey = nil }
    }

    /// Drops the cached prefix and weights; another request loads them again.
    /// Unload runs after active requests complete.
    public func unload() async {
        let state = state
        await withCheckedContinuation { continuation in
            Self.queue.async {
                state.unload()
                continuation.resume()
            }
        }
    }

    deinit {
        let state = state
        Self.queue.async { state.unload() }
    }

    private func converse(image: Data?, question: String, maxTokens: Int) async throws -> String {
        guard (1...2048).contains(maxTokens), image?.isEmpty != true else {
            throw GemmaError("Invalid generation limit or image")
        }
        return try await perform {
            try $0.engineReady().converse(message: Prompt.message(image: image, question: question), maxTokens: Int32(maxTokens))
        }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable (InferenceState) throws -> T) async throws -> T {
        let ticket = RequestTicket<T>()
        let state = state
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ticket.enqueue(continuation) { try operation(state) }
            }
        } onCancel: {
            ticket.cancel()
        }
    }

    // The ticket clears a cancelled queued operation (including image/label
    // data) immediately. Native work already in progress completes on the
    // same executor before its result can be discarded.
    final class RequestTicket<T: Sendable>: Sendable {
        private struct Pending: Sendable {
            let continuation: CheckedContinuation<T, Error>
            let operation: @Sendable () throws -> T
        }
        private struct State: Sendable {
            var cancelled = false
            var pending: Pending?
        }
        private let state = Mutex(State())

        func enqueue(_ continuation: CheckedContinuation<T, Error>, operation: @escaping @Sendable () throws -> T) {
            let queued = state.withLock {
                guard !$0.cancelled else { return false }
                $0.pending = Pending(continuation: continuation, operation: operation)
                return true
            }
            guard queued else { continuation.resume(throwing: CancellationError()); return }
            GemmaModel.queue.async { self.run() }
        }

        private func run() {
            let pending = state.withLock {
                let pending = $0.pending
                $0.pending = nil
                return pending
            }
            guard let pending else { return }
            let result = Result { try pending.operation() }
            if state.withLock({ $0.cancelled }) {
                pending.continuation.resume(throwing: CancellationError())
            } else { pending.continuation.resume(with: result) }
        }

        func cancel() {
            let pending = state.withLock {
                $0.cancelled = true
                let pending = $0.pending
                $0.pending = nil
                return pending
            }
            pending?.continuation.resume(throwing: CancellationError())
        }
    }
}

private final class InferenceState: @unchecked Sendable {
    // Mutable properties are used only on GemmaModel.queue.
    let model: URL
    let runtime: URL?
    var engine: Engine?
    var base: Session?
    var baseKey: String?
    var loadMs = 0.0
    var warmed = false

    init(model: URL, runtime: URL?) { self.model = model; self.runtime = runtime }
    func prepare() throws -> Double {
        if engine == nil {
            let fm = FileManager.default
            guard fm.fileExists(atPath: model.path) else { throw GemmaError("Gemma model not found. Run scripts/setup-gemma.sh.") }
            let runtime = try runtime ?? Self.locateRuntime()
            let dylibs = ["liblitert-lm.dylib", "libLiteRtDispatch_AppleCoreAI.dylib"]
            for dylib in dylibs where !fm.fileExists(atPath: runtime.appendingPathComponent(dylib).path) {
                throw GemmaError("Gemma runtime missing \(dylib). Run scripts/setup-gemma.sh.")
            }
            // Keep compiled artifacts separate across different local models
            // and runtime versions, including replacements of a custom model.
            let attrs = try model.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let version = "litert-0.21.0.dev20261217-coreai-2.6.0.dev20261218"
            let key = SHA256.hash(data: Data("\(model.path)|\(attrs.fileSize ?? 0)|\(attrs.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(version)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            let cache = model.deletingLastPathComponent().appendingPathComponent("litert-cache/\(key)")
            let start = DispatchTime.now()
            engine = try Engine(model: model, runtime: runtime, cache: cache)
            loadMs = elapsed(start)
        }
        return loadMs
    }

    func warm() throws -> Double {
        let load = try prepare()
        if !warmed {
            let start = DispatchTime.now()
            let _ = try decide(options: [GemmaOption(role: "AXButton", label: "Save")], task: "Save")
            base = nil
            baseKey = nil
            loadMs = load + elapsed(start)
        }
        return loadMs
    }

    func engineReady() throws -> Engine {
        _ = try prepare()
        guard let engine else { throw GemmaError("Gemma failed to initialize") }
        return engine
    }

    func decide(options: [GemmaOption], task: String, app: String? = nil, synonyms: Bool = false) throws -> GemmaDecision {
        let engine = try engineReady()
        let prefix = Prompt.prefix(options, app: app, synonyms: synonyms)
        var prefillMs = 0.0
        if base == nil || baseKey != prefix {
            base = nil
            baseKey = nil
            let start = DispatchTime.now()
            let session = try engine.session()
            try session.prefill(prefix)
            base = session
            baseKey = prefix
            prefillMs = elapsed(start)
        }
        guard let base else { throw GemmaError("Missing Gemma prefix") }
        let start = DispatchTime.now()
        let session = try base.clone()
        try session.prefill(Prompt.suffix(task))
        let scores = try session.score(Array(Prompt.ids.prefix(options.count)) + ["none"])
        let (best, confidence) = try Prompt.best(scores)
        warmed = true
        return GemmaDecision(index: best == options.count ? nil : best, confidence: confidence, prefillMs: prefillMs, decideMs: elapsed(start))
    }

    func unload() {
        base = nil
        baseKey = nil
        engine = nil
        loadMs = 0
        warmed = false
    }

    static func locateRuntime() throws -> URL {
        let fm = FileManager.default
        func valid(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("liblitert-lm.dylib").path)
                && fm.fileExists(atPath: url.appendingPathComponent("libLiteRtDispatch_AppleCoreAI.dylib").path)
        }
        if let frameworks = Bundle.main.privateFrameworksURL, valid(frameworks) { return frameworks }
        if Bundle.main.bundleURL.pathExtension == "app" {
            throw GemmaError("The app bundle does not include its Gemma runtime")
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        for start in [executable.deletingLastPathComponent(), URL(fileURLWithPath: fm.currentDirectoryPath)] {
            var dir = start
            while dir.path != "/" {
                let runtime = dir.appendingPathComponent(".build/gemma/runtime")
                if valid(runtime) { return runtime }
                dir = dir.deletingLastPathComponent()
            }
        }
        throw GemmaError("Gemma runtime not found. Run scripts/setup-gemma.sh.")
    }
}

private func elapsed(_ start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}
