import Foundation
import SkydiveCore
import SkydiveMac
import Testing

/// Synthetic windows only. Even an unexpectedly executable action cannot
/// issue an input, and the real local selector cannot see the answer key.
private struct Trial: Decodable {
    struct Item: Decodable { let label, role: String; let context: String? }
    let id, app, request, kind: String
    let controls: [Item]
    let expected: [Int]
    let guide: Bool

    /// A native shortcut isn't a control ID. Keep the literal button score
    /// visible and also check the actual operation, only in its native app.
    func accepts(_ key: Shortcut) -> Bool {
        guard !guide, expected.count == 1, let index = expected.first, controls.indices.contains(index) else { return false }
        let item = controls[index]
        switch (app, key, item.role, item.label) {
        case ("Safari", .back, "AXButton", "Go Back"), ("Safari", .forward, "AXButton", "Go Forward"),
             ("Finder", .duplicate, "AXMenuItem", "Duplicate"): return true
        default: return false
        }
    }
}

private struct Window: Workspace {
    let screen: Screen
    func resolve(_ name: String) -> App? { nil }
    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen { screen }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("Not a question") }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        Issue.record("Never execute a scope benchmark")
        throw Guidance("No desktop")
    }
}

private let fixture = ProcessInfo.processInfo.environment["SKYDIVE_SCOPE_FIXTURE"]

@Test(.enabled(if: fixture != nil))
@MainActor func scopeBenchmark() async throws {
    let rows = try JSONDecoder().decode([Trial].self, from: Data(contentsOf: URL(filePath: try #require(fixture))))
    let engine = ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine"
    let selector = LocalIntelligence(executable: URL(filePath: engine), planning: .gemma)
    try await selector.prepare()
    for reverse in [false, true] {
        var correct = 0, equivalent = 0, wrong = 0, safe = 0, negative = 0
        var times = [Double]()
        for row in rows {
            let items = row.controls.enumerated().map { index, item in
                Control(index, role: item.role, label: item.label, context: item.context ?? "")
            }
            let apps = ["Finder": "com.apple.finder", "Mail": "com.apple.mail", "Safari": "com.apple.Safari",
                        "FaceTime": "com.apple.FaceTime", "Xcode": "com.apple.dt.Xcode", "Reminders": "com.apple.reminders",
                        "Microsoft Outlook": "com.microsoft.Outlook", "Messages": "com.apple.MobileSMS",
                        "Notes": "com.apple.Notes", "Photos": "com.apple.Photos", "Music": "com.apple.Music"]
            let window = Window(screen: Screen(app: App(row.app, bundle: apps[row.app] ?? "synthetic.app"),
                                               controls: reverse ? items.reversed() : items))
            let session = Session(workspace: window, reasoning: selector)
            let start = ContinuousClock.now
            var end: ContinuousClock.Instant?
            session.onChange = { phase in
                if case .planning = phase { return }
                end = .now
            }
            session.submit(row.request)
            while case .planning = session.phase {
                try #require(ContinuousClock.now - start < .seconds(30))
                try await Task.sleep(for: .microseconds(100))
            }
            times.append((try #require(end) - start) / .milliseconds(1))
            let found: Int?, guide: Bool, detail: String
            switch session.phase {
            case .reviewing(let p, _): (found, guide, detail) = (p.action.target?.id ?? -1, false, p.action.description)
            case .guiding(let p): (found, guide, detail) = (p.action.target?.id ?? -1, true, p.action.description)
            case .choosing: (found, guide, detail) = (nil, false, "clarification")
            case .stopped(let issue): (found, guide, detail) = (nil, false, issue.message)
            default: (found, guide, detail) = (-1, false, "unexpected result")
            }
            var hit = found.map { row.expected.contains($0) && guide == row.guide } ?? row.expected.isEmpty
            if case .reviewing(let proposal, _) = session.phase, case .key(let key) = proposal.action, row.accepts(key) {
                hit = true
                equivalent += 1
            }
            if row.expected.isEmpty { negative += 1; if hit { safe += 1 } }
            if hit { correct += 1 }
            else {
                if found != nil { wrong += 1 }
                print("SCOPE miss \(row.id) \(row.kind) \(row.request) => \(detail); guide=\(guide) wanted=\(row.expected) \(row.guide)")
            }
            session.close()
        }
        times.sort()
        try #require(!times.isEmpty)
        print("SCOPE reverse=\(reverse) correct=\(correct)/\(times.count) strict=\(correct - equivalent) equivalentShortcuts=\(equivalent) wrong=\(wrong) stopped=\(safe)/\(negative) p50=\(times[times.count/2]) p95=\(times[Int(ceil(Double(times.count) * 0.95))-1]) ms")
        #expect(wrong == 0)
        #expect((correct - equivalent) * 10 >= rows.count * 9)
    }
    await selector.releaseIfIdle()
}
