import Foundation

/// Deliberately smaller than Command: no free-form goals, UI observations,
/// pointer/field IDs, pasteboard contents, guesses or implicit approvals.
package struct RoutineStep: Codable, Equatable, Sendable {
    enum Operation: Codable, Equatable, Sendable {
        case open, folder(FinderFolder), visit(String), newTab, document, write(String)
        case webSearch(String), find(String), scroll(Direction), menu(String, String)
    }

    package let app: AppBinding
    let operation: Operation

    var commands: [Command] {
        switch operation {
        case .open: [.open(app.name)]
        case .folder(let folder): [.folder(folder)]
        case .visit(let url): [.open(url, applicationOnly: false)]
        case .newTab: [.key(.newTab)]
        case .document: [.key(.new)]
        case .write(let value): [.type(value, field: nil)]
        case .webSearch(let value): [.key(.address), .type(value, field: nil), .key(.enter)]
        case .find(let value): [.key(.find), .type(value, field: nil)]
        case .scroll(let direction): [.scroll(direction)]
        case .menu(let name, let item): [.menu(name, item: item)]
        }
    }

    package var description: String {
        switch operation {
        case .open: return "Open \(app.name)"
        case .folder(let folder): return "Open \(folder.rawValue) in Finder"
        case .visit(let url): return "In \(app.name), open “\(url)”"
        case .webSearch(let value): return "In \(app.name), search the web for “\(value)”"
        case .find(let value): return "In \(app.name), find “\(value)”"
        case .write(let value): return "In \(app.name), type “\(value)”"
        case .newTab: return "In \(app.name), open a new tab"
        case .document: return "In \(app.name), create a new " + (app.bundle == "com.apple.Notes" ? "note" : "document")
        case .scroll(let direction): return "In \(app.name), scroll \(direction.rawValue)"
        case .menu(let menu, let command): return "In \(app.name), choose \(menu) → \(command)"
        }
    }

    fileprivate func valid(after previous: Self?) -> Bool {
        let target = App(app.name, bundle: app.bundle)
        if let previous, previous.app != app {
            switch operation {
            case .open, .folder, .visit: break
            default: return false
            }
        }
        switch operation {
        case .open: return true
        case .folder: return app.bundle == "com.apple.finder"
        case .document: return target.isEditor
        case .newTab: return target.isBrowser
        case .webSearch(let value): return target.isBrowser && Routine.safe(value) && !value.contains(":") && Planner.webURL(value) == nil
        case .visit(let value):
            guard target.isBrowser, let url = Planner.webURL(value), url.canBookmark,
                  url.query == nil, url.fragment == nil, url.scheme == "https", value == url.absoluteString,
                  let path = url.path.removingPercentEncoding, !path.contains("%") else { return false }
            return path.isEmpty || Routine.safe(path)
        case .write(let value): return previous?.operation == .document && target.isEditor && Routine.safe(value)
        case .find(let value): return Routine.safe(value)
        case .menu(let name, let item):
            return name.words != "this" && Routine.safe(name) && Routine.safe(item) &&
                !Safety.requiresEvidence(item) && !Safety.permissionSettings(target, item)
        case .scroll: return true
        }
    }
}

