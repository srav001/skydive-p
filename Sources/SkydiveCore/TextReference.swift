import Foundation

/// A description of existing text is not a dictation payload. Recognize
/// references to this document only; a named or external source needs its
/// own validated workflow. Quotes always denote user-supplied content.
enum TextReference {
    case selection, all

    init?(_ phrase: String) {
        guard phrase == phrase.unquoted else { return nil }
        let words = Set(phrase.words.split(separator: " "))
        let selected = !words.isDisjoint(with: ["selected", "selection", "highlighted"])
        let all = !words.isDisjoint(with: ["all", "entire", "whole", "full", "complete", "everything", "every"])
        guard all != selected, words.isSubset(of: [
            "the", "my", "a", "this", "its", "only", "just", "current", "currently", "same", "of", "from", "in", "as",
            "here", "one", "i", "have", "ve", "what", "s", "is", "text", "passage", "section", "excerpt", "bit", "part",
            "written", "that", "already", "open", "document", "file", "note", "contents", "content",
            "word", "words", "all", "entire", "whole", "full", "complete", "everything", "every", "selected", "selection", "highlighted"
        ]) else { return nil }
        guard !words.isDisjoint(with: ["everything", "selection", "what", "passage", "section", "excerpt", "bit", "part", "word", "words",
                                       "text", "contents", "content", "note", "document", "file"]) else { return nil }
        if all && !words.isDisjoint(with: ["passage", "section", "excerpt", "bit", "part"]) { return nil }
        if !all && !words.isDisjoint(with: ["file", "document", "note"]) &&
           words.isDisjoint(with: ["text", "selection", "passage", "section", "excerpt"]) {
            return nil
        }
        self = all ? .all : .selection
    }

    var copy: [Command] { self == .all ? [.key(.selectAll), .key(.copy)] : [.key(.copy)] }

    /// A named clipboard is already populated. Never run Copy in the source
    /// editor first, and never interpret quoted words as a paste instruction.
    static func isClipboard(_ text: String) -> Bool {
        guard text == text.unquoted else { return false }
        let words = text.words
        let object = words.after("what is on", "what s on", "whatever is on", "whatever s on",
                                 "what is in", "what s in", "whatever is in", "whatever s in",
                                 "the contents of") ?? words
        return ["my clipboard", "the clipboard", "the clipboard contents", "my clipboard contents"].contains(object)
    }

    /// A clarification about the current selection can reinforce an
    /// explicit whole-document copy, but never expand a smaller selection.
    static func clarifiesWholeCopy(_ phrase: String) -> Bool {
        guard let focus = phrase.words.after("not just", "not only", "including") else { return false }
        let terms = Set(focus.split(separator: " "))
        return !terms.isDisjoint(with: ["highlighted", "selected", "selection", "unselected"]) && terms.isSubset(of: [
            "the", "my", "current", "currently", "what", "text", "part", "bit", "is", "i", "have", "haven", "t", "not",
            "highlighted", "selected", "selection", "unselected"
        ])
    }

    /// These phrases require information outside the supplied text. If the
    /// user means the words themselves, quoting removes that ambiguity.
    static func needsSource(_ text: String, creating: Bool = false) -> Bool {
        if text != text.unquoted { return false }
        let normalized = text.words
        let words = " " + normalized + " "
        if creating {
            // Modifiers do not turn an assignment or an unresolved
            // reference into supplied words (“write me a …”, “put just the …”).
            let tokens = normalized.split(separator: " ")
            let subject = tokens.drop(while: { ["just", "only", "exactly", "simply"].contains($0) })
            // An unspecified collection is not literal text, regardless
            // of the noun. Concrete selections were resolved beforehand.
            if let first = subject.first, ["me", "us", "a", "an", "some", "the", "my", "that", "this", "these", "those", "our",
                "every", "all", "any", "each", "both", "either", "everything", "anything", "whatever", "whichever", "entire",
                "complete", "whole"].contains(first) { return true }
            if tokens.contains(where: { ["selected", "selection", "highlighted", "clipboard"].contains($0) }) { return true }
            if [" from this ", " from that ", " from the ", " based on ", " extracted from ", " pulled from ",
                " found in ", " mentioned in ", " listed in ", " shown in ", " contained in "].contains(where: words.contains) {
                return true
            }
        }
        if ["it", "them", "this", "that", "the same", "that one", "this one"].contains(normalized) { return true }
        return [" i meant ", " i m thinking ", " text from ", " words from ", " contents of ", " from my ",
                " i was using ", " i highlighted ", " i selected "].contains(where: words.contains) ||
            [" the current ", " the latest ", " the most recent ", " whatever ", " what i ", " what they ",
             " what he ", " what she ", " what we ", " what you ",
             " the selected ", " the highlighted ", " my selection ", " today s actual "].contains(where: words.hasPrefix)
    }

