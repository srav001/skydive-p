import Foundation
import Testing
@testable import SkydiveCore

@Test func chatFullCommandCorpus() throws {
    struct Example: Decodable { let command, kind: String; let text: String? }
    let url = try #require(Bundle.module.url(forResource: "chat", withExtension: "json", subdirectory: "Fixtures"))
    let cases = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
    var times = [Double]()
    for row in cases {
        let start = ContinuousClock.now
        let commands = (try? Commands.parse(row.command)) ?? []
        times.append((ContinuousClock.now - start) / .microseconds(1))
        if row.kind == "reject" {
            #expect(!commands.contains { if case .message = $0 { true } else { false } }, "\(row.command)")
            continue
        }
        guard commands.count == 1, case .message(let value, let send, _) = commands[0] else {
            Issue.record("Not a message: \(row.command) → \(commands)")
            continue
        }
        #expect(value?.utf16.map { $0 } == row.text?.utf16.map { $0 }, "\(row.command) → \(value ?? "nil")")
        if row.kind != "clarify" { #expect(send == (row.kind == "send"), "\(row.command)") }
    }
    times.sort()
    print("CHATPARSE \(cases.count) p50=\(Int(times[times.count/2]))µs p95=\(Int(times[times.count*95/100]))µs")
}

@Test(arguments: [
    ("To send a message in ChatGPT app.", nil, true),
    ("In the ChatGPT app, in the input chat box, type “Hello” and send it", "Hello", true),
    ("ChatGPT app in the input control type something", "something", false),
    ("Ask ChatGPT: What is sky?", "What is sky?", true),
    ("Ask ChatGPT to compare oak and maple", "compare oak and maple", true),
    ("Tell Chat GPT to list four towns.", "list four towns.", true),
    ("Ask ChatGPT: To be or not to be?", "To be or not to be?", true),
    ("Ask ChatGPT “To open or not to open?”", "To open or not to open?", true),
    ("In ChatGPT, could you please send a message saying Hello?", "Hello?", true),
    ("Send a message to Chat GPT saying Hi", "Hi", true),
    ("Send ChatGPT a message saying Hi", "Hi", true),
    ("In ChatGPT, type “Hello” and click the Send button", "Hello", true),
    ("Could you please open the Chat G P T app and type “Hello”?", "Hello", false),
    ("Send this in ChatGPT: Hello", "Hello", true),
    ("Type in ChatGPT: Hello", "Hello", false),
    ("Type Hello in ChatGPT", "Hello", false),
    ("Type “Hello” in ChatGPT and then send it", "Hello", true),
    ("Type “Hello” in ChatGPT, draft only", "Hello", false),
    ("In ChatGPT, type saying Hello", "saying Hello", false),
    ("Type “Hello” into the input box in ChatGPT", "Hello", false),
    ("In ChatGPT, type Hello and send it", "Hello and send it", false),
    ("In ChatGPT, type Hello and don't send yet", "Hello", false),
    ("In ChatGPT, type “Hello” but leave it unsent.", "Hello", false),
    ("In ChatGPT, type “Hello” without sending it.", "Hello", false),
    ("In ChatGPT, type “Hello”, draft only.", "Hello", false),
    ("In ChatGPT, type “Go into Mail, then click Send. Don’t type.”", "Go into Mail, then click Send. Don’t type.", false),
] as [(String, String?, Bool)])
func parsesExplicitChatGPTRequests(input: String, text: String?, send: Bool) throws {
    #expect(try MessageRequest.parse(input) == MessageRequest(text: text, send: send))
}

@Test func preservesExactQuotedMessage() throws {
    let literal = "  👩🏽‍🚀 e\u{301} — ChatGPT?  \n"
    let result = try MessageRequest.parse("In ChatGPT, type “\(literal)” and send it.")
    #expect(result?.text?.utf16.elementsEqual(literal.utf16) == true)
    #expect(result?.send == true)
}

@Test(arguments: [
    "What is ChatGPT?",
    "Can I send a message in ChatGPT?",
    "Tell me how to use Projects in ChatGPT",
    "Open ChatGPT",
    "In ChatGPT, open Settings",
    "Open ChatGPT and click Settings",
    "Type “Send a message in ChatGPT”",
    "Type “Hello” into Notes",
    "Send an email to Mail saying ChatGPT is useful",
])
func leavesUnrelatedCommandsAlone(input: String) throws {
    #expect(try MessageRequest.parse(input) == nil)
}

@Test(arguments: [
    "Do not send Hello in ChatGPT",
    "In ChatGPT, if I'm ready, send Hello",
    "If I approve, ask ChatGPT to say hello",
    "In ChatGPT, send Hello only after I confirm",
    "In ChatGPT, send Hello if I say yes",
    "In ChatGPT, type “Hello” and send it if I agree",
    "In ChatGPT, type “Hello” and send it, then open Mail",
    "In ChatGPT, send Hello, but don't send it yet",
    "In ChatGPT, send it",
    "In ChatGPT, send this",
    "In ChatGPT, send the clipboard",
    "Send the current draft to ChatGPT",
    "Type Hello into Notes in ChatGPT",
    "In ChatGPT, type into Notes: Hello",
    "Type Hello in ChatGPT and then send it",
    "In ChatGPT, type “Hello",
])
func rejectsAmbiguousChatGPTActions(input: String) {
    #expect(throws: Guidance.self) { try MessageRequest.parse(input) }
}