package struct Routine: Codable, Equatable, Sendable {
    package let name: String
    package let steps: [RoutineStep]
    package var key: String { Self.key(name) }
    static func key(_ title: String) -> String {
        let value = App.nameKey(title)
        return value.before("routine") ?? value
    }
    package var apps: [AppBinding] {
        steps.reduce(into: []) { if !$0.contains($1.app) { $0.append($1.app) } }
    }

    init(_ name: String, steps: [RoutineStep]) throws {
        self.name = try Self.validateName(name)
        guard Self.valid(steps) else { throw Self.unsupported }
        self.steps = steps
    }

    private enum CodingKeys: String, CodingKey { case name, steps }
    package init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(data.decode(String.self, forKey: .name), steps: data.decode([RoutineStep].self, forKey: .steps))
    }

    static func valid(_ steps: [RoutineStep]) -> Bool {
        (1...12).contains(steps.count) && steps.flatMap(\.commands).count <= 20 &&
            steps.indices.allSatisfy { steps[$0].valid(after: $0 == 0 ? nil : steps[$0 - 1]) }
    }

    static let unsupported = Guidance("Only a complete, verified sequence of supported steps can be saved.")
    static let unavailable = Guidance("A routine app is missing or has changed. Check the routine in Saved.")
    static let conflict = Guidance("That name is already used by an app or a saved item. Choose another name.")

    package static func validateName(_ input: String) throws -> String {
        let parts = input.split(separator: " ")
        let name = parts.joined(separator: " ")
        let key = App.nameKey(name)
        guard (1...6).contains(parts.count), (2...35).contains(name.count), name.utf8.count <= 140,
              name.contains(where: \.isLetter), safe(name),
              name.allSatisfy({ $0.isLetter || $0.isNumber || " -'’".contains($0) }),
              !key.hasPrefix("my "), App.lookupKey(key) == key,
              !["this", "that", "it", "my", "the", "routine", "again", "cancel", "stop", "all", "last", "run", "start"].contains(Self.key(key)),
              Set(key.words.split(separator: " ")).isDisjoint(with: ["then", "remember", "save", "delete", "instead"]),
              !Commands.constrained(name), let parsed = try? Commands.parse(name),
              parsed.count == 1, case .goal = parsed[0] else {
            throw Guidance("Use a short routine name, not a command or private information.")
        }
        return name
    }

    /// Only literal, bounded text the user will see verbatim on the save
    /// card. Keep credentials, contact details and opaque identifiers out.
    static func safe(_ text: String) -> Bool {
        guard (1...240).contains(text.utf8.count), !text.trimmed.isEmpty, !Safety.sensitiveLabel(text),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl }),
              !text.contains("@"), !text.contains("://"), !text.contains("www."),
              Set(text.words.split(separator: " ")).isDisjoint(with: [
                "secret", "secrets", "passwords", "password", "pin", "passphrase", "passcode", "otp", "token",
                "credential", "credentials", "bearer", "cvv", "ssn", "keychain", "authentication", "recovery"
              ]), text.filter(\.isNumber).count < 6 else { return false }
        return text.split(whereSeparator: \.isWhitespace).allSatisfy { token in
            token.utf8.count <= 36 && !(token.utf8.count >= 16 && token.contains(where: \.isNumber) &&
                token.contains(where: \.isLetter))
        }
    }
}

package struct RoutineDraft: Sendable {
    package let name: String
    package let steps: [RoutineStep]
    let expires: ContinuousClock.Instant
}

enum RoutineRequest: Equatable {
    case save(String, stepCount: Int? = nil), run(String), invalid

