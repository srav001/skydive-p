import AppKit
import CohereMetal
import Foundation
import Testing
@testable import Skydive
@testable import SkydiveCore
@testable import SkydiveSpeech

private let directory = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_FIXTURES"]

/// Substitute only the physical desktop. A correct command in the corpus
/// resolves without a model on this screen. There is no input dispatcher.
private struct Fixture: Workspace, Reasoning {
    func resolve(_ name: String) -> App? {
        let apps = ["Ardia", "Notes", "Finder", "TextEdit", "Calculator", "System Settings"]
        return apps.first { App.lookupKey(name) == App.nameKey($0) }.map { App($0, bundle: "test." + $0) }
    }

    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        Screen(app: App("Ardia", bundle: "com.ardia.browser"), controls: [
            Control(0, role: "AXButton", label: "Done"),
            Control(1, role: "AXButton", label: "Search"),
            Control(2, role: "AXTextField", label: "Name", focused: true),
            Control(3, role: "AXCheckBox", label: "Wi-Fi", isOn: false)
        ])
    }

    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        Issue.record("A replay must never execute a proposal.")
        throw Guidance("No desktop")
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("No desktop") }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

/// Real-time frame delivery through native review layout. No visible window,
/// microphone, live AX tree, screen capture, or display compositor in this test.
@MainActor
@Test(.enabled(if: directory != nil))
func voiceCommandRecognition() async throws {
    let root = URL(filePath: try #require(directory))
    let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/cohere-metal/nano-q8q4")
    let capture = ReplayCapture()
    let input = SpeechInput(capture: capture, engine: NanoEngine(folder: folder), modelFolder: folder)
    NSApplication.shared.setActivationPolicy(.prohibited)
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    defer { panel.close() }
    func display(_ state: BarState) {
        let surface = CommandSurface(state: state)
        panel.setContentSize(surface.frame.size)
        panel.contentView = surface
        surface.layoutSubtreeIfNeeded()
    }
    input.onLevel = { [weak panel] in (panel?.contentView as? CommandSurface)?.waveform?.append($0) }
    let saved = SavedItems()
    let teaching = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_LEARNED"] ?? "none"
    if teaching != "none" {
        // Only the synthetic profile is taught. "first" uses corrections
        // from the first three voices, "all" includes all six.
        var names = ["Artia": "Ardia", "Audio": "Ardia", "Adia": "Ardia", "Not": "Notes"]
        if teaching == "all" {
            names["Nodes"] = "Notes"
            names["RDR"] = "Ardia"
        }
        for (name, app) in names {
            try saved.add(SpokenName(name, for: try #require(Fixture().resolve(app))))
        }
    }
    let session = Session(workspace: Fixture(), reasoning: Fixture(), saved: saved)
    var review: ContinuousClock.Instant?, finished = false, reviews = [Double]()
    session.onChange = { [weak session] phase in
        guard let session else { return }
        switch phase {
        case .idle, .planning: return
        case .reviewing, .guiding:
            display(BarState(content: .task(phase), mode: session.requestMode, request: session.request, plan: session.plan))
            review = .now
        default: break
        }
        finished = true
    }
    try await input.prepareSpeechModel()
    var result = "", elapsed = [Double](), count = 0, correct = 0, uncorrected = 0
    var ready = ContinuousClock.now
    var failures = [String]()
    input.onTranscript = { value in
        result = value
        ready = .now
        session.submit(value, origin: .speech)
    }
    input.onError = { failures.append($0.localizedDescription) }
    func intent(_ text: String) throws -> [String] {
        let guide = Commands.guidance(text)
        let commands = try Commands.parse(guide ?? text)
        return (guide == nil ? [] : ["guide"]) + commands.map { command in
            if case .open(let name, _) = command { return "open " + App.lookupKey(name) }
            return command.description.words
        }
    }
    let names = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_NAMES"] ?? "Samantha Daniel Aman"
    // Audio caches may also contain follow-up words from live dialogue tests.
    // Require every fixed command, but never use the cache as the test plan.
    let manifest = URL(filePath: "Tests/SkydiveCoreTests/Fixtures/voice-commands.txt")
    let phrases = try String(contentsOf: manifest, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    try #require(phrases.count == 24 && Set(phrases).count == 24)
    for voice in names.components(separatedBy: " ") {
        for phrase in phrases {
            let file = root.appending(path: voice).appending(path: phrase + ".aiff")
            let expected = try intent(phrase)
            let samples = try AudioLoader.load16kMono(url: file)
            result = ""
            review = nil
            finished = false
            display(BarState(content: .listening))
            input.start()
            let started = ContinuousClock.now
            for i in stride(from: 0, to: samples.count, by: 320) {
                try await Task.sleep(until: started + .microseconds(Int64(i) * 1_000_000 / 16_000), clock: .continuous)
                capture.feed(Array(samples[i..<min(i + 320, samples.count)]))
            }
            let stop = ContinuousClock.now
            input.finish()
            try #require(await eventually(.seconds(10)) { input.status == .idle })
            if !result.isEmpty { try #require(await eventually { finished }) }
            let ms = (ready - stop) / .milliseconds(1)
            let rawMatch = (try? intent(result)) == expected
            if rawMatch { uncorrected += 1 }
            let matched: Bool
            if case .reviewing(let proposal, .once) = session.phase, proposal.needsReview,
               case .launch(let app) = proposal.action {
                matched = expected == ["open " + App.lookupKey(app.name)]
                #expect(session.request == result)
            } else { matched = rawMatch }
            if matched {
                correct += 1
                if let review { reviews.append((review - stop) / .milliseconds(1)) }
                else { Issue.record("No review for \(phrase) → \(result): \(session.phase)") }
            }
            count += 1
            if !result.isEmpty { elapsed.append(ms) }
            print("VOICE \(voice) \(phrase) → \(result) \(matched ? "OK" : "MISS") \(ms) ms")
            session.close()
            panel.contentView = nil
        }
    }
    elapsed.sort()
    try #require(!elapsed.isEmpty)
    let p95 = elapsed[Int(ceil(Double(elapsed.count) * 0.95)) - 1]
    print("VOICE total intent-match=\(correct)/\(count) raw=\(uncorrected) teaching=\(teaching) p50=\(elapsed[elapsed.count / 2]) ms p95=\(p95) ms")
    reviews.sort()
    try #require(!reviews.isEmpty)
    let p95Review = reviews[Int(ceil(Double(reviews.count) * 0.95)) - 1]
    print("VOICE release-to-review n=\(reviews.count) p50=\(reviews[reviews.count / 2]) ms p95=\(p95Review) ms")
    #expect(!panel.isVisible)
    #expect(failures.isEmpty)
    #expect(count == 72)
    #expect(correct >= 64)
}
