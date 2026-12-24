import Foundation
import Testing
@testable import SkydiveCore

private struct Phrase: Decodable {
    let spoken: String
    let commands: [[String]]
}

private func tokens(_ command: Command) -> [String] {
    switch command {
    case .folder(let folder): ["folder", folder.rawValue]
    case .key(let key): ["key", key.rawValue]
    case .scroll(let direction): ["scroll", direction.rawValue]
    case .open(let name, _): ["open", name]
    case .menu(let name, let item): ["menu", name] + (item.map { [$0] } ?? [])
    case .type(let value, let field): ["type", value] + (field.map { [$0] } ?? [])
    case .message(let text, let send, let target):
        [target == .here ? (send ? "sendHere" : "draftHere") : (send ? "message" : "draft")] + (text.map { [$0] } ?? [])
    case .sendMessage(let text): ["send", text]
    case .toggle(let name, let desired): [desired ? "on" : "off", name]
    case .interact(let name, let kind, _):
        [kind == .single ? "click" : (kind == .double ? "double" : "right"), name]
    case .drag(let from, let to): ["drag", from, to]
    case .ask(let question): ["ask", question]
    case .goal(let goal): ["goal", goal]
    case .missingMovement(let text, let question): ["missingMovement", text, question]
    case .page(let page): ["page", page.action.description]
    case .control(let intent): ["control"] + intent.names
    case .result(let number): ["result", String(number)]
    case .search(let query, _), .query(let query): ["search", query]
    case .findText(let query): ["findText", query]
    }
}

@Test func commonCommands() throws {
    let path = try #require(Bundle.module.url(forResource: "commands", withExtension: "json", subdirectory: "Fixtures"))
    let cases = try JSONDecoder().decode([Phrase].self, from: Data(contentsOf: path))
    #expect(Set(cases.map(\.spoken)).count == cases.count)
    var times = [Double]()
    _ = try Commands.parse("Click Refresh")
    for item in cases {
        let start = DispatchTime.now().uptimeNanoseconds
        let result: [Command]
        do { result = try Commands.parse(item.spoken) }
        catch {
            Issue.record("Could not parse \(item.spoken): \(error)")
            continue
        }
        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        let got = result.map(tokens)
        #expect(got == item.commands, "\(item.spoken)")
        if got != item.commands { print("PARSE MISS \(item.spoken) → \(got)") }
    }
    try #require(times.count == cases.count)
    times.sort()
    print("PARSE \(cases.count) cases p50 \(times[times.count / 2]) p95 \(times[times.count * 95 / 100]) ms")
}
