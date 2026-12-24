import Foundation
import Testing
@testable import SkydiveCore

private let notes = App("Notes", bundle: "com.apple.Notes", pid: 910)
private let browser = App("Ardia", bundle: "com.ardia.browser", pid: 911)
private let desk = App("Desk", bundle: "example.desk", pid: 912)
private let title = "Morning setup"
private let literal = "Café — keep  two spaces."

private actor RoutineWorkspace: Workspace, Reasoning {
    private var front = desk
    private var installed = [notes, browser]
    private var revision = 0
    private var denied = false
    private var verificationFails = false
    private(set) var attempted = 0
    private(set) var dispatched: [Permit] = []

    func activate(_ app: App) { front = app; revision += 1 }
    func reinstall(_ app: App) { installed.removeAll { $0.name == app.name }; installed.append(app) }
    func deny() { denied = true }
    func failVerification() { verificationFails = true }
    func resolve(_ name: String) -> App? { installed.first { App.lookupKey(name) == App.nameKey($0.name) } }
    func requireControl(of app: App) throws {
        if denied { throw Guidance(control: app) }
    }
    func observe(_ detail: ScreenDetail, expecting: App?) throws -> Screen {
        if let expecting, !expecting.matches(front) { throw Guidance("Synthetic window changed") }
        if detail != .application { try requireControl(of: front) }
        revision += 1
        let field = Control(revision, role: "AXTextArea", label: "Synthetic body field", focused: true)
        let menu = Control(revision + 1000, role: "AXMenuItem", label: "Show Sidebar", source: .menu, context: "View")
        return Screen(app: front, window: "Synthetic private window", revision: revision, windowID: Int(front.pid),
                      controls: detail == .menus ? [field, menu] : [field])
    }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        attempted += 1
        let proposal = permit.proposal
        if !permit.launchOnly { try requireControl(of: proposal.app) }
        guard proposal.screen.app == front, proposal.screen.revision == revision else {
            throw Guidance("Synthetic observation changed")
        }
        dispatched.append(permit)
        if let destination = proposal.action.destination { activate(destination) }
        if verificationFails { return .unverified("Synthetic verification failed") }
        return .verifiedIn(front, windowID: Int(front.pid))
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) -> String { "" }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@MainActor private final class RoutineLifecycle {
    let workspace = RoutineWorkspace()
    let store: SavedItems
    let session: Session

    init(url: URL? = nil) {
        store = SavedItems(url: url)
        session = Session(workspace: workspace, reasoning: workspace, saved: store)
    }

    @discardableResult func settled() async throws -> Phase {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            switch session.phase {
            case .planning, .acting:
                try #require(ContinuousClock.now < deadline, "Synthetic routine did not settle")
                await Task.yield()
            default: return session.phase
            }
        }
    }

    func review(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Proposal {
        guard case .reviewing(let proposal, .some) = try await settled() else {
            Issue.record("Expected a deliberate review, got \(session.phase)", sourceLocation: sourceLocation)
            throw Guidance("Missing review")
        }
        return proposal
    }

    func approve(allowApp: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        _ = try await review(sourceLocation: sourceLocation)
        session.confirm(revision: session.revision, allowApp: allowApp)
        try await settled()
    }

    func requireResult(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        guard case .result = try await settled() else {
            Issue.record("Expected a verified result, got \(session.phase)", sourceLocation: sourceLocation)
            throw Guidance("Missing result")
        }
    }

    func requireStopped(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Guidance {
        guard case .stopped(let issue) = try await settled() else {
            Issue.record("Expected action to stop, got \(session.phase)", sourceLocation: sourceLocation)
            throw Guidance("Action did not stop")
        }
        return issue
    }

    func record() async throws {
        session.submit("Open Notes then make a new note then type \"\(literal)\"")
        try await finishRecording(expected: 3)
        try #require(session.canSave)
    }

    func finishRecording(expected: Int) async throws {
        for _ in 0..<expected {
            guard case .reviewing = try await settled() else { break }
            try await approve()
        }
        try await requireResult()
        #expect(session.completed == expected)
    }

    func reviewSave() async throws {
        session.submit("Save this as \(title)")
        guard case .saving(let draft) = try await settled() else {
            Issue.record("Expected a separate save review, got \(session.phase)")
            throw Guidance("Missing save card")
        }
        #expect(draft.name == title)
        #expect(draft.steps.map(\.operation) == [.open, .document, .write(literal)])
    }

    func seed(_ operations: [RoutineStep.Operation], in app: App = notes) throws -> Routine {
        let binding = try AppBinding(app)
        let routine = try Routine(title, steps: operations.map { RoutineStep(app: binding, operation: $0) })
        try store.add(routine)
        return routine
    }
}

@MainActor @Test func routineSaveReopenAndRemovePersistsOnlyReviewedActions() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let file = root.appending(path: "Saved.json")
    defer { try? FileManager.default.removeItem(at: root) }
    let scene = RoutineLifecycle(url: file)

    try await scene.record()
    try await scene.reviewSave()
    #expect(scene.store.routines.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    try await scene.session.saveRoutine(title, revision: scene.session.revision)
    try await scene.requireResult()

    let reopened = SavedItems(url: file)
    let item = try #require(reopened.routines.first)
    #expect(reopened.issue == nil)
    #expect(reopened.routines == scene.store.routines)
    #expect(reopened.names.isEmpty)

    let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
    let binding = ["name": notes.name, "bundle": notes.bundle]
    let expected: NSDictionary = [
        "version": 1, "names": [], "routines": [[
            "name": title, "steps": [
                ["app": binding, "operation": ["open": [:]]],
                ["app": binding, "operation": ["document": [:]]],
                ["app": binding, "operation": ["write": ["_0": literal]]]
            ]
        ]]
    ]
    #expect(json == expected)

    try reopened.remove(item)
    let afterRemoval = SavedItems(url: file)
    #expect(afterRemoval.issue == nil)
    #expect(afterRemoval.routines.isEmpty)
    let removed = RoutineLifecycle(url: file)
    removed.session.submit("Run \(title)")
    _ = try await removed.requireStopped()
    #expect(await removed.workspace.dispatched.isEmpty)
}

