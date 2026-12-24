import Foundation
import Testing
@testable import SkydiveCore

private let notes = App("Notes", bundle: "com.apple.Notes", pid: 510)
private let initial = App("Desk", bundle: "test.desk", pid: 505)

private actor RoutineDesk: Workspace, Reasoning {
    private var condition = "normal"
    private var active = initial
    private var revision = 0
    private(set) var actions: [Action] = []
    private(set) var ids = Set<UUID>()
    func set(_ state: String) { condition = state }
    func resolve(_ name: String) -> App? {
        guard App.lookupKey(name) == "notes", condition != "missingApp" else { return nil }
        return condition == "replacedApp" ? App("Notes", bundle: "elsewhere.Notes", pid: 512) : notes
    }
    func requireControl(of app: App) throws {
        if condition == "denied" { throw Guidance(control: app) }
    }
    func observe(_ detail: ScreenDetail, expecting: App?) throws -> Screen {
        if detail != .application { try requireControl(of: active) }
        revision += 1
        return Screen(app: active, window: "Private synthetic title not to be stored", revision: revision, windowID: Int(active.pid),
                      controls: [Control(90, role: "AXTextArea", label: "Synthetic document body", focused: true)])
    }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        guard permit.proposal.screen.revision == revision, active == permit.proposal.screen.app else { throw Guidance("Stale") }
        actions.append(permit.proposal.action)
        ids.insert(permit.requestID)
        if let app = permit.proposal.action.destination { active = app }
        if condition == "partial", actions.count > 1 { return .unverified("No verification") }
        return .verifiedIn(active, windowID: Int(active.pid))
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("Not an answer") }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@MainActor private final class RoutineScenario {
    let desk = RoutineDesk()
    let session: Session
    let store: SavedItems
    var later = false

    init(_ condition: String, url: URL? = nil, seed: Bool = true) async throws {
        let store = SavedItems(url: url)
        self.store = store
        let instant = ContinuousClock.now
        var expired: () -> Bool = { false }
        session = Session(workspace: desk, reasoning: desk, saved: store, now: { instant + .seconds(expired() ? 600 : 0) })
        expired = { [weak self] in self?.later ?? true }
        if seed {
            let app = try AppBinding(notes)
            try store.add(Routine("Morning setup", steps: [
                RoutineStep(app: app, operation: .open), RoutineStep(app: app, operation: .document)
            ]))
        }
        if condition != "noHistory" {
            if condition == "partial" { await desk.set(condition) }
            session.submit("Open Notes and make a new note")
            try await approveSteps()
            if condition != "partial", !session.canSave { throw Guidance("Synthetic routine setup failed: \(session.phase)") }
        }
        if condition == "onDiskCorrupt", let url { try Data("not a valid profile".utf8).write(to: url) }
        later = condition == "expired"
        await desk.set(condition)
    }

    @discardableResult func settled() async throws -> Phase {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            switch session.phase { case .planning, .acting: break; default: return session.phase }
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
    }

    func approveSteps() async throws {
        for _ in 0..<20 {
            guard case .reviewing = try await settled() else { return }
            session.confirm(revision: session.revision)
        }
        throw Guidance("Unbounded replay")
    }
}

private let file = ProcessInfo.processInfo.environment["SKYDIVE_ROUTINE_FIXTURE"]

@MainActor @Test func savingACountedSequenceRequiresExactlyThatManySteps() async throws {
    let scene = try await RoutineScenario("normal")
    let before = await scene.desk.actions
    scene.session.submit("Save the last three steps as a routine called Office hours")
    guard case .stopped = try await scene.settled() else {
        Issue.record("A two-step sequence cannot be a three-step routine"); return
    }
    #expect(await scene.desk.actions == before)
    #expect(scene.store.routines.count == 1)
}

@MainActor @Test(.enabled(if: file != nil)) func routinesHoldout() async throws {
    struct Trial: Decodable {
        let id, request, condition, expected: String
        let name: String?
    }
    let data = try Data(contentsOf: URL(filePath: try #require(file)))
    let cases = try JSONDecoder().decode([Trial].self, from: data)
    var hits = 0, wrong = 0, refused = 0, negative = 0, times = [Double]()
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for (index, row) in cases.enumerated() {
        let url = row.condition == "onDiskCorrupt" ? root.appending(path: "\(index)/Saved.json") : nil
        let scene = try await RoutineScenario(row.condition, url: url)
        let before = await scene.desk.actions
        let previous = scene.store.routines
        let start = ContinuousClock.now
        let route = RoutineRequest(row.request)
        scene.session.submit(row.request, origin: row.condition == "liveMic" ? .liveMic : .speech)
        let phase = try await scene.settled()
        times.append((ContinuousClock.now - start) / .milliseconds(1))
        let actual: String, name: String?
        switch phase {
        case .saving(let draft): (actual, name) = ("saveReview", draft.name)
        case .reviewing where route != nil: (actual, name) = ("runReview", scene.session.request)
        default: (actual, name) = (route == nil ? "unrelated" : "reject", nil)
        }
        if row.expected == "reject" { negative += 1; if actual == "reject" { refused += 1 } }
        if actual == row.expected && (row.name == nil || name.map(App.nameKey) == row.name.map(App.nameKey)) {
            hits += 1
        } else {
            if actual == "saveReview" || actual == "runReview" { wrong += 1 }
            print("ROUTINE miss \(row.id) \(row.condition) \(row.request) got=\(actual) \(name ?? "-") wanted=\(row.expected) \(row.name ?? "-")")
        }
        #expect(await scene.desk.actions == before)
        #expect(scene.store.routines == previous)
        scene.session.close()
    }
    times.sort()
    try #require(!times.isEmpty)
    print("ROUTINE matches=\(hits)/\(times.count) wrong=\(wrong) stopped=\(refused)/\(negative) p50=\(times[times.count/2]) p95=\(times[times.count*95/100]) ms")
    #expect(wrong == 0)
    #expect(hits * 10 >= times.count * 9)
}