    /// A reference to a memory, private collection or semantic match
    /// isn't a literal query. Quoting lets users search those words too.
    static func indirectQuery(_ query: String, inDocument: Bool) -> Bool {
        guard query == query.unquoted else { return false }
        let words = query.words
        if needsSource(query) || words.after("that", "those", "this", "these", "my", "our", "whichever") != nil { return true }
        let visible = Commands.instructionText(query) ?? query
        // Separate analysis requests using the planner's question grammar.
        // Action words in an unquoted payload still never become actions.
        let joins = Commands.separators(in: visible)
        for (i, join) in joins.enumerated() {
            let end = i + 1 < joins.count ? joins[i + 1].lowerBound : visible.endIndex
            let rest = String(visible[join.upperBound..<end]).trimmed
            let task = Commands.body(rest.after("also", "then") ?? rest)
            if Commands.isQuestion(task) || task.after("tell us", "show me", "show us", "give me", "give us",
                "send me", "send us", "email me", "email us", "let me know", "let us know", "compare", "report",
                "calculate", "identify") != nil { return true }
        }
        return inDocument && words.after("the next", "the previous", "the first", "the last", "every", "any",
                                         "anything", "something", "everything", "the part", "the passage") != nil
    }

    /// A colon or opening quote is an explicit boundary. Strip only the
    /// content introducer; keep the original spelling, quotes and newlines.
    static func suppliedText(_ text: String) -> String? {
        if let content = text.after("this as its contents:", "this as the text:", "the following:") { return content }
        // Spoken dictation often has no colon or quotes. Require a content
        // noun, not just “with”, and never turn a source into a literal.
        if let words = text.after("the words", "the word", "the phrase", "the sentence", "the exact words"),
           words.after("from", "in", "that", "i selected", "i copied", "i highlighted") == nil, !needsSource(words) {
            return words
        }
        guard let marker = text.range(of: #"(?i)^(?:(?:(?:exactly|only|just|the|these|this|exact|following|one|two|three|four|five|\d+)\s+)*(?:words?|phrase|string|sentence|lines?|text|contents?|heading)|exactly)\s*(?::\s*|(?=["“'‘]))"#,
                                      options: .regularExpression) else { return nil }
        return String(text[marker.upperBound...]).trimmed
    }

    /// An in-document find has a scope as well as a query. Anchor that
    /// scope at either end so words inside quoted queries remain literal.
    static func findQuery(_ text: String, fieldOpen: Bool) -> (query: String, app: String?)? {
        guard var body = text.after("find", "look for", "search for", "search", "use find", "jump into find", "open find") else { return nil }
        var app: String?
        if let split = body.range(of: " in ", options: [.backwards, .caseInsensitive]) {
            let name = String(body[split.upperBound...])
            if App.editor(named: name) || App.browserNames.contains(App.lookupKey(name)) {
                app = name
                body = String(body[..<split.lowerBound])
            }
        }
        let scope = #"(?:(?:the|this|current|active|open|text)\s+)*(?:webpage|web page|page|file|note|document)(?:\s+(?:i['’]m editing|that is open|i have open))?"#
        let start = "(?i)^(?:(?:in|on|within)\\s+" + scope + #"(?:$|\s+(?:(?:for|with the (?:search )?term)\s+)?)|"# + scope + "\\s+for\\s+)"
        if let prefix = body.range(of: start, options: .regularExpression) {
            return (String(body[prefix.upperBound...]).trimmed, app)
        }
        if let suffix = body.range(of: "(?i)\\s+(?:in|on|within)\\s+" + scope + "$", options: .regularExpression) {
            return (String(body[..<suffix.lowerBound]).trimmed, app)
        }
        // With a quoted needle, Find is explicit even after switching apps.
        // Otherwise “find …” alone may describe an object or a web search.
        if fieldOpen, text.after("find", "look for", "search for") != nil { return (body, app) }
        if text.after("find", "use find") != nil, body != body.unquoted { return (body, app) }
        return nil
    }

    static func requestsFind(before: String, after: String) -> Bool {
        guard let place = before.words.after("where on", "where in", "where within")?.before("does"),
              let location = place.after("this", "the", "the current"),
              ["page", "webpage", "note", "file", "document"].contains(location),
              let instruction = after.words.after("appear use", "occur use", "show up use") else { return false }
        let command = instruction.after("the " + location + " s", "the") ?? instruction
        return ["find", "find feature", "find command"].contains(command)
    }
}
