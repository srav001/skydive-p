import Foundation
import Testing
@testable import SkydiveCore

private actor FollowUpDesk: Workspace, Reasoning {
    private var app = App("Desk", bundle: "test.desk", pid: 152)
    private var revision = 0
    private(set) var performed = [Action]()
    private(set) var attempts = 0
    private(set) var guesses = 0

    func relaunch() { app = App(app.name, bundle: app.bundle, pid: app.pid + 1) }
    func resolve(_ name: String) -> App? { nil }
    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        revision += 1
        let controls = [
            Control(revision * 10, role: "AXButton", label: "Overview"),
            Control(revision * 10 + 1, role: "AXButton", label: "Details",
                    rect: CGRect(x: 10, y: 60, width: 80, height: 20), context: "Atlas"),
            Control(revision * 10 + 2, role: "AXButton", label: "Details",
                    rect: CGRect(x: 10, y: 100, width: 80, height: 20), context: "Depot"),
            Control(revision * 10 + 3, role: "AXButton", label: "Second"),
            Control(revision * 10 + 4, role: "AXTextArea", label: "Notes", focused: true)
        ]
        return Screen(app: app, window: "Projects", revision: revision, windowID: 3, controls: controls)
    }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        attempts += 1
        let proposal = permit.proposal
        guard proposal.screen.revision == revision, proposal.app == app else { throw Guidance("Stale observation") }
        performed.append(proposal.action)
        return .verifiedIn(app, windowID: 3)
    }
    func visualTarget(named: String, on: Screen) -> Control? { guesses += 1; return nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("Not a question") }
    func select(_ task: String, in app: String, among: [Control]) -> Selection {
        guesses += 1
        return Selection(index: among.firstIndex { $0.label == "Overview" }, confidence: 1)
    }
    func classify(_ task: String, in app: String) -> Workflow? { guesses += 1; return nil }
}

@MainActor private final class FollowUpTrial {
    let desk = FollowUpDesk()
    private let start = ContinuousClock.now
    private var elapsed: Duration = .zero
    lazy var session = Session(workspace: desk, reasoning: desk,
                               now: { [weak self, start] in start + (self?.elapsed ?? .zero) })

    func expire() { elapsed = .seconds(600) }

    func settle() async throws -> Phase {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            switch session.phase {
            case .planning, .acting:
                try #require(ContinuousClock.now < deadline)
                await Task.yield()
            default: return session.phase
            }
        }
    }

    func approveInitial(_ instruction: String, origin: Session.Origin = .typed) async throws {
        session.submit(instruction, origin: origin)
        guard case .reviewing = try await settle() else { throw Guidance("Missing initial review: \(instruction)") }
        session.confirm(revision: session.revision, allowApp: true)
        guard case .result = try await settle() else { throw Guidance("Missing initial result: \(instruction)") }
    }

    func openPicker() async throws {
        session.submit("Click Details")
        guard case .choosing(let options) = try await settle() else { throw Guidance("Missing duplicate choices") }
        #expect(options.count == 2)
    }
}

@MainActor @Test func repeatNavigationAlwaysNeedsFreshOneOffApproval() async throws {
    let trial = FollowUpTrial()
    let session = trial.session
    session.mode = .run
    try await trial.approveInitial("Scroll down")
    try #require(!session.allowed.isEmpty)
    let prior = session.revision

    session.submit("Could you do that again, please?", origin: .speech)
    guard case .reviewing(let proposal, .once) = try await trial.settle() else { throw Guidance("Missing one-off review") }
    #expect(proposal.action == .scroll(.down, nil))
    session.confirm(revision: prior, allowApp: true)
    #expect(await trial.desk.performed == [.scroll(.down, nil)])
    session.confirm(revision: session.revision, allowApp: true)
    guard case .result = try await trial.settle() else { throw Guidance("Missing repeat result") }
    #expect(await trial.desk.performed == [.scroll(.down, nil), .scroll(.down, nil)])
    #expect(session.allowed.isEmpty)
}

@MainActor @Test(arguments: ["No the other one", "No, the other one.", "Actually the second one."])
func liveChoiceCorrectionOnlyReplacesAReview(_ reply: String) async throws {
    let trial = FollowUpTrial()
    let session = trial.session
    session.setLiveVoice(true)
    session.submit("Click Details", origin: .liveMic)
    guard case .choosing = try await trial.settle() else { throw Guidance("Missing picker") }
    session.submit("The first one", origin: .liveMic)
    guard case .reviewing(let first, _) = try await trial.settle() else { throw Guidance("Missing first review") }
    #expect(first.action.target?.context == "Atlas")
    let oldRevision = session.revision
    _ = session.speechBegan(at: .now)
    session.submit(reply, origin: .liveMic)
    guard case .reviewing(let second, _) = try await trial.settle() else { throw Guidance("Missing corrected review") }
    #expect(second.action.target?.context == "Depot")
    session.confirm(revision: oldRevision)
    #expect(await trial.desk.attempts == 0)
    await trial.desk.relaunch()
    session.confirm(revision: session.revision)
    guard case .stopped = try await trial.settle() else { throw Guidance("Used stale picker") }
    #expect(await trial.desk.attempts == 0)
}

