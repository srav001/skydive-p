import Foundation
import SkydiveCore
import SkydiveGemma
import Synchronization

protocol InferenceService: Actor {
    func call(_ job: Inquiry) async throws -> Reply
    func release() async
}

extension Inquiry {
    var mayLoadModel: Bool {
        switch self {
        case .switches, .highlightedRow, .singleLabel, .forget: false
        case .select(let options, _, _): !options.isEmpty
        default: true
        }
    }

    func loadedModel(with reply: Reply) -> Bool {
        switch (self, reply) {
        case (.loadWeights, .ready), (.prepareImages, .ready), (.prepare, .ready), (.prepare, .preparingOCR),
             (.answer, .answer), (.locate, .point): true
        case (.select, .selection): mayLoadModel
        default: false
        }
    }
}

/// Pipe reads must never block the UI, desktop executor or cooperative pool.
actor InferenceClient: InferenceService {
    private let queue = DispatchSerialQueue(label: "Skydive.Inference", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let executable: URL
    private let startupTimeout: TimeInterval
    private let requestTimeout: TimeInterval
    private var worker: (process: Process, messages: Messages, modelLoaded: Bool)?

    init(executable: URL?, startupTimeout: TimeInterval = 360, requestTimeout: TimeInterval = 60) {
        self.startupTimeout = startupTimeout
        self.requestTimeout = requestTimeout
        let bundle = Bundle.main
        if let executable { self.executable = executable }
        else if bundle.bundleURL.pathExtension == "app" {
            self.executable = bundle.bundleURL.appending(path: "Contents/Helpers/SkydiveEngine")
        } else {
            self.executable = bundle.bundleURL.appending(path: "SkydiveEngine")
        }
    }

    // Vision can reply without ever loading Gemma. Only a reply that
    // proves the model is resident ends its first-compilation allowance.
    func timeout(for job: Inquiry) -> TimeInterval {
        job.mayLoadModel && worker?.modelLoaded != true ? startupTimeout : requestTimeout
    }

    func call(_ job: Inquiry) async throws -> Reply {
        try Task.checkCancellation()
        if worker?.process.isRunning == false { worker = nil }
        if case .forget = job, worker == nil { return .ready }
        if worker == nil {
            let child = Process(), input = Pipe(), output = Pipe()
            child.executableURL = executable
            child.standardInput = input
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            let io = try Messages(input: output.fileHandleForReading, output: input.fileHandleForWriting)
            try child.run()
            worker = (child, io, false)
        }
        guard let worker else { throw Guidance("The local model didn’t start.") }
        let active = Mutex<Process?>(worker.process)
        @Sendable func interrupt() {
            active.withLock { child in
                if let child { Self.shutDown(child) }
                child = nil
            }
        }
        let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        deadline.schedule(deadline: .now() + timeout(for: job))
        deadline.setEventHandler(handler: interrupt)
        deadline.activate()
        defer { deadline.cancel() }
        let reply: Reply
        do {
            reply = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try worker.messages.send(job)
                guard let result = try worker.messages.receive(Reply.self) else { throw CocoaError(.fileReadUnknown) }
                return result
            } onCancel: { interrupt() }
            // Completion and interruption must have exactly one winner. A
            // helper can finish writing just as its deadline fires.
            let completed = active.withLock { child in
                defer { child = nil }
                return child != nil
            }
            guard completed else { throw CocoaError(.fileReadUnknown) }
        } catch {
            interrupt()
            self.worker = nil
            worker.process.waitUntilExit()
            try Task.checkCancellation()
            throw Guidance("The local model stopped responding. Try again.")
        }
        try Task.checkCancellation()
        if case .failed(let message) = reply { throw Guidance(message) }
        if job.loadedModel(with: reply) { self.worker?.modelLoaded = true }
        return reply
    }

    // Only our private, noninteractive child. A native runtime can mask
    // termination; its pipe must not hold up the next spoken instruction.
    private static func shutDown(_ child: Process) {
        guard child.isRunning else { return }
        child.terminate()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(250)) {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
    }

    func release() {
        guard let worker else { return }
        self.worker = nil
        Self.shutDown(worker.process)
        worker.process.waitUntilExit()
    }
}
