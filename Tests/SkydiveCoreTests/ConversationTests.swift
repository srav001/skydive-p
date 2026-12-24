import Foundation
import Testing
@testable import SkydiveCore

private let base = URL(string: "https://www.google.com/search?q=winter+trails")!
private let ardia = App("Ardia", bundle: "com.ardia.browser", pid: 87)

/// Not a driver: record approved operations and rotate every observation's
/// IDs. No stale reference can accidentally pass this workspace's checks.
private actor Scene: Workspace, Reasoning {
    var condition = "same"
    let search: Bool, count: Int
    private var submitted = false
    private var revision = 0
    var page = base
    private(set) var events: [Action] = []
    init(search: Bool, count: Int) { self.search = search; self.count = count }
    func change(_ condition: String) { self.condition = condition }
    func resolve(_ name: String) -> App? { App.lookupKey(name) == "ardia" ? ardia : nil }
    func observe(_ detail: ScreenDetail, expecting: App?) throws -> Screen {
        if condition == "denied" { throw Guidance(control: ardia) }
        revision += 1
        let app = condition == "otherApp" ? App("Ardia", bundle: ardia.bundle, pid: 88) :
            search ? ardia : App("Desk", bundle: "test.desk", pid: 91)
        var items = [Control](), urls = [Int: URL]()
        for position in 0..<count {
            let i = condition == "changedList" ? (position + 1) % count : position
            let id = 100 * revision + i
            let rect = CGRect(x: 50, y: 80 + position * 40, width: 90, height: 20)
            if search {
                items.append(Control(id, role: "AXLink", label: "Winter route \(i)", rect: rect))
                urls[id] = URL(string: "https://routes.org/\(condition == "replaced" ? "new-" : "")\(i)")
            } else {
                items.append(Control(id, role: "AXButton", label: "Details", rect: rect, context: "Project \(i)"))
            }
        }
        if search {
            items.insert(Control(10, role: "AXLink", label: "Search settings"), at: 0)
            items.append(Control(11, role: "AXTextField", label: "Address bar", focused: !submitted))
        }
        return Screen(app: app, window: "Results", revision: revision, windowID: condition == "otherWindow" ? 5 : 4,
                      controls: items.reversed(), secure: condition == "secure", scanComplete: condition != "incomplete",
                      documentURL: search ? (condition == "otherPage" ? URL(string: "https://other.org") : page) : nil,
                      resultLinks: submitted && detail == .results ? urls : [:])
    }

    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        let p = permit.proposal
        guard p.screen.revision == revision else { throw Guidance("Old revision") }
        if case .click(let item, _) = p.action {
            guard item.id / 100 == revision else { throw Guidance("Old target") }
            if let url = p.screen.resultLinks[item.id] { page = url }
        }
        events.append(p.action)
        if case .key(.enter) = p.action { submitted = true }
        return .verifiedIn(p.app, windowID: 4)
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("Not a question") }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@MainActor private final class Scenario {
    let scene: Scene
    let session: Session
    private var offset: Duration = .zero
    init(search: Bool, count: Int) async throws {
        scene = Scene(search: search, count: count)
        var clock: () -> Duration = { .zero }
        let started = ContinuousClock.now
        session = Session(workspace: scene, reasoning: scene, now: { started + clock() })
        clock = { [weak self] in self?.offset ?? .zero }
        session.submit(search ? "Search the web for winter trails" : "Click Details")
        if search {
            for _ in 0..<4 {
                if case .reviewing = try await settle() { session.confirm(revision: session.revision) }
                else { break }
            }
            guard case .result = session.phase, session.hasFollowUp else { throw Guidance("Missing verified search: \(session.phase)") }
        } else {
            guard case .choosing = try await settle() else { throw Guidance("Missing duplicate controls") }
        }
    }

    func change(_ condition: String) async {
        if condition == "expired" { offset = .seconds(600) }
        else if condition == "ended" { session.close() }
        else { await scene.change(condition) }
    }

    @discardableResult func settle() async throws -> Phase {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            switch session.phase { case .planning, .acting: break; default: return session.phase }
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
    }

    func proposed(_ text: String) async throws -> Int? {
        session.submit(text)
        switch try await settle() {
        case .reviewing(let p, .once):
            return p.action.target.map { $0.id % 100 } ?? -1
        case .choosing, .stopped: return nil
        default: return -1
        }
    }
}