@MainActor @Test(arguments: ["Type Draft", "Press Return", "Press Command W"])
func repeatNeverReplaysEditsSubmissionOrClosing(_ instruction: String) async throws {
    let trial = FollowUpTrial()
    trial.session.mode = .run
    try await trial.approveInitial(instruction)
    let original = await trial.desk.performed
    try #require(original.count == 1)

    trial.session.submit("Do that again")
    guard case .stopped = try await trial.settle() else { throw Guidance("Unexpected replay of \(instruction)") }
    #expect(await trial.desk.performed == original)
    #expect(await trial.desk.guesses == 0)
}

private enum Recheck: CaseIterable { case expired, relaunched }
@MainActor @Test(arguments: Recheck.allCases, [false, true])
private func repeatRequiresCurrentEvidence(_ change: Recheck, _ afterReview: Bool) async throws {
    let trial = FollowUpTrial()
    try await trial.approveInitial("Zoom in")
    let session = trial.session
    if afterReview {
        session.submit("Do that again")
        guard case .reviewing(_, .once) = try await trial.settle() else { throw Guidance("Missing repeat review") }
    }
    switch change {
    case .expired: trial.expire()
    case .relaunched: await trial.desk.relaunch()
    }
    if afterReview { session.confirm(revision: session.revision) }
    else { session.submit("Do that again") }
    guard case .stopped = try await trial.settle() else { throw Guidance("The repeat used stale evidence") }
    #expect(await trial.desk.attempts == 1)
    #expect(await trial.desk.performed == [.key(.zoomIn)])
}

@MainActor @Test(arguments: [false, true])
func liveMicCannotCreateOrConsumeRepeatEvidence(_ firstIsLive: Bool) async throws {
    let trial = FollowUpTrial()
    trial.session.mode = .run
    try await trial.approveInitial("Scroll down", origin: firstIsLive ? .liveMic : .typed)

    trial.session.submit("Do that again", origin: firstIsLive ? .typed : .liveMic)
    guard case .stopped = try await trial.settle() else { throw Guidance("Live mic participated in a replay") }
    #expect(await trial.desk.performed == [.scroll(.down, nil)])
    #expect(await trial.desk.guesses == 0)
}

@MainActor @Test(arguments: ["Click that again", "Don't pick the second one", "Click the first or second one",
                             "Click the second one if it is enabled", "Click the second row"])
func unresolvedChoiceNeverGuesses(_ reply: String) async throws {
    let trial = FollowUpTrial()
    try await trial.openPicker()
    let oldRevision = trial.session.revision
    trial.session.submit(reply)
    trial.session.confirm(revision: oldRevision)
    switch try await trial.settle() {
    case .choosing, .stopped: break
    default: Issue.record("Unresolved reply produced a proposal: \(reply)")
    }
    #expect(await trial.desk.performed.isEmpty)
    #expect(await trial.desk.guesses == 0)
}

@MainActor @Test func aQuotedOrdinalNamesTheLiteralControl() async throws {
    let trial = FollowUpTrial()
    try await trial.openPicker()
    trial.session.submit("Click ‘Second’")
    guard case .reviewing(let proposal, _) = try await trial.settle() else { throw Guidance("Missing literal review") }
    #expect(proposal.action.target?.label == "Second")
    #expect(await trial.desk.performed.isEmpty)
}

@MainActor @Test func showingAPickerChoiceNeverMakesItExecutable() async throws {
    let trial = FollowUpTrial()
    trial.session.mode = .run
    try await trial.openPicker()
    trial.session.submit("Show me the second button", origin: .speech)
    let phase = try await trial.settle()
    trial.session.confirm(revision: trial.session.revision, allowApp: true)
    _ = try await trial.settle()
    #expect(await trial.desk.performed.isEmpty)
    guard case .guiding(let proposal) = phase else { throw Guidance("A guide became an executable choice") }
    #expect(proposal.action.target?.context == "Depot")
    trial.session.nextGuide(revision: trial.session.revision)
    guard case .result = try await trial.settle() else { throw Guidance("The guide did not finish") }
    #expect(!trial.session.hasFollowUp)
    #expect(await trial.desk.performed.isEmpty)
    #expect(trial.session.allowed.isEmpty)
}
