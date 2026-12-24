import Foundation
import SkydiveCore
import Testing
@testable import SkydiveMac

private struct Window: Decodable {
    struct Item: Decodable { let label, role, context: String }
    struct Query: Decodable { let request: String; let expected: [Int] }
    let app, id: String
    let controls: [Item]
    let queries: [Query]

    /// The same window can expose content before its toolbar. Remap the
    /// original answers rather than maintaining a second copy of the data.
    var contentFirst: Window {
        let order = controls.indices.sorted { !controls[$0].context.isEmpty && controls[$1].context.isEmpty }
        let positions = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return Window(app: app, id: "back-" + id, controls: order.map { controls[$0] }, queries: queries.map {
            Query(request: $0.request, expected: $0.expected.map { positions[$0]! }.sorted())
        })
    }
}

/// Only proposals: this workspace has no live workspace, images or executor.
private struct Fixture: Workspace {
    let screen: Screen
    func resolve(_ name: String) -> App? { nil }
    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen { screen }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("Not a question") }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        Issue.record("Dispatched an input in a proposal-only benchmark")
        throw Guidance("No desktop")
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_DENSE_BENCH"] == "1"))
@MainActor func denseWindows() async throws {
    let paths = ProcessInfo.processInfo.environment["SKYDIVE_DENSE_FIXTURE"].map { [$0] }
        ?? ["dense", "dense-extra"].map { "Tests/SkydiveCoreTests/Fixtures/\($0).json" }
    let engine = ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"
    let brain = LocalIntelligence(executable: URL(filePath: engine))
    try await brain.prepare()
    for path in paths {
        let cases = try JSONDecoder().decode([Window].self, from: Data(contentsOf: URL(filePath: path)))
        try await evaluate(cases, with: brain)
        try await evaluate(cases.map(\.contentFirst), with: brain)
    }
    await brain.releaseIfIdle()
}

@MainActor private func evaluate(_ cases: [Window], with brain: LocalIntelligence) async throws {
    var totals = [Int: Int](), matched = [Int: Int](), times = [Double]()
    var wrong = 0
    for window in cases {
        let controls = window.controls.enumerated().map { index, item in
            Control(index, role: item.role, label: item.label, context: item.context)
        }
        let desk = Fixture(screen: Screen(app: App(window.app, bundle: "synthetic.\(window.id)"), controls: controls))
        let session = Session(workspace: desk, reasoning: brain)
        for (index, query) in window.queries.enumerated() {
            let start = ContinuousClock.now
            session.submit(query.request)
            while case .planning = session.phase {
                try #require(ContinuousClock.now - start < .seconds(30))
                try await Task.sleep(for: .milliseconds(1))
            }
            let ms = (ContinuousClock.now - start) / .milliseconds(1)
            times.append(ms)
            var found = [Int](), outcome = ""
            switch session.phase {
            case .reviewing(let proposal, _):
                found = [try #require(proposal.action.target?.id)]
                outcome = proposal.needsReview ? "inferred" : "direct"
            case .choosing(let options):
                found = options.compactMap { $0.action.target?.id }.sorted()
                outcome = "choices"
            case .stopped(let issue): outcome = issue.message
            default: Issue.record("Unexpected non-selection outcome")
            }
            // More than six duplicates do not fit in the chooser: the panel
            // must ask for specificity rather than offer a guessed target.
            let ok = found == query.expected || query.expected.count > 6 && found.isEmpty && outcome.contains("too many")
            if query.expected.count != 1 { #expect(ok, "Absent or ambiguous: \(query.request)") }
            if !ok && !found.isEmpty { #expect(outcome == "inferred", "Confident wrong proposal: \(query.request)") }
            totals[index, default: 0] += 1
            if ok { matched[index, default: 0] += 1 } else if found.count == 1 { wrong += 1 }
            print("DENSE \(window.id)-\(index) ok=\(ok) ms=\(Int(ms)) \(query.request) got=\(found) expected=\(query.expected) \(outcome)")
            session.close()
        }
    }
    try #require(!times.isEmpty)
    times.sort()
    #expect(matched.values.reduce(0, +) * 10 >= times.count * 9)
    for key in totals.keys.sorted() { print("CATEGORY \(key) correct=\(matched[key, default: 0])/\(totals[key]!)") }
    print("DENSE total=\(matched.values.reduce(0,+))/\(times.count) wrong=\(wrong) p50=\(times[times.count / 2]) p95=\(times[Int(ceil(Double(times.count) * 0.95))-1])")
}
