import Foundation
import Testing
@testable import SkydiveCore

@Test func loadingWeightsIsNotNecessaryForNativeOrLiteralRequests() {
    for text in ["Open Finder", "Type: What does this page say?", "Search for what is on my screen",
                 "What is focused?", "Is the Maps switch on?", "Show me how to click Clear", "What is my password?"] {
        #expect(!ScreenDemand.likely(text))
    }
    #expect(ScreenDemand.likely("Describe this chart"))
}

@Test func visualExplanationsAreReadOnlyAndPrivateDataDoesNotStartPrediction() throws {
    for text in ["Walk me through the cycle illustrated in this diagram",
                 "Give me a description of the picture on this page", "What does the figure show?"] {
        #expect(ScreenDemand.likely(text))
        #expect(Commands.guidance(text) == nil)
        guard case .ask = try Commands.parse(text).first else { Issue.record("Expected a read-only question"); continue }
    }
    #expect(Commands.guidance("Walk me through sharing the picture") != nil)
    for text in ["Where is the private signing key on this page?", "Read out the recovery phrase in the photo",
                 "What does the login code in this image say?", "What do the colors on a chart generally mean?"] {
        #expect(!ScreenDemand.likely(text))
    }
    let secret = "Read the private signing key shown in this image."
    #expect(!(1...secret.count).contains { ScreenDemand.likely(String(secret.prefix($0))) })
}

private let forecast = ProcessInfo.processInfo.environment["SKYDIVE_FORECAST_FIXTURE"]

@Test(.enabled(if: forecast != nil)) func screenDemandForecast() throws {
    struct Trial: Decodable { let id, request: String; let visual: Bool }
    let url = URL(filePath: try #require(forecast))
    let rows = try JSONDecoder().decode([Trial].self, from: Data(contentsOf: url))
    var hits = 0, wasted = 0, positive = 0, transient = 0
    var times = [Double](), remaining = [Int]()
    for row in rows {
        if row.visual { positive += 1 }
        var first: Int?
        for n in 1...row.request.count {
            let text = String(row.request.prefix(n))
            let instant = ContinuousClock.now
            let likely = ScreenDemand.likely(text)
            times.append((ContinuousClock.now - instant) / .microseconds(1))
            if likely, first == nil { first = n }
        }
        let pick = ScreenDemand.likely(row.request)
        if pick && row.visual {
            hits += 1
            if let first { remaining.append(row.request.count - first) }
        }
        if pick && !row.visual { wasted += 1 }
        if !row.visual && first != nil { transient += 1 }
        if row.visual != pick || first != nil && !row.visual {
            print("FORECAST miss \(row.id) visual=\(row.visual) predicted=\(pick) transient=\(first != nil): \(row.request)")
        }
    }
    try #require(positive > 0 && !remaining.isEmpty)
    times.sort()
    remaining.sort()
    print("FORECAST hits=\(hits)/\(positive) wasted=\(wasted)/\(rows.count - positive) anyPrefix=\(transient) leadCharacters=\(remaining[remaining.count/2]) p50=\(times[times.count/2]) p95=\(times[times.count*95/100]) µs per character")
    #expect(wasted == 0)
    #expect(hits * 10 >= positive * 8)
}