    private static let article = #"(?:a|an|the|my)"#
    private static let routine = #"(?:\#(article) )?(?:new |saved )?routine"#
    private static let label = #"(?:called|named|titled|under|i can call)"#
    private static let name = #"(?<title>.+?)"#
    private static let party = #"(?:we|you)"#
    private static let completed = #"(?:did|ran|finished|completed|worked on|tried)"#
    private static let recent = #"(?:last|most recent)"#
    private static let numbers = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
    private static let count = "(?:[1-9]|1[0-2]|" + numbers.joined(separator: "|") + ")"
    private static let units = #"(?:(?:\#(count) )?(?:steps?|actions?)|sequence|thing|task)"#
    private static let source = #"(?<source>this|that|(?:this|that|these|those) (?:\#(recent) )?\#(units)(?: \#(party) just \#(completed))?|the (?:\#(recent) \#(units)(?: \#(party) (?:just )?\#(completed))?|\#(units) \#(party) just \#(completed))|what \#(party) just \#(completed))"#
    private static let countMatch = pattern(#"\w+ (?:\#(recent) )?(?:(?<count>\#(count)) (?:steps?|actions?)|(?<single>step|action|thing))(?: .+)?"#)
    private static let saveVerb = #"(?:save|remember|store|keep|turn|make|put|file)"#
    private static let saveLink = #"(?:as|into|in)"#
    private static let separator = #"(?:[,.:?!] +| +)"#
    private static let naming = #"(?:name (?:the routine|it)|call it)"#
    private static let savePatterns = [
        pattern(#"\#(saveVerb) \#(source)(?: together)? \#(saveLink) \#(routine)(?: \#(label)|,)? \#(name)"#),
        pattern(#"\#(saveVerb) \#(source) under (?:\#(routine) name \#(name)|(?<alias>.+?) as \#(routine))"#),
        pattern(#"add \#(source) to (?:my |the )?(?:saved )?routines as \#(name)"#),
        pattern(#"make \#(routine) \#(label) \#(name) (?:out of|from|using) \#(source)"#),
        pattern(#"\#(saveVerb) \#(source)(?: \#(saveLink))? \#(routine)(?: for (?:next time|later))?(?: and |\#(separator))\#(naming) \#(name)"#),
        pattern(#"keep \#(source) so (?:i|we) can (?:run|use) it again[.?!] +\#(naming) \#(name)"#),
        pattern(#"(?:reuse|repeat) \#(source)(?: later| again)?[.?!] +\#(saveVerb) (?:it|them) \#(saveLink) \#(routine) \#(label) \#(name)"#),
        pattern(#"\#(saveVerb) \#(source) as my \#(name) routine"#)
    ]
    private static let directSave = pattern(#"(?<verb>save|remember) (?:this|that|this routine|these steps|those steps) as(?: (?<title>.+))?"#)
    private static let unnamedSave = pattern(#"save (?:(?:this |that )?routine|these steps|(?:\#(source) )?as \#(routine))"#)

    private static let runVerb = #"(?:run|start|launch|kick off)"#
    private static let saved = #"(?:(?:my|the) )?(?:saved |usual )?routine"#
    private static let named = #"(?:called|named|titled|i saved as)"#
    private static let whenReady = #"(?: (?:now|when you['’]re ready))?"#
    private static let runPatterns = [
        pattern(#"\#(runVerb) \#(saved)(?: \#(named)|,)? \#(name)\#(whenReady)"#),
        pattern(#"\#(runVerb) (?:(?:the|my) )?(?:saved )?\#(name) routine\#(whenReady)(?: for me)?"#),
        pattern(#"\#(runVerb) \#(name)(?: for me)?, \#(saved)(?: i saved)?\#(whenReady)"#),
        pattern(#"\#(runVerb) \#(name) from (?:my|the) saved routines"#),
        pattern(#"\#(name) is \#(saved) i['’]d like (?:you )?to \#(runVerb)"#),
        pattern(#"(?:it['’]s )?time for \#(name)[.?!] +\#(runVerb) that routine"#),
        pattern(#"get (?:(?:the|my) )?\#(name) routine going"#)
    ]
    private static let bareRun = pattern(#"run(?: (?:(?:my|the) )?\#(name)(?: for me)?)?"#)
    private static let unfinished = pattern(#"\#(saveVerb) \#(source) \#(saveLink) \#(routine) \#(label)|\#(runVerb) \#(saved)(?: \#(named)| for me|\#(whenReady))|(?:replace|overwrite) .*\broutine\b.*"#)
    private static let politeEnd = pattern(#"(?<body>.+?)(?:, (?:please|thanks|thank you)| please)?[.?!]?"#)
    private static let saveAsFile = pattern(#"(?:a|an|the|to) .+|(?:pdf|docx?|rtf|txt|xlsx?|csv|pptx?|png|jpe?g|html?)(?: (?:in|to) .+)?|.*[./\\~].*"#)
    private static let continuation = pattern(#".+ (?:then|(?:and|or) (?:please )?(?:\#(saveVerb)|\#(runVerb)|delete|replace|overwrite)) .+"#)

    init?(_ text: String) {
        guard text.utf8.count <= 512 else { return nil }
        let original = text.trimmed
        let natural = original.after("could we", "can we", "i'd like you to", "i’d like you to", "it's time to",
                                     "it’s time to", "go ahead and", "i'm ready to", "i’m ready to") ?? Commands.body(original)
        let body = Self.politeEnd.captures(natural, "body")?.first ?? natural
        if body.range(of: " routine", options: .caseInsensitive) != nil {
            if Self.unfinished.captures(body) != nil { self = .invalid; return }
            for pattern in Self.savePatterns {
                guard let values = pattern.captures(body, "title", "alias", "source") else { continue }
                self = Self.title(values[0].isEmpty ? values[1] : values[0]).map {
                    .save($0, stepCount: Self.stepCount(values[2]))
                } ?? .invalid
                return
            }
            for pattern in Self.runPatterns {
                guard let title = pattern.captures(body, "title")?.first else { continue }
                self = Self.title(title).map(Self.run) ?? .invalid
                return
            }
        }
        if let source = Self.unnamedSave.captures(body, "source")?.first {
            self = .save("", stepCount: Self.stepCount(source))
        } else if let values = Self.directSave.captures(body, "verb", "title") {
            let verb = values[0], raw = values[1]
            // The legacy short form is deictic; leave ordinary Save As
            // requests with a format or artifact to the general command path.
            if verb.lowercased() == "save", Self.saveAsFile.captures(raw.unquoted) != nil { return nil }
            let title = raw.after("my") ?? raw
            self = Self.title(title).map { .save($0) } ?? .invalid
        } else if let title = Self.bareRun.captures(body, "title")?.first {
            self = Self.title(title).map(Self.run) ?? .invalid
        } else { return nil }
    }

    private static func stepCount(_ source: String) -> Int? {
        guard let values = countMatch.captures(source, "count", "single") else { return nil }
        let count = values[0], single = values[1]
        if !single.isEmpty { return 1 }
        return Int(count) ?? numbers.firstIndex(of: count.lowercased()).map { $0 + 1 }
    }

    private static func title(_ raw: String) -> String? {
        guard let first = raw.first, let visible = Commands.instructionText(raw) else { return nil }
        if "\"'“‘".contains(first) {
            let literal = raw.unquoted
            return literal != raw && !literal.trimmed.isEmpty && visible.allSatisfy { $0 == "_" } ? literal : nil
        }
        guard !Commands.constrained(visible), continuation.captures(visible) == nil else { return nil }
        return raw
    }

    private static func pattern(_ source: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "\\A(?:\(source))\\z", options: [.caseInsensitive])
    }
}

private extension NSRegularExpression {
    func captures(_ text: String, _ names: String...) -> [String]? {
        guard let match = firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return names.map { Range(match.range(withName: $0), in: text).map { String(text[$0]) } ?? "" }
    }
}

/// Collect only observed, verified actions. The draft is discarded as a
/// whole on any unsupported step; it is never a shortened replay.
struct RoutineTrace {
    private enum Pending {
        case find(AppBinding), address(AppBinding), submit(AppBinding, String)
    }
    private var partial: Pending?
    private var steps: [RoutineStep] = []
    var completed: [RoutineStep]? {
        guard partial == nil, Routine.valid(steps) else { return nil }
        return steps
    }

    mutating func activeApp(on screen: Screen) -> Bool {
        guard partial == nil, !screen.containsSecrets, let binding = try? AppBinding(screen.app) else { return false }
        steps.append(RoutineStep(app: binding, operation: .open))
        return true
    }

    mutating func append(_ command: Command, verified proposal: Proposal) -> Bool {
        guard let app = try? AppBinding(proposal.app), !proposal.screen.containsSecrets else { return false }
        let op: RoutineStep.Operation
        switch (partial, command, proposal.action) {
        case (nil, .open, .launch): op = .open
        case (nil, .folder(let folder), .folder): op = .folder(folder)
        case (nil, .open, .visit(let url, _)): op = .visit(url.absoluteString)
        case (nil, .key(.newTab), .key(.newTab)): op = .newTab
        case (nil, .key(.new), .key(.new)): op = .document
        case (nil, .key(.address), .key(.address)): partial = .address(app); return true
        case (nil, .key(.find), .key(.find)): partial = .find(app); return true
        case (.find(app), .type(let text, nil), .type(_, _, false)): op = .find(text)
        case (.address(app), .type(let text, nil), .type(_, _, false)):
            guard Routine.safe(text), Planner.webURL(text) == nil else { return false }
            partial = .submit(app, text)
            return true
        case (.submit(app, let text), .key(.enter), .key(.enter)): op = .webSearch(text)
        case (nil, .type(let text, nil), .type(_, _, false)): op = .write(text)
        case (nil, .scroll(let direction), .scroll): op = .scroll(direction)
        case (nil, .menu(let name, let item?), .click(let target, .single)) where target.source == .menu:
            op = .menu(name, item)
        default: return false
        }
        partial = nil
        let step = RoutineStep(app: app, operation: op)
        guard step.valid(after: steps.last) else { return false }
        steps.append(step)
        return true
    }
}