@MainActor @Test func routineReplayRebindsEveryStepAndDoesNotInheritGrantsOrSaveAgain() async throws {
    let scene = RoutineLifecycle()
    let item = try scene.seed([.open, .document, .write(literal)])
    scene.session.mode = .run
    scene.session.submit("Open Notes")
    try await scene.approve(allowApp: true)
    try await scene.requireResult()
    try #require(scene.session.allowed == [notes.bundle])
    let previous = await scene.workspace.dispatched
    let relaunched = App(notes.name, bundle: notes.bundle, pid: notes.pid + 10)
    await scene.workspace.reinstall(relaunched)
    await scene.workspace.activate(desk)

    scene.session.submit("Run \(title)", origin: .speech)
    let launch = try await scene.review()
    #expect(launch.action == .launch(relaunched))
    #expect(await scene.workspace.dispatched.count == previous.count)
    try await scene.approve(allowApp: true)
    let document = try await scene.review()
    #expect(document.action == .key(.new))
    #expect(document.screen.app == relaunched)
    #expect(document.screen.revision > launch.screen.revision)
    #expect(await scene.workspace.dispatched.count == previous.count + 1)
    try await scene.approve(allowApp: true)
    let writing = try await scene.review()
    #expect(writing.action == .type(literal, writing.screen.focused))
    #expect(writing.screen.app == relaunched)
    #expect(writing.screen.revision > document.screen.revision)
    #expect(await scene.workspace.dispatched.count == previous.count + 2)
    try await scene.approve(allowApp: true)
    try await scene.requireResult()

    let replay = Array(await scene.workspace.dispatched.dropFirst(previous.count))
    #expect(replay.count == 3)
    #expect(Set(replay.map(\.requestID)).count == 1)
    #expect(replay.first?.requestID != previous.last?.requestID)
    #expect(scene.session.completed == 3)
    #expect(scene.session.allowed.isEmpty)
    #expect(!scene.session.canSave)
    #expect(scene.store.routines == [item])
}

@MainActor @Test func routineApprovesOpenEvenWhenAppIsFrontmost() async throws {
    let scene = RoutineLifecycle()
    _ = try scene.seed([.open, .document])
    await scene.workspace.activate(notes)
    scene.session.submit("Run \(title)")
    let proposal = try await scene.review()
    #expect(proposal.action == .launch(notes))
    #expect(await scene.workspace.dispatched.isEmpty)
}

