import Foundation

/// A transfer has one source, one extent and at most one new document.
/// Resolve them before splitting coordinated clauses (“take … and put …”).
/// A model and the native parser must agree on all three, not only the verb.
struct TextTransfer {
    let scope: TextReference
    let source: String?
    let destination: String?

    private static let editors = ["TextEdit", "Text Edit", "Notes", "Pages", "Microsoft Word", "Word"]
    private static let extent = try! NSRegularExpression(
        pattern: #"(?i)\b(?:all|everything|every|entire|whole|full|complete|selected|selection|highlighted)\b"#
    )

    /// Quoted text is data; unrecognized qualifiers must remain part of
    /// the subject so a plural, named or filtered source cannot match.
    init?(_ input: String) {
        guard Self.extent.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil,
              Commands.instructionText(input) == input else { return nil }
        var text = input
        let wholeOnly = text.lastIndex(of: ",").map { index in
            guard TextReference.clarifiesWholeCopy(String(text[text.index(after: index)...])) else { return false }
            text = String(text[..<index])
            return true
        } ?? false
        var task = text.words
        let preservation = ["without changing the original", "without changing the source"]
        for qualifier in preservation {
            if let rest = task.after(qualifier) ?? task.before(qualifier) { task = rest; break }
        }
        task = task.before("leaving the source alone", "leaving the original intact", "use copy and paste") ?? task
        guard !Commands.constrained(task) else { return nil }
        var app: String?
        for name in Self.editors + ["Finder"] {
            if let rest = task.after("in " + name.lowercased()) { task = rest; app = name; break }
        }
        let (operation, target) = Self.endpoints(task)
        let clipboard = operation.before("to the clipboard", "to my clipboard", "on the clipboard", "on my clipboard")
        guard clipboard == nil || target == nil else { return nil }
        let action = clipboard ?? operation
        // “Send a copy” is a local transfer only with a fully resolved
        // new-document endpoint, never a recipient or an existing file.
        let localCopy = target == nil ? nil : action.after("send a copy of", "move a copy of")
        let direct = localCopy ?? action.after("copy", "take", "grab", "put", "paste", "transfer",
                                  "select", "highlight", "i want", "i d like", "i need")
        var body = direct ?? action
        let bridge = #" (?:(?:and |and then |then )?(?:put|drop|transfer|paste|copy)(?: it| them| a copy| that selection| the selection)?|copied)$"#
        let link = body.range(of: bridge, options: .regularExpression)
        if let link { body = String(body[..<link.lowerBound]) }
        if target != nil { body = body.before("over") ?? body }
        if target == nil && clipboard == nil && link == nil && action.after("copy", "grab", "take") == nil { return nil }
        body = body.after("a copy of") ?? body
        body = body.before("by selecting all of its text first", "by selecting all first") ?? body
        if let context = body.before("copy it", "copy that selected text", "copy the selection") {
            body = context.after("i m keeping", "i have", "i ve made") ?? context
        } else if direct == nil && link == nil { return nil }
        if let rest = body.after("the bit", "the text", "the passage", "the part"),
           let selected = rest.before("is already selected", "is selected"), ["i need", "i want", "to copy"].contains(selected) {
            body = "the selection"
        }
        guard let (extent, named) = Self.subject(body), !wholeOnly || extent == .all else { return nil }
        if let app, let named, App.lookupKey(app) != App.lookupKey(named) { return nil }
        scope = extent
        source = named ?? app
        destination = target
    }

    private static func endpoints(_ task: String) -> (String, String?) {
        func editor(_ spec: String) -> String? {
            let target = spec.replacingOccurrences(of: " over in ", with: " in ")
            guard let name = Commands.blankDocument(target)?.app else { return nil }
            return editors.first { App.lookupKey($0) == App.lookupKey(name) }
        }
        if let body = task.after("make", "create", "start", "open", "give me", "i want", "i d like", "i need", "in", "into"),
           let split = body.range(of: #" (?:containing|that contains|with|and (?:bring|carry) over|paste|put|copy) "#,
                                  options: .regularExpression), let app = editor(String(body[..<split.lowerBound])) {
            return ("copy " + body[split.upperBound...], app)
        }
        // Match a complete destination, including a trailing “in TextEdit”.
        var end = task.endIndex
        if let trailing = task.range(of: " in ", options: .backwards), App.editor(named: String(task[trailing.upperBound...])) {
            end = trailing.lowerBound
        }
        for separator in [" into ", " to ", " in "] {
            if let split = task.range(of: separator, options: .backwards, range: task.startIndex..<end),
               let app = editor(String(task[split.upperBound...])) { return (String(task[..<split.lowerBound]), app) }
        }
        return (task, nil)
    }

    private static func subject(_ body: String) -> (TextReference, String?)? {
        if body == "all" { return (.all, nil) }
        if let extent = TextReference(body) { return (extent, nil) }
        for name in editors {
            let app = name.lowercased()
            if let rest = body.before("in " + app, "from " + app), let extent = TextReference(rest) { return (extent, name) }
            if let match = body.range(of: " " + app + " "), ["document", "file", "note", "window"].contains(body[match.upperBound...]) {
                let noun = body[match.upperBound...]
                let scope = String(body[..<match.lowerBound]) + " " + (noun == "window" ? "document" : String(noun))
                if let extent = TextReference(scope) { return (extent, name) }
            }
        }
        return nil
    }

    func commands(active: String = "") -> [Command] {
        var steps = [Command]()
        if let source, App.lookupKey(source) != App.lookupKey(active) { steps.append(.open(source)) }
        steps += scope.copy
        if let destination {
            if App.lookupKey(source ?? active) != App.lookupKey(destination) { steps.append(.open(destination)) }
            steps += [.key(.new), .key(.paste)]
        }
        return steps
    }
}
