// Adapted from Skyfall (Kamil Pyc), MIT, commit 660335cb9220cb9ad1d5fc0aaf26fb249a54098d.
import Foundation

extension LitertLib {
    func check(_ status: LitertStatus, _ name: String) throws {
        // Native error strings may contain prompt or screenshot data.
        guard status == STATUS_OK else { throw GemmaError("LiteRT \(name) failed (status \(status))") }
    }

    func create(_ name: String, _ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> LitertStatus) throws -> UnsafeMutableRawPointer {
        var result: UnsafeMutableRawPointer?
        try check(call(&result), name)
        guard let result else { throw GemmaError("Missing LiteRT \(name) handle") }
        return result
    }
}

/// Engine/session handles never leave the serialized inference context.
final class Engine {
    let lib: LitertLib
    let pointer: UnsafeMutableRawPointer
    init(model: URL, runtime: URL, cache: URL) throws {
        let lib = try LitertLib.open(path: runtime.appendingPathComponent("liblitert-lm.dylib").path)
        try lib.check(lib.setMinLogLevel(1000), "disable logging")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let settings = try lib.create("engine settings") {
            lib.engineSettingsCreate(model.path, "npu", "gpu", "cpu", $0)
        }
        defer { _ = lib.engineSettingsDelete(settings) }
        try lib.check(lib.engineSettingsSetLitertDispatchLibDir(settings, runtime.path), "dispatch directory")
        try lib.check(lib.engineSettingsSetCacheDir(settings, cache.path), "compilation cache")
        try lib.check(lib.engineSettingsSetMaxNumTokens(settings, 4096), "context size")
        pointer = try lib.create("engine") { lib.engineCreate(settings, $0) }
        self.lib = lib
    }

    deinit { _ = lib.engineDelete(pointer) }

    private func withConfig<T>(maxTokens: Int32, rawPrompt: Bool, body: (UnsafeMutableRawPointer) throws -> T) throws -> T {
        let sampler = try lib.create("sampler") { lib.samplerParamsCreate(SAMPLER_TYPE_UNSPECIFIED, $0) }
        defer { _ = lib.samplerParamsDelete(sampler) }
        try lib.check(lib.samplerParamsSetTopK(sampler, 1), "top-k")
        try lib.check(lib.samplerParamsSetTemperature(sampler, 0), "temperature")
        let config = try lib.create("session config", lib.sessionConfigCreate)
        defer { _ = lib.sessionConfigDelete(config) }
        if rawPrompt { try lib.check(lib.sessionConfigSetApplyPromptTemplate(config, false), "raw prompt") }
        try lib.check(lib.sessionConfigSetSamplerParams(config, sampler), "sampler config")
        try lib.check(lib.sessionConfigSetMaxOutputTokens(config, maxTokens), "output size")
        return try body(config)
    }

    func session() throws -> Session {
        try withConfig(maxTokens: 1, rawPrompt: true) { config in
            let session = try lib.create("session") { lib.engineCreateSession(pointer, config, $0) }
            return Session(engine: self, pointer: session)
        }
    }

    func converse(message: String, maxTokens: Int32) throws -> String {
        try withConfig(maxTokens: maxTokens, rawPrompt: false) { session in
            let thinking = try lib.create("thinking config", lib.thinkingConfigCreate)
            defer { _ = lib.thinkingConfigDelete(thinking) }
            try lib.check(lib.thinkingConfigSetEnableThinking(thinking, false), "disable thinking")
            try lib.check(lib.thinkingConfigSetThinkingTokenBudget(thinking, 0), "thinking budget")
            let config = try lib.create("conversation config", lib.conversationConfigCreate)
            defer { _ = lib.conversationConfigDelete(config) }
            try lib.check(lib.conversationConfigSetSessionConfig(config, session), "conversation session config")
            try lib.check(lib.conversationConfigSetThinkingConfig(config, thinking), "conversation thinking config")
            let conversation = try lib.create("conversation") { lib.conversationCreate(pointer, config, $0) }
            defer { _ = lib.conversationDelete(conversation) }
            let args = try lib.create("conversation args", lib.conversationOptionalArgsCreate)
            defer { _ = lib.conversationOptionalArgsDelete(args) }
            try lib.check(lib.conversationOptionalArgsSetMaxOutputTokens(args, maxTokens), "conversation output size")
            let response = try lib.create("conversation response") { lib.conversationSendMessage(conversation, message, "{}", args, $0) }
            defer { _ = lib.jsonResponseDelete(response) }
            var json: UnsafePointer<CChar>?
            try lib.check(lib.jsonResponseGetString(response, &json), "response string")
            guard let json else { throw GemmaError("Missing conversation response") }
            return try Prompt.response(String(cString: json))
        }
    }
}

final class Session {
    let engine: Engine // Enforce destruction before the engine, even on error.
    let pointer: UnsafeMutableRawPointer
    private var lib: LitertLib { engine.lib }

    init(engine: Engine, pointer: UnsafeMutableRawPointer) {
        self.engine = engine
        self.pointer = pointer
    }

    deinit { _ = lib.sessionDelete(pointer) }

    func prefill(_ text: String) throws {
        let bytes = Array(text.utf8)
        try bytes.withUnsafeBufferPointer { buffer in
            let data = try lib.create("input data") { lib.inputDataCreate(INPUT_DATA_TYPE_TEXT, UnsafeMutableRawPointer(mutating: buffer.baseAddress), buffer.count, $0) }
            defer { _ = lib.inputDataDelete(data) }
            var input: UnsafeMutableRawPointer? = data
            try lib.check(lib.sessionRunPrefill(pointer, &input, 1), "prefill")
        }
    }

    func clone() throws -> Session {
        try Session(engine: engine, pointer: lib.create("clone") { lib.sessionClone(pointer, $0) })
    }

    func score(_ targets: [String]) throws -> [Double] {
        var buffer: [CChar] = []
        let offsets = targets.map { target in
            let start = buffer.count
            buffer.append(contentsOf: target.utf8CString)
            return start
        }
        let response = try buffer.withUnsafeBufferPointer { bytes in
            let pointers: [UnsafePointer<CChar>?] = offsets.map { bytes.baseAddress?.advanced(by: $0) }
            return try pointers.withUnsafeBufferPointer { pointers in
                try lib.create("text scoring") { lib.sessionRunTextScoring(pointer, pointers.baseAddress, pointers.count, false, $0) }
            }
        }
        defer { _ = lib.responsesDelete(response) }
        var count: UInt = 0
        try lib.check(lib.responsesGetNumCandidates(response, &count), "score count")
        guard count == targets.count else { throw GemmaError("Incomplete scoring response") }
        return try (0..<count).map { i in
            var hasScore = false
            try lib.check(lib.responsesHasScoreAt(response, i, &hasScore), "score presence")
            guard hasScore else { throw GemmaError("Missing candidate score") }
            var score: Float = 0
            try lib.check(lib.responsesGetScoreAt(response, i, &score), "candidate score")
            return Double(score)
        }
    }
}
