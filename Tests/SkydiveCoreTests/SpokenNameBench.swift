import Foundation
import Testing
@testable import SkydiveCore

private struct VoiceTrial: Decodable {
    struct Alias: Decodable { let spoken, app: String }
    let id, origin, request, expected: String
    let apps, controls: [String]
    let aliases: [Alias]
    let target: String?
}

private struct TestApps: Workspace, Reasoning {
    let data: VoiceTrial
    func app(_ name: String) -> App {
        let id = name.utf8.map { String($0, radix: 16) }.joined()
        return App(name, bundle: "org.example.app" + id)
    }
    func resolve(_ name: String) -> App? {
        data.apps.first { App.nameKey($0) == App.lookupKey(name) }.map(app)
    }
    func observe(_ detail: ScreenDetail, expecting: App?) -> Screen {
        Screen(app: App("Workspace", bundle: "test.desktop"), controls: data.controls.enumerated().map {
            Control($0.offset, role: "AXButton", label: $0.element)
        })
    }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) -> String { "No change" }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState {
        Issue.record("The alias test must stop at review")
        throw Guidance("No desktop")
    }
}

private let voicePath = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_NAMES_FIXTURE"]
@Test(.enabled(if: voicePath != nil))
@MainActor func spokenNameBenchmark() async throws {
    let examples = try JSONDecoder().decode([VoiceTrial].self, from: Data(contentsOf: URL(filePath: try #require(voicePath))))
    var times = [Double](), correct = 0, wrong = 0, considered = 0, invalid = 0
    for example in examples {
        let env = TestApps(data: example), store = SavedItems()
        let origin: Session.Origin = switch example.origin {
        case "speech": .speech
        case "liveMic": .liveMic
        default: .typed
        }
        var names = [SpokenName]()
        for entry in example.aliases {
            if let name = try? SpokenName(entry.spoken, for: env.app(entry.app)) {
                names.append(name)
                try? store.add(name)
            } else { invalid += 1; print("VOICELEX invalid \(example.id): \(entry.spoken)") }
        }
        let session = Session(workspace: env, reasoning: env, saved: store)
        var actual = "ignore", app: String?
        let commands = (try? Commands.parse(example.request)) ?? []
        if let launch = SpokenLaunch(example.request, commands: commands) {
            do { if try launch.match(names, origin: origin) != nil { actual = "pending" } }
            catch { actual = "clarify" }
        }
        let start = ContinuousClock.now
        session.submit(example.request, origin: origin)
        while case .planning = session.phase {
            try #require(ContinuousClock.now - start < .seconds(3))
            await Task.yield()
        }
        times.append((ContinuousClock.now - start) / .milliseconds(1))
        if actual == "pending" {
            considered += 1
            switch session.phase {
            case .reviewing(let proposal, .once):
                if case .launch(let destination) = proposal.action, proposal.needsReview {
                    actual = "suggest"
                    app = destination.name
                }
            case .stopped: actual = "clarify"
            default: break
            }
        }
        if example.expected == "ignore" {
            // Judge the user's actual review, not just a duplicate call to
            // the parser. A supposedly ignored name must behave exactly as
            // it would with no dictionary, including literals and workflows.
            let clean = Session(workspace: env, reasoning: env)
            clean.submit(example.request, origin: origin)
            while case .planning = clean.phase {
                try #require(ContinuousClock.now - start < .seconds(5))
                await Task.yield()
            }
            let equal: Bool = switch (session.phase, clean.phase) {
            case let (.reviewing(p, reason), .reviewing(q, baseline)):
                p.action == q.action && reason == baseline && p.needsReview == q.needsReview
            case let (.guiding(p), .guiding(q)): p.action == q.action
            case let (.choosing(p), .choosing(q)): p.map(\.action) == q.map(\.action)
            case let (.result(first), .result(second)): first == second
            case let (.stopped(first), .stopped(second)): first.message == second.message
            default: false
            }
            #expect(equal && session.plan == clean.plan, "\(example.id): ignored alias changed the review")
            clean.close()
        }
        if actual == example.expected, app == example.target { correct += 1 }
        else {
            print("VOICELEX miss \(example.id): \(example.request) expected \(example.expected) \(example.target ?? "") → \(actual) \(app ?? "")")
            if actual == "suggest" { wrong += 1 }
        }
        #expect(session.request == example.request.trimmed)
        session.close()
    }
    times.sort()
    print("VOICELEX total=\(correct)/\(times.count) wrong=\(wrong) considered=\(considered) invalidRecords=\(invalid) p50=\(times[times.count/2]) p95=\(times[Int(ceil(Double(times.count)*0.95))-1]) ms")
    #expect(correct == times.count)
    #expect(wrong == 0)
}
