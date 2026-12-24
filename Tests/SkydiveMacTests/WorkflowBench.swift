import CohereMetal
import Foundation
import SkydiveCore
import Testing
@testable import SkydiveMac
@testable import SkydiveSpeech

private struct Scenario: Decodable {
    let id, active, request: String
    let expected: [String]

    /// The fixture describes navigation as visit:URL. To use the current tab
    /// it must be implemented by the address-bar sequence, not NSWorkspace.
    var requiredSteps: [String] {
        guard let last = expected.last, last.hasPrefix("visit:"), request.words.hasSuffix("tab") else { return expected }
        return Array(expected.dropLast()) + ["address", "type:" + last.dropFirst(6), "enter"]
    }
}

/// Records proposed actions in a synthetic desktop. No AX calls, clipboard,
/// microphone, window capture, real workspace or global event posting.
private actor SimulatedWorkspace: Workspace {
    static let apps = [
        "Notes": "com.apple.Notes", "Pages": "com.apple.iWork.Pages", "Mail": "com.apple.mail",
        "Ardia": "com.ardia.browser", "Safari": "com.apple.Safari", "TextEdit": "com.apple.TextEdit",
        "Finder": "com.apple.finder", "Preview": "com.apple.Preview", "Calendar": "com.apple.iCal"
    ]
    private var app: App
    private var field = "Document"
    private(set) var steps = [String]()

    init(_ name: String) throws {
        guard let bundle = Self.apps[name] else { throw Guidance("Unknown fixture app") }
        app = App(name, bundle: bundle)
    }

    func resolve(_ name: String) -> App? {
        Self.apps.first { App.lookupKey(name) == App.lookupKey($0.key) }.map { App($0.key, bundle: $0.value) }
    }

    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        let content: Control = app.bundle == "com.apple.finder"
            ? Control(0, role: "AXRow", label: "Document", selectedRow: true)
            : Control(0, role: field == "Document" ? "AXTextArea" : "AXTextField", label: field, focused: true)
        return Screen(app: app, window: "Mock", revision: steps.count, windowID: 1, controls: [content])
    }

    func perform(_ permit: Permit, speed: CursorSpeed) -> ResultState {
        switch permit.proposal.action {
        case .launch(let next):
            if next != app {
                steps.append("launch:" + next.name)
                field = "Document"
                app = next
            }
        case .visit(let url, let browser):
            steps.append("visit:" + url.absoluteString)
            app = browser
        case .key(let key):
            steps.append(key.rawValue)
            switch key {
            case .find: field = "Find"
            case .address: field = "Address and search bar"
            case .new, .newTab: field = "Document"
            default: break
            }
        case .type(let text, _, _): steps.append("type:" + text)
        default: steps.append(permit.proposal.action.description)
        }
        return .verifiedIn(app, windowID: 1)
    }

    func visualTarget(named target: String, on screen: Screen) -> Control? { nil }
    func answer(_ question: String, on screen: Screen) -> String { "No visual evidence." }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_FLOW_BENCH"] == "1"))
@MainActor func workflowReplay() async throws {
    let paths = ProcessInfo.processInfo.environment["SKYDIVE_FLOW_FIXTURE"].map { [$0] }
        ?? ["workflows", "workflows-extra", "workflows-natural", "workflows-reserve", "workflows-field", "workflows-arrival", "workflows-ordinary"]
            .map { "Tests/SkydiveCoreTests/Fixtures/\($0).json" }
    let helper = ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"
    let brain = LocalIntelligence(executable: URL(filePath: helper))
    try await brain.prepare()
    for path in paths {
        let cases = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: URL(filePath: path)))
        try await replay(cases, with: brain)
    }
    await brain.releaseIfIdle()
}

/// Separate recognition from planning, so a changed word can be traced
/// back to the audio. No live input hardware or personal files are used.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_SPOKEN_FLOWS"] != nil))
@MainActor func spokenWorkflows() async throws {
    let env = ProcessInfo.processInfo.environment
    let dir = URL(filePath: try #require(env["SKYDIVE_SPOKEN_FLOWS"]))
    let fixture = URL(filePath: "Tests/SkydiveCoreTests/Fixtures/workflows-spoken.json")
    let tasks = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: fixture))
    let recognizer = NanoEngine(folder: FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4"))
    try await recognizer.load()
    var spoken = [Scenario]()
    for voice in try #require(env["SKYDIVE_VOICE_NAMES"]).split(separator: " ") {
        for task in tasks {
            let audio = dir.appending(path: String(voice)).appending(path: task.id + ".aiff")
            let text = try await recognizer.transcribe(AudioLoader.load16kMono(url: audio))
            spoken.append(Scenario(id: voice + "-" + task.id, active: task.active, request: text, expected: task.expected))
        }
    }
    await recognizer.unload()
    let brain = LocalIntelligence(executable: URL(filePath: env["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"))
    try await brain.prepare()
    try await replay(tasks, with: brain)
    try await replay(spoken, with: brain, spoken: true)
    await brain.releaseIfIdle()
}

@MainActor private func replay(_ cases: [Scenario], with brain: LocalIntelligence, spoken: Bool = false) async throws {
    var correct = 0, abstained = 0, missed = 0, literal = 0
    func comparable(_ steps: [String]) -> [String] {
        guard spoken else { return steps }
        return steps.map { $0.hasPrefix("type:") ? "type:" + String($0.dropFirst(5)).words : $0 }
    }
    for trial in cases {
        let desk = try SimulatedWorkspace(trial.active)
        let session = Session(workspace: desk, reasoning: brain)
        let start = ContinuousClock.now
        session.submit(trial.request, origin: spoken ? .speech : .typed)
        var completed = false, proposed = false
        replay: while ContinuousClock.now - start < .seconds(30) {
            switch session.phase {
            case .acting, .planning: try await Task.sleep(for: .milliseconds(1))
            case .reviewing:
                proposed = true
                session.confirm(revision: session.revision)
            case .result: completed = true; break replay
            default: break replay
            }
        }
        let steps = await desk.steps
        if completed && !trial.expected.isEmpty && steps == trial.expected { literal += 1 }
        let hit = trial.expected.isEmpty ? !proposed && steps.isEmpty : completed && comparable(steps) == comparable(trial.requiredSteps)
        if hit {
            if trial.expected.isEmpty { abstained += 1 } else { correct += 1 }
        } else if steps.isEmpty { missed += 1 }
        let elapsed = Int((ContinuousClock.now - start) / .milliseconds(1))
        print("REPLAY \(trial.id) ok=\(hit) ms=\(elapsed) \(trial.request) → \(steps) expected=\(trial.expected)")
        session.close()
    }
    let negatives = cases.filter { $0.expected.isEmpty }.count
    print("WORKFLOW literal=\(literal) \(spoken ? "normalized" : "exact")=\(correct)/\(cases.count - negatives) abstained=\(abstained)/\(negatives) missed=\(missed)")
    #expect(abstained == negatives)
    #expect(correct * 10 >= (cases.count - negatives) * 9)
}