@MainActor @Test func routineVisitUsesSavedBrowserWhenAnotherAppIsFrontmost() async throws {
    let scene = RoutineLifecycle()
    let address = "https://example.com/public"
    _ = try scene.seed([.visit(address), .scroll(.down)], in: browser)
    scene.session.submit("Run \(title)")
    let proposal = try await scene.review()
    #expect(proposal.action == .visit(try #require(URL(string: address)), browser))
    #expect(await scene.workspace.dispatched.isEmpty)
    try await scene.approve()
    let scroll = try await scene.review()
    #expect(scroll.screen.app == browser)
    #expect(scroll.action == .scroll(.down, nil))
    try await scene.approve()
    try await scene.requireResult()
    #expect(scene.session.completed == 2)
}

@MainActor @Test func routineSaveCancellationAndStaleReviewDoNotWrite() async throws {
    let scene = RoutineLifecycle()
    try await scene.record()
    try await scene.reviewSave()
    let stale = scene.session.revision
    scene.session.stop()
    try await scene.session.saveRoutine(title, revision: stale)
    #expect(scene.store.routines.isEmpty)
    await scene.workspace.activate(desk)

    try await scene.record()
    try await scene.reviewSave()
    try #require(scene.session.revision != stale)
    try await scene.session.saveRoutine(title, revision: stale)
    #expect(scene.store.routines.isEmpty)
    if case .saving = scene.session.phase {} else { Issue.record("An old button replaced the current save review") }
}

@MainActor @Test(arguments: [true, false]) func routineMenuReviewRechecksPermissionAndSavedMembership(deny: Bool) async throws {
    let scene = RoutineLifecycle()
    let item = try scene.seed([.menu("View", "Show Sidebar")])
    await scene.workspace.activate(notes)
    scene.session.submit("Run \(title)")
    let proposal = try await scene.review()
    #expect(proposal.action.target?.label == "Show Sidebar")
    #expect(proposal.action.target?.source == .menu)
    if deny { await scene.workspace.deny() }
    else { try scene.store.remove(item) }
    scene.session.confirm(revision: scene.session.revision)
    let issue = try await scene.requireStopped()
    if deny { #expect(issue.controlTarget?.bundle == notes.bundle) }
    #expect(await scene.workspace.attempted == 0)
    #expect(scene.session.completed == 0)
}

@MainActor @Test(arguments: [
    #"Open Notes then make a new note then type "Synthetic password: orchid""#,
    "Open Ardia then open https://example.com/public?account=synthetic",
    "Open Notes then press Command-F"
]) func routineCannotSavePrivateOrIncompleteSequence(request: String) async throws {
    let scene = RoutineLifecycle()
    scene.session.submit(request)
    try await scene.finishRecording(expected: request.contains("make a new note") ? 3 : 2)
    #expect(!scene.session.canSave)
    scene.session.submit("Save this as \(title)")
    _ = try await scene.requireStopped()
    #expect(scene.store.routines.isEmpty)
}

@MainActor @Test func routineUnverifiedInputStopsReplayAndCannotBecomeDraft() async throws {
    let scene = RoutineLifecycle()
    let item = try scene.seed([.open, .document, .write(literal)])
    scene.session.submit("Run \(title)")
    try await scene.approve()
    await scene.workspace.failVerification()
    try await scene.approve()
    let issue = try await scene.requireStopped()
    #expect(issue.message == "Synthetic verification failed")
    #expect(scene.session.completed == 1)
    #expect(await scene.workspace.dispatched.map(\.proposal.action) == [.launch(notes), .key(.new)])
    #expect(!scene.session.canSave)
    #expect(scene.store.routines == [item])
}

@MainActor @Test func routineLiveMicCannotSaveOrReplay() async throws {
    let scene = RoutineLifecycle()
    let item = try scene.seed([.open])
    try await scene.record()
    let before = await scene.workspace.dispatched.count
    for request in ["Save this as Weekend setup", "Run \(title)"] {
        scene.session.submit(request, origin: .liveMic)
        let issue = try await scene.requireStopped()
        #expect(issue.message.contains("voice shortcut"))
        #expect(await scene.workspace.dispatched.count == before)
        #expect(scene.store.routines == [item])
    }
}