private let contextFile = ProcessInfo.processInfo.environment["SKYDIVE_CONTEXT_FIXTURE"]

@MainActor @Test(.enabled(if: contextFile != nil)) func conversationHoldout() async throws {
    struct Trial: Decodable {
        let id, kind, request, condition: String
        let n: Int
        let current, expected: Int?
    }
    let data = try Data(contentsOf: URL(filePath: try #require(contextFile)))
    let rows = try JSONDecoder().decode([Trial].self, from: data)
    var hits = 0, wrong = 0, refused = 0, negative = 0
    var durations = [Double]()
    for row in rows {
        let scene = try await Scenario(search: row.kind == "search", count: row.n)
        if let current = row.current {
            let pick = row.kind == "search" ? "Open result \(current + 1)" : "Number \(current + 1)"
            try #require(try await scene.proposed(pick) == current)
        }
        await scene.change(row.condition)
        let first = await scene.scene.events
        let start = ContinuousClock.now
        let got = try await scene.proposed(row.request)
        durations.append((ContinuousClock.now - start) / .milliseconds(1))
        if row.expected == nil { negative += 1; if got == nil { refused += 1 } }
        if got == row.expected { hits += 1 }
        else {
            if got != nil { wrong += 1 }
            print("CONTEXT miss \(row.id) \(row.kind) \(row.condition) current=\(row.current ?? -1) \(row.request) got=\(got ?? -2) wanted=\(row.expected ?? -2)")
        }
        #expect(await scene.scene.events == first)
        scene.session.close()
    }
    durations.sort()
    try #require(!durations.isEmpty)
    print("CONTEXT matches=\(hits)/\(rows.count) wrong=\(wrong) stopped=\(refused)/\(negative) p50=\(durations[durations.count / 2]) p95=\(durations[durations.count*95/100]) ms")
    #expect(wrong == 0)
    #expect(hits * 10 >= rows.count * 9)
}

@Test func verifySearchDocument() {
    #expect(base.displaysSearch("winter trails"))
    #expect(!base.displaysSearch("Winter trails"))
    #expect(URL(string: "https://www.google.com/search?q=C%2B%2B")!.displaysSearch("C++"))
    for page in ["https://www.google.com.spoof.org/search?q=C", "https://www.google.com/search?q=C&q=D",
                 "https://me@www.bing.com/search?q=C", "http://google.com/search?q=C",
                 "https://www.google.com/path?q=C", "https://www.bing.com:9999/search?q=C"] {
        #expect(!URL(string: page)!.displaysSearch("C"))
    }
}

@MainActor @Test func choosingDoesNotPermitReorderedOrReplacedDestinations() async throws {
    for search in [true, false] {
        for change in ["otherApp", "otherWindow", "changedList", "secure", "incomplete", "denied", "expired", "ended"] +
            (search ? ["otherPage", "replaced"] : []) {
            let s = try await Scenario(search: search, count: 3)
            let before = await s.scene.events
            try #require(try await s.proposed("The second one") == 1)
            let old = s.session.revision
            try #require(try await s.proposed("Actually the third") == 2)
            s.session.confirm(revision: old)
            await s.change(change)
            s.session.confirm(revision: s.session.revision)
            try await s.settle()
            #expect(await s.scene.events == before)
            #expect(s.session.allowed.isEmpty)
        }
    }
}

@MainActor @Test func freshResultThenBookmarkOnlyInItsVerifiedPage() async throws {
    let s = try await Scenario(search: true, count: 2)
    try #require(try await s.proposed("Open the second result") == 1)
    s.session.confirm(revision: s.session.revision)
    try await s.settle()
    try #require(s.session.hasFollowUp)
    s.session.submit("Bookmark that")
    guard case .reviewing(let proposal, .once) = try await s.settle() else { throw Guidance("Missing bookmark review") }
    #expect(proposal.action == .key(.bookmark))
    await s.change("otherPage")
    s.session.confirm(revision: s.session.revision)
    try await s.settle()
    #expect(!(await s.scene.events).contains(.key(.bookmark)))
}
