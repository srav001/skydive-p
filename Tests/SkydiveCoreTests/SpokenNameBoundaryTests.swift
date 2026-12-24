import Foundation
import Testing
@testable import SkydiveCore

private let sourceApp = App("TextEdit", bundle: "com.apple.TextEdit", pid: 101)
private let voiceTarget = App("Sample Studio", bundle: "test.studio", pid: 102)
private let webApp = App("Ardia", bundle: "test.ardia", pid: 103)
private let pageBody = Control(1, role: "AXTextArea", label: "Document", focused: true)

private actor VoiceNameDesk: Workspace, Reasoning {
    private(set) var permits: [Permit] = []
    private(set) var observations: [ScreenDetail] = []
    private var otherApps: [App] = []
    private var disabledSettings: [Control] = []
    private var observationHook: (@Sendable () async throws -> Void)?

    func install(_ app: App) { otherApps.append(app) }
    func showDisabled(_ control: Control) { disabledSettings = [control] }
    func onNextObservation(_ action: @escaping @Sendable () async throws -> Void) {
        observationHook = action
    }
    func resolve(_ name: String) -> App? {
        ([sourceApp, voiceTarget, webApp] + otherApps).first { App.nameKey($0.name) == App.lookupKey(name) }
    }
    func observe(_ detail: ScreenDetail, expecting: App?) async throws -> Screen {
        observations.append(detail)
        let hook = observationHook
        observationHook = nil
        try await hook?()
        return Screen(app: sourceApp, window: "Synthetic document", revision: observations.count,
                      windowID: 42, controls: [pageBody], disabledSettings: disabledSettings)
    }
    func perform(_ permit: Permit, speed: CursorSpeed) -> ResultState {
        permits.append(permit)
        return .verified
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) -> String { "Synthetic answer" }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@Suite("Spoken name boundaries")
@MainActor
struct SpokenNameBoundaryTests {
    @Test func politeLaunchKeepsTheLongerSpellingAsACollision() async throws {
        let target = App("Skylight", bundle: "test.light")
        let name = try SpokenName("Sky Lite", for: target)
        let request = "Could you bring up Sky Lite now?"
        let launch = try #require(try SpokenLaunch(request, commands: Commands.parse(request)))
        #expect(try launch.match([name], origin: .speech) == name)
        #expect(launch.alternative(to: name) == "Sky Lite now")
        let fullName = try SpokenName("Sky Lite Now", for: voiceTarget)
        #expect(throws: Guidance.self) { try launch.match([name, fullName], origin: .speech) }
        #expect(try launch.match([name], origin: .typed) == nil)
    }

    private func settled(_ session: Session, at location: SourceLocation = #_sourceLocation) async throws -> Phase {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            switch session.phase {
            case .planning, .acting:
                try #require(ContinuousClock.now < deadline, "Synthetic session did not settle", sourceLocation: location)
                await Task.yield()
            default: return session.phase
            }
        }
    }

    @Test func aCorrectedNameDoesNotRewriteNonLaunchInput() async throws {
        let desk = VoiceNameDesk()
        let session = Session(workspace: desk, reasoning: desk)
        defer { session.close() }
        session.submit("Launch Riff", origin: .speech)
        guard case .stopped = try await settled(session) else { Issue.record("Expected an unresolved name"); return }
        session.submit("Open Sample Studio", correcting: true)
        guard case .reviewing(let correction, _) = try await settled(session) else { Issue.record("Expected a correction review"); return }
        try #require(correction.action == .launch(voiceTarget))
        session.confirm(revision: session.revision)
        guard case .result = try await settled(session) else { Issue.record("Expected a verified launch"); return }
        try await session.rememberName(revision: session.revision)
        #expect(session.saved.names.map(\.spoken) == ["Riff"])

        session.submit("Launch Riff", origin: .speech)
        guard case .reviewing(let aliasReview, .once) = try await settled(session) else { Issue.record("Expected a spoken name review"); return }
        #expect(aliasReview.action == .launch(voiceTarget))
        let oldReview = session.revision
        for (text, origin) in [("Launch Riff", Session.Origin.typed), ("Launch “Riff”", .speech),
                               ("Launch Riff, then press Return", .speech)] {
            session.submit(text, origin: origin)
            if case .stopped = try await settled(session) {} else { Issue.record("Expected no launch for \(text)") }
            #expect(session.request == text)
        }
        let url = try #require(URL(string: "https://riff.example/Notes?label=Riff"))
        session.submit("Open \(url.absoluteString)", origin: .speech)
        guard case .reviewing(let visit, _) = try await settled(session) else { Issue.record("Expected a URL review"); return }
        #expect(visit.action == .visit(url, webApp))
        session.confirm(revision: oldReview)
        #expect(await desk.permits.map(\.proposal.action) == [.launch(voiceTarget)])

        let words = "Launch Riff, then press Return."
        session.submit("Type \(words)", origin: .speech)
        guard case .reviewing(let dictation, _) = try await settled(session) else { Issue.record("Expected a dictation review"); return }
        #expect(dictation.action == .type(words, pageBody))
        session.confirm(revision: session.revision)
        guard case .result = try await settled(session) else { Issue.record("Expected only the text insertion"); return }
        #expect(await desk.permits.map(\.proposal.action) == [.launch(voiceTarget), .type(words, pageBody)])
        #expect(session.saved.names.map(\.spoken) == ["Riff"])
    }

    @Test(arguments: [true, false])
    func fusedSpeechRechecksBothSpellingsBeforeDispatch(installed: Bool) async throws {
        let desk = VoiceNameDesk(), store = SavedItems()
        try store.add(SpokenName("Riff", for: voiceTarget))
        let session = Session(workspace: desk, reasoning: desk, saved: store)
        defer { session.close() }
        session.mode = .run
        session.submit("OpenRiff", origin: .liveMic)
        guard case .reviewing(let launch, .once) = try await settled(session) else { Issue.record("Expected a fused name review"); return }
        #expect(launch.action == .launch(voiceTarget))
        #expect(session.requestMode == .guide)
        if installed {
            await desk.install(App("OpenRiff", bundle: "test.riff"))
        } else {
            await desk.showDisabled(Control(2, role: "AXSwitch", label: "OpenRiff…", isOn: false))
        }
        session.confirm(revision: session.revision, allowApp: true)
        guard case .stopped = try await settled(session) else { Issue.record("Expected the new collision to stop launch"); return }
        #expect(await desk.observations == (installed ? [.window] : [.window, .window]))
        #expect(await desk.permits.isEmpty)
        #expect(session.allowed.isEmpty)
    }

    @Test func removingAnAliasDuringConfirmationInvalidatesTheReview() async throws {
        let directory = URL.temporaryDirectory.appending(path: "skydive-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Saved.json")
        let desk = VoiceNameDesk(), store = SavedItems(url: url)
        let name = try SpokenName("Riff", for: voiceTarget)
        try store.add(name)
        let otherView = SavedItems(url: url)
        let session = Session(workspace: desk, reasoning: desk, saved: store)
        defer { session.close() }
        session.submit("Launch Riff", origin: .speech)
        guard case .reviewing(_, .once) = try await settled(session) else { Issue.record("Expected a spoken name review"); return }
        await desk.onNextObservation { @MainActor in try otherView.remove(name) }
        session.confirm(revision: session.revision)
        let phase = try await settled(session)
        #expect(otherView.names.isEmpty)
        #expect(await desk.observations == [.window, .window])
        #expect(await desk.permits.isEmpty)
        if case .stopped = phase {} else { Issue.record("A removed name was still authorized after re-observation") }
    }
}
