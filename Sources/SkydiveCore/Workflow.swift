import Foundation

/// The language model can classify an entire task, but cannot invent a
/// sequence of actions. Only these bounded workflows expand to commands.
package struct Workflow: Codable, Sendable {
    package enum Kind: String, CaseIterable, Codable, Sendable {
        case unsupported
        case write = "write explicit text in new document"
        case copyAll = "copy all text from named app to new document"
        case copySelection = "copy selected text from app to new document"
        case webSearch = "new browser tab with search"
        case webPage = "new browser tab with URL"
        case find = "find explicit text in document"
        case selectCopy = "select all and copy"
        case duplicate = "duplicate selected file"
    }
    package let intent: Kind
    let source: String
    let destination: String
    let payload: String

    package init(intent: Kind, source: String, destination: String, payload: String) {
        self.intent = intent
        self.source = source
        self.destination = destination
        self.payload = payload
    }

    /// Don't wake a language model for a request that cannot pass any
    /// workflow's validation. Quoted text is content, not evidence of intent.
    package static func candidates(for request: String) -> [Kind] {
        guard let text = Commands.instructionText(request), !Commands.constrained(text),
              !Commands.isQuestion(request) else { return [] }
        let task = Commands.body(request)
        return candidates(in: " " + text.words + " ").filter { kind in
            switch kind {
            case .copyAll, .copySelection, .selectCopy: TextTransfer(task) != nil
            case .duplicate: Commands.duplication(task) != nil
            default: true
            }
        }
    }

    private static func candidates(in words: String) -> [Kind] {
        func has(_ terms: String...) -> Bool { terms.contains { words.contains(" " + $0 + " ") } }
        let all = has("all", "entire", "everything", "whole", "full", "complete")
        let selected = has("selected", "selection", "highlighted")
        // All writable destinations represent exactly one new document.
        // Never shrink a collection, a transformation or a second task to
        // whichever part the classifier happens to understand.
        guard !has("documents", "files", "windows", "tabs", "each", "both", "whichever",
                   "replace", "rename", "remove", "delete", "export", "omit", "move", "send", "share") else { return [] }
        var kinds = [Kind]()
        if has("note", "document", "file") && has("new", "blank", "fresh", "another", "make", "create", "start", "compose") {
            if has("make", "create", "put", "write", "start", "compose", "type", "enter", "add") { kinds.append(.write) }
            if has("copy", "copied", "transfer", "paste"), all != selected { kinds.append(all ? .copyAll : .copySelection) }
        } else if all, has("copy", "clipboard"), !has("only", "just", "paste", "into") {
            kinds.append(.selectCopy)
        }
        if has("tab"), has("new", "blank", "fresh", "another") {
            if has("search", "look up", "google", "find") { kinds.append(.webSearch) }
            if has("open", "visit", "go to", "navigate") { kinds.append(.webPage) }
        }
        if has("find", "search", "locate"), has("page", "document", "file", "word", "phrase") { kinds.append(.find) }
        if has("duplicate", "clone"), selected, !has("then", "and") { kinds.append(.duplicate) }
        return kinds
    }

    /// The model can fill slots, not authorize intent. Check scope, app names,
    /// and the complete literal independently against the user's instruction.
    package func commands(for request: String, active: String) -> [Command] {
        guard let visible = Commands.instructionText(request), !Commands.constrained(visible),
              !Commands.isQuestion(request) else { return [] }
        var instruction = request
        if !payload.isEmpty, let range = request.range(of: payload, options: .backwards) {
            instruction.replaceSubrange(range, with: " ")
        }
        guard let cues = Commands.instructionText(instruction) else { return [] }
        let words = " " + cues.words + " "
        // Recheck after removing even an unquoted model-selected payload.
        guard Self.candidates(in: words).contains(intent) else { return [] }
        func has(_ terms: String...) -> Bool { terms.contains { words.contains(" " + $0 + " ") } }
        func named(_ app: String) -> Bool { has(app.words) || app == "TextEdit" && has("text edit") }
        func current(_ name: String) -> Bool { App.nameKey(name) == App.nameKey(active) }
        func start(_ app: String) -> [Command] { current(app) ? [] : [.open(app)] }
        let editors = ["Notes", "TextEdit", "Pages"]
        func editor(_ name: String) -> String? {
            editors.first { App.nameKey($0) == App.lookupKey(name) &&
                (named($0) || current($0) || $0 == "Notes" && has("note")) }
        }
        func browser() -> String? {
            let browsers = ["Ardia", "Safari", "Firefox", "Edge", "Brave", "Chrome"]
            let matches = browsers.filter(named)
            guard matches.count <= 1 else { return nil }
            let requested = matches.first ?? "Ardia"
            guard App.lookupKey(requested) == App.lookupKey(destination) else { return nil }
            return requested == "Chrome" ? "Ardia" : requested
        }

        let here = source.isEmpty || current(source)
        switch intent {
        case .write:
            guard here, literal(in: request), let app = editor(destination),
                  !editors.contains(where: { $0 != app && named($0) }) else { return [] }
            return start(app) + [.key(.new), .type(payload, field: nil)]
        case .copyAll, .copySelection, .selectCopy:
            guard payload.isEmpty, let copy = TextTransfer(Commands.body(request)),
                  copy.scope == (intent == .copySelection ? .selection : .all),
                  App.lookupKey(copy.source ?? active) == App.lookupKey(source.isEmpty ? active : source) else { return [] }
            if intent == .selectCopy {
                guard destination.isEmpty, copy.destination == nil, here else { return [] }
            } else {
                guard let target = copy.destination, App.lookupKey(target) == App.lookupKey(destination),
                      App.editor(named: copy.source ?? active) else { return [] }
            }
            return copy.commands(active: active)
        case .webSearch:
            guard here, literal(in: request), let app = browser() else { return [] }
            return start(app) + [.key(.newTab), .search(payload, web: true)]
        case .webPage:
            guard here, literal(in: request), let app = browser(),
                  Planner.webURL(payload) != nil else { return [] }
            return start(app) + [.key(.newTab), .key(.address), .type(payload, field: nil), .key(.enter)]
        case .find:
            guard !has("web", "online", "tab"), literal(in: request), here, destination.isEmpty || current(destination) else { return [] }
            return [.findText(payload)]
        case .duplicate:
            guard current("Finder"), here, destination.isEmpty, payload.isEmpty else { return [] }
            return Commands.duplication(Commands.body(request)) == nil ? [] : [.key(.duplicate)]
        case .unsupported: return []
        }
    }

    private func literal(in request: String) -> Bool {
        guard !payload.trimmed.isEmpty, let range = request.range(of: payload, options: .backwards) else { return false }
        let before = String(request[..<range.lowerBound])
        let after = String(request[range.upperBound...])
        let prefix = " " + before.words
        let suffix = after.words
        let leads = ["says", "saying", "reads", "containing", "with", "text", "contents", "write", "put", "type",
                     "enter", "add", "for", "look up", "find", "word", "words", "phrase", "visit", "open", "go to", "navigate to",
                     "exactly", "line", "sentence", "heading", "at"]
        let tails = ["in", "into", "within", "on", "online", "as its contents", "as the contents", "please"]
        guard leads.contains(where: { prefix.hasSuffix(" " + $0) }),
              suffix.isEmpty || tails.contains(where: { suffix == $0 || suffix.hasPrefix($0 + " ") }),
              !["and", "then", "also", "plus", "or"].contains(where: { (" " + suffix + " ").contains(" " + $0 + " ") })
        else { return false }
        if let first = before.last, let last = after.first,
           ["\"\"", "''", "“”", "‘’"].contains(String([first, last])) {
            let outside = String(before.dropLast()) + " " + after.dropFirst()
            return Commands.instructionText(outside) == outside
        }
        // Do not accept a model selecting just the middle of an unquoted
        // phrase, or mistaking “my shopping list” for supplied contents.
        guard before.last?.isWhitespace == true, after.first?.isLetter != true, after.first?.isNumber != true else { return false }
        return intent == .write ? !TextReference.needsSource(payload, creating: true)
            : !TextReference.indirectQuery(payload, inDocument: intent == .find)
    }
}
