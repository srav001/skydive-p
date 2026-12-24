import Foundation

extension String {
    package var trimmed: String {
        guard first?.isWhitespace == true || last?.isWhitespace == true else { return self }
        return trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// For comparing labels, not for extracting the text to type.
    package var words: String {
        // Most control captions and English commands need no ICU folding.
        // Keep full Unicode behavior for accents, scripts and typographic text.
        guard utf8.allSatisfy({ $0 < 128 }) else {
            return folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        }
        var result = [UInt8]()
        result.reserveCapacity(utf8.count)
        var boundary = false
        for byte in utf8 {
            let lower = (65...90).contains(byte) ? byte + 32 : byte
            if (97...122).contains(lower) || (48...57).contains(lower) {
                if boundary { result.append(32); boundary = false }
                result.append(lower)
            } else { boundary = !result.isEmpty }
        }
        return String(decoding: result, as: UTF8.self)
    }

    var unquoted: String {
        guard count > 1, let first, let last,
              ["\"\"", "''", "“”", "‘’"].contains(String([first, last])) else { return self }
        return String(dropFirst().dropLast())
    }

    func after(_ prefixes: String...) -> String? {
        let lower = lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) && lower.dropFirst(prefix.count).first == " " {
            let rest = String(dropFirst(prefix.count + 1)).trimmed
            if !rest.isEmpty { return rest }
        }
        return nil
    }

    func before(_ suffixes: String...) -> String? {
        let lower = lowercased()
        for suffix in suffixes where lower.hasSuffix(suffix) && lower.dropLast(suffix.count).last == " " {
            let rest = String(dropLast(suffix.count + 1)).trimmed
            if !rest.isEmpty { return rest }
        }
        return nil
    }
}

package enum Command: Equatable, Sendable {
    package enum ChatTarget: Equatable, Sendable {
        case named, here, focus, replacing(String)
    }
    case open(String, applicationOnly: Bool = true)
    case folder(FinderFolder)
    case interact(String, Click, literal: Bool = false)
    case control(ControlIntent)
    case result(Int)
    case menu(String, item: String?)
    case toggle(String, Bool)
    case type(String, field: String?)
    case message(String?, send: Bool, target: ChatTarget = .named)
    case sendMessage(String)
    case key(Shortcut)
    case scroll(Direction)
    case page(PageNavigation)
    case drag(String, String)
    case search(String, web: Bool = false)
    case query(String)
    case findText(String)
    case ask(String)
    case goal(String)
    /// Only Live Voice can fill this slot. There is no executable prefix.
    case missingMovement(String, read: String)

    /// A terminal question can read a verified view, not the assumed
    /// result of an arbitrary click, edit, web search or model plan.
    var movesView: Bool {
        switch self {
        case .scroll, .key(.back), .key(.forward): true
        case .page(let page):
            switch page.action {
            case .scroll, .key(.back), .key(.forward): true
            default: false
            }
        default: false
        }
    }

    var writesToFocus: Bool {
        switch self {
        case .key(.paste), .type(_, nil): true
        default: false
        }
    }

    var detail: ScreenDetail {
        switch self {
        case .menu(let name, _): name.words == "this" ? .window : .menus
        case .result: .results
        case .key(.bookmark), .key(.back), .key(.forward), .key(.reopenTab): .window
        case .key(.paste): .paste
        case .scroll, .key(.zoomIn), .key(.zoomOut), .key(.findNext), .key(.findPrevious): .navigation
        case .key, .type(_, nil), .open, .folder, .findText, .search: .focus
        case .ask(let question):
            switch WindowFact(question) {
            case .app: .application
            case .title, .focus: .focus
            case .fullScreen: .windowState
            case nil: .window
            }
        case .interact, .control, .toggle, .type, .drag, .query, .goal, .message, .sendMessage, .page, .missingMovement: .window
        }
    }
}

/// Facts already supplied by the focused application need neither a window
/// capture nor a language model. Match full questions, never just keywords.
enum WindowFact {
    case app, title, focus, fullScreen

    init?(_ question: String) {
        let words = question.words
        let query = (words.before("right now", "now") ?? words)
            .replacingOccurrences(of: "application", with: "app")
        let state = query.before("mode") ?? query
        if ["is this window", "is the window", "is the current window", "is the active window", "am i"]
            .contains(where: { state == $0 + " in full screen" || state == $0 + " full screen" }) {
            self = .fullScreen
            return
        }
        switch query {
        case "what app is this", "what app am i in", "what app am i using", "what app am i looking at",
             "which app is this", "which app am i in", "which app am i using", "what is the active app",
             "what s the name of the app i m in", "what is the name of the app i m in",
             "what s the active app", "which app is active", "what app is open": self = .app
        case "what window is this", "what window am i in", "what is the window title", "what s the window title",
             "what is this window called", "what is the title of this window": self = .title
        case "what is focused", "what s focused", "which field is focused", "what field am i in",
             "which control is focused", "what has focus", "what field has keyboard focus": self = .focus
        default: return nil
        }
    }

    func answer(on screen: Screen) -> String {
        switch self {
        case .app: return screen.app.name
        case .title: return screen.window.isEmpty ? "This window has no visible title." : screen.window
        case .focus: return screen.focused?.title ?? "No focused control is visible."
        case .fullScreen:
            guard let full = screen.fullScreen else { return "This window doesn’t report its full-screen state." }
            return full ? "Yes, this window is in full screen." : "No, this window isn’t in full screen."
        }
    }
}

/// Split only at action boundaries. Quoted text, URLs and labels remain literal.
enum Commands {
    private static let join = try! NSRegularExpression(
        pattern: #"(?i)(?<!\s),?\s++(?:and then|then|and)\s++|[;,]\s*+|[.!?]\s++|\n++"#
    )
    private static let duplicateVerb = try! NSRegularExpression(pattern: #"(?i)\b(?:duplicate|copy|clone)\b"#)

    private static let scopedApps = [
        "System Settings", "TextEdit", "Text Edit", "Finder", "Notes", "Pages", "Numbers", "Keynote",
        "Mail", "Calendar", "Reminders", "Ardia", "Safari", "Chrome", "Firefox", "Preview", "Music", "Photos",
        "Messages", "Word", "Microsoft Word", "Excel", "Microsoft Excel", "Calculator", "Maps"
    ]

    // Constraints cannot be discarded as filler or sent to a fuzzy target
    // matcher. Quoted labels and payloads never participate in this decision.
    private static let constraint = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[,;:.!?]\s*+|\b(?:and|then|but|also|please|just|to|you|actually)\s++)(?:not|no|cancel that instruction)\b|\b(?:do\s+not|don['’]?t|never|avoid|without|except|excluding|if|when|until|as long as|as soon as|rather than|instead of|unless|but|provided that)\b"#
    )

    /// Keep UTF-16 offsets aligned with the original. Separators inside a
    /// quote are literal, including curly quotes and contracted English words.
    static func instructionText(_ text: String) -> String? { scan(text)?.visible }

    static func scan(_ text: String) -> (visible: String, first: Range<String.Index>?)? {
        guard text.contains(where: { "\"'“‘".contains($0) }) else { return (text, nil) }
        var projected = ""
        var first: Range<String.Index>?
        var end: Character?
        var start = text.startIndex
        var previous: Character = " "
        for index in text.indices {
            let ch = text[index], next = text.index(after: index)
            if let closing = end {
                let apostrophe = (ch == "'" || ch == "’") && previous.isLetter && next < text.endIndex && text[next].isLetter
                if ch == closing && !apostrophe {
                    if first == nil { first = start..<next }
                    end = nil
                }
                projected += String(repeating: "_", count: ch.utf16.count)
            } else if (previous.isWhitespace || ":,(".contains(previous)) && "\"'“‘".contains(ch) {
                start = index
                end = ch == "“" ? "”" : ch == "‘" ? "’" : ch
                projected += "_"
            } else { projected.append(ch) }
            previous = ch
        }
        return end == nil ? (projected, first) : nil
    }

    static func constrained(_ visible: String) -> Bool {
        constraint.firstMatch(in: visible, range: NSRange(visible.startIndex..., in: visible)) != nil
    }

    /// "Privacy and Security" may be a real label, but a semantic guess for
    /// "Downloads and sort by name" could silently drop half the request.
    static func requiresExactLabel(_ text: String) -> Bool {
        join.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func separators(in visible: String, original: String? = nil) -> [Range<String.Index>] {
        join.matches(in: visible, range: NSRange(visible.startIndex..., in: visible))
            .compactMap { Range($0.range, in: original ?? visible) }
    }

    /// An unbounded phrase can contain a second instruction or what sounds
    /// like a field name. Keep it literal, but never auto-type it on trust.
    static func needsDictationReview(_ text: String) -> Bool {
        if text.range(of: " in the ", options: .caseInsensitive) != nil { return true }
        for match in join.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let suffix = body(String(text[range.upperBound...]).trimmed)
            if !suffix.isEmpty, (try? segment(suffix, after: []).unknown) != true { return true }
        }
        return false
    }

    /// Decide whether to guide before parsing any action. Even an approved
    /// app may never dispatch an instruction embedded in a walkthrough.
    static func guidance(_ input: String) -> String? {
        let request = body(input)
        let label = phrase(request)
        // "Which" and "where" are requests for guidance, even when
        // followed by an instruction that parses independently.
        if let action = label.after("point out where i can", "point out where to", "show me where i can") {
            return action
        }
        if let description = label.after("show me which", "point out which") {
            return "which " + description
        }
        let whereIs = label.after("where is", "where's", "where’s", "where can i find")
        if let name = whereIs, SpokenLabel(name).role != nil || name.before("menu") != nil {
            return "click " + name
        }
        if let target = label.after("show me where to find", "point to", "point me to", "point out") {
            if let quoted = scan(target)?.first, quoted.lowerBound == target.startIndex {
                let remainder = String(target[quoted.upperBound...]).words
                if remainder.hasPrefix("leave it alone") || remainder.hasPrefix("don t click") ||
                    remainder.hasPrefix("do not click") { return "click " + target[quoted] }
            }
            return "click " + target
        }
        if let target = label.after("highlight"), TextTransfer(label) == nil {
            // Highlighting the URL *inside* the address bar means selecting
            // its text, unlike pointing to the bar or a control on a page.
            if PageNavigation(label)?.action == .key(.address) { return nil }
            return "click " + target
        }
        if label.after("walk me through") != nil, ScreenDemand.asksForContent(label) { return nil }
        if let action = request.after("show me how to", "show me where to", "guide me through",
                                      "walk me through how to", "walk me through") { return action }
        if let target = label.after("show me where") { return "click " + (target.before("is") ?? target) }
        if let target = label.after("show me"), target.after("which", "how", "where") == nil {
            // A complete relative navigation request names a destination,
            // not a control with a caption like “the next browser”.
            if PageNavigation(label) != nil { return nil }
            let item = target.before("and leave it alone", "without clicking it", "but don’t click it", "but don't click it") ?? target
            if SpokenLabel(item).role != nil || item.words.contains(" button ") || Safety.requiresEvidence(item) {
                return "click " + item
            }
        }
        return nil
    }

    static func parse(_ input: String, clarifying: Bool = false) throws -> [Command] {
        guard input.utf8.count <= 8_192 else { throw Guidance("Try a shorter request.") }
        var text = body(input.trimmed)
        guard !text.isEmpty else { throw Guidance("Say or type what you’d like to do.") }
        if let literal = exactDictation(text) { return [literal] }
        if let setup = MessageRequest.setup(phrase(text)) { return [.message(nil, send: false, target: setup)] }
        if let message = try MessageRequest.parse(text) { return [.message(message.text, send: message.send)] }
        if let message = try MessageRequest.here(text) { return [.message(message.text, send: message.send, target: .here)] }
        if let page = PageNavigation(phrase(text)) { return [.page(page)] }
        if let launch = SpokenLaunch.phrase(text), let single = try? segment(launch, after: []).commands,
           single.count == 1, case .open = single[0] { text = launch }
        // A complete, typed task is a grammar production, not an attempt to
        // salvage fragments of an instruction rejected by the parser.
        if let intent = ControlIntent.parse(phrase(text)) { return [.control(intent)] }
        if isQuestion(text) {
            // Questions are read-only unless a separate instruction
            // explicitly asks for Find and supplies one quoted term.
            if let span = scan(text)?.first,
               TextReference.requestsFind(before: String(text[..<span.lowerBound]), after: String(text[span.upperBound...])) {
                return [.findText(String(text[span]).unquoted)]
            }
            return [.ask(text)]
        }
        if requiresExactLabel(text) || constrained(text) {
            if let copy = TextTransfer(text) { return copy.commands() }
            if let duplicate = duplication(phrase(text)) { return duplicate }
        }
        if let context = BrowserTab.preserving(phrase(text)) {
            guard let remaining = instructionText(context.body), !constrained(remaining) else {
                throw Guidance("Give the address or search for the new tab.")
            }
            if context.prefix.last == .key(.newTab), let url = Planner.webURL(context.body.unquoted) {
                return context.prefix + [.key(.address), .type(url.absoluteString, field: nil), .key(.enter)]
            }
            let actions = try segment(context.body, after: context.prefix).commands
            let steps = context.prefix + actions
            // Honor the specified scope even if another app is active.
            // A current-tab request cannot silently launch a default browser.
            var operation = steps[...]
            if case .open = operation.first { operation = operation.dropFirst() }
            if context.new, operation.first == .key(.newTab) {
                operation = operation.dropFirst()
                if operation.count == 1, case .search(_, true) = operation.first { return steps }
            }
            if operation.count == 3, operation.first == .key(.address), operation.last == .key(.enter),
               !context.new || steps.contains(.key(.newTab)) { return steps }
            throw Guidance("Give one browser and an address or search for the new tab.")
        }
        var result = [Command]()
        if let use = text.after("use"), let split = use.range(of: " to ", options: .caseInsensitive) {
            let app = String(use[..<split.lowerBound])
            if App.browserNames.contains(App.lookupKey(app)) {
                result.append(.open(app))
                text = String(use[split.upperBound...])
            }
        }
        // "In Notes, type …" and "In the Subject, type …" differ. Only an
        // explicit app context can replace the current application.
        if let scoped = text.after("in", "using") {
            if let app = scopedApps.first(where: { scoped.after($0.lowercased(), $0.lowercased() + ",") != nil }),
               let rest = scoped.after(app.lowercased(), app.lowercased() + ",") {
                result.append(.open(app))
                text = body(rest)
            }
        }
        if let context = text.after("in", "into"), let boundary = context.firstIndex(of: ","),
           let app = blankDocument(String(context[..<boundary]))?.app, App.editor(named: app) {
            let rest = body(String(context[context.index(after: boundary)...]).trimmed)
            if dictation(rest) != nil {
                result += [.open(app), .key(.new)]
                text = rest
            }
        }
        guard let visible = actionSyntax(text) else { throw Guidance("Close the quotation marks around the text or label.") }
        let separators = separators(in: visible, original: text)
        guard separators.count <= 128 else { throw Guidance("Split the request or put the text you want to type in quotes.") }
        guard !constrained(visible) else {
            // “When” can introduce a question, not just a condition. Only
            // allow it in the read-only tail of a complete view change.
            if result.isEmpty, let boundary = separators.first {
                let first = String(text[..<boundary.lowerBound]).trimmed
                let question = body(String(text[boundary.upperBound...]).trimmed)
                if let inquiry = question.after("tell me", "check"),
                   let rest = inquiry.after("when"), !constrained(first), !constrained(rest),
                   let steps = try? segment(first, after: []).commands, steps.count == 1, steps[0].movesView {
                    return steps + [.ask(inquiry)]
                }
            }
            // "Click the button that says Do not delete" contains a label,
            // not a second instruction. Only a full native role+label match
            // is eligible; never ask a model to interpret a negation.
            if result.isEmpty, !requiresExactLabel(visible),
               let name = phrase(text).after("click on", "click", "tap"), SpokenLabel(name).explicit {
                return [.interact(name, .single)]
            }
            throw Guidance("No action taken. Name just the step you want, without conditions or exclusions.")
        }
        // A field and its imperative form one clause, even after another
        // action. Keep both together when looking ahead to the next step.
        var joins = [Range<String.Index>]()
        for (index, range) in separators.enumerated() {
            if String(text[range]).trimmed == "," {
                let begin = index > 0 ? separators[index - 1].upperBound : text.startIndex
                let end = index + 1 < separators.count ? separators[index + 1].lowerBound : text.endIndex
                if try fieldInstruction(body(String(text[begin..<end]).trimmed)) != nil { continue }
            }
            joins.append(range)
        }
        func append(_ segment: Segment) {
            for command in segment.commands {
                if case .menu(let bar, nil) = result.last, case .interact(let label, .single, _) = command {
                    result[result.count - 1] = .menu(bar, item: label)
                } else if case .folder = command, case .open(let app, _) = result.last, App.lookupKey(app) == "finder" {
                    result[result.count - 1] = command
                } else { result.append(command) }
            }
        }
        var start = text.startIndex
        for (index, range) in joins.enumerated() {
            let part = body(String(text[start..<range.lowerBound]).trimmed)
            guard !part.isEmpty else { continue }
            if part.hasSuffix(":"), text[range].first == "\n" { continue }
            let current = try segment(part, after: result)
            // Unquoted dictation and questions own the rest of the request,
            // even if a later sentence happens to be an executable command.
            if !current.bounded { break }
            let next = index + 1 < joins.count ? joins[index + 1].lowerBound : text.endIndex
            let following = body(String(text[range.upperBound..<next]).trimmed)
            if next == text.endIndex, ["please", "for me"].contains(following.words) { break }
            if following.words == "please", text[range].first == "," { continue }
            // The content of a new document must be copied before opening
            // it. Keep a coordinated source in the same clause.
            if current.commands.last == .key(.new), following.after("carry over", "bring over", "containing", "with") != nil { continue }
            // The same grammar decides whether a second clause starts a new
            // action. A separator inside an unquoted name is not enough.
            let upcoming = try segment(following, after: result + current.commands)
            if upcoming.unknown {
                if String(text[range]).words.contains("then") || current.completeAction {
                    throw Guidance("I can’t tell what comes next. Give one clear step at a time.")
                }
                continue
            }
            append(current)
            guard result.count < 20 else { throw Guidance("Try splitting this into two shorter requests.") }
            start = range.upperBound
        }
        append(try segment(body(String(text[start...]).trimmed), after: result))
        guard result.count <= 20 else { throw Guidance("Try splitting this into two shorter requests.") }
        if result.count > 1, result.contains(where: { if case .goal = $0 { true } else { false } }) {
            // A live correction may retain exactly one read-only question,
            // never an action or an instruction embedded in a quoted value.
            if clarifying, result.count == 2, case .goal(let task) = result[0],
               text.utf8.count <= 256, visible == text, separators.count == 1, let split = separators.first,
               LiveVoice.Question.movement(task.words) != nil,
               let question = inquiry(body(String(text[split.upperBound...]).trimmed), afterMovement: true),
               !Safety.sensitiveLabel(question) {
                return [.missingMovement(task, read: question)]
            }
            throw Guidance("I couldn’t verify every step. Give one instruction at a time.")
        }
        if result.count > 1, case .ask = result.last {
            let namedApp = if case .open(_, true) = result.first { true } else { false }
            guard result.count == 2, namedApp || result[0].movesView else {
                throw Guidance("Ask about the screen separately after the action is complete.")
            }
        }
        var app: String?
        for (index, step) in result.dropLast().enumerated() {
            if case .open(let name, _) = step { app = name }
            if step == .key(.new), result[index + 1].writesToFocus, let app, !App.editor(named: app) {
                throw Guidance("Name the destination field in \(app), or select it before typing or pasting.")
            }
        }
        return result
    }

    private struct Segment {
        let commands: [Command]
        let bounded: Bool

        init(_ commands: [Command], bounded: Bool = true) {
            self.commands = commands
            self.bounded = bounded
        }

        var unknown: Bool {
            if case .goal = commands.first { return true }
            return false
        }

        var completeAction: Bool {
            switch commands.last {
            case .key, .scroll, .page, .folder, .type, .findText, .search: true
            case .open(_, true): true
            default: false
            }
        }
    }

    private static func inquiry(_ raw: String, afterMovement: Bool) -> String? {
        if isQuestion(raw) { return raw }
        if let check = phrase(raw).after("check") {
            // Checking information is not checking a checkbox. Preserve
            // explicit native checkbox requests, including quoted labels.
            if isQuestion(check) { return check }
            if afterMovement, check == instructionText(check),
               let label = check.before("shown there", "listed there", "there", "on that page"),
               Set(label.words.split(separator: " ")).isDisjoint(with: ["checkbox", "box", "switch", "toggle", "option"]) {
                return "Read " + label
            }
        }
        return nil
    }

    private static func segment(_ raw: String, after prior: [Command]) throws -> Segment {
        if let question = inquiry(raw, afterMovement: prior.last?.movesView == true) {
            return Segment([.ask(question)], bounded: false)
        }
        let clean = phrase(raw)
        if let literal = exactDictation(raw) { return Segment([literal], bounded: false) }
        if let page = PageNavigation(clean) { return Segment([.page(page)]) }
        if let location = finderLocation(clean, after: prior.last) { return location }
        if let tab = try BrowserTab.navigation(clean, after: prior) { return Segment(tab) }
        if let item = clean.after("paste") {
            var source = item.before("here", "into this document", "in this document", "in the current document") ?? item
            if prior.last == .key(.new) { source = source.before("into it", "in it") ?? source }
            if source == source.unquoted, TextReference.isClipboard(source) || ["it", "what i copied"].contains(source.words) {
                return Segment([.key(.paste)])
            }
        }
        if prior.last == .key(.selectAll), clean.words == "leave it selected" { return Segment([]) }
        if let copy = TextTransfer(clean) { return Segment(copy.commands()) }
        if let doc = try composition(raw) {
            var commands = [Command]()
            let last: String?
            if case .open(let name, _) = prior.last { last = App.lookupKey(name) } else { last = nil }
            // Without an identified editor, Command-N can create a message
            // and type the entire document into its recipient field.
            if doc.text != nil {
                let editor = doc.app.map(App.lookupKey) ?? last
                guard let editor, App.editor(named: editor) else {
                    return Segment([.goal(raw)])
                }
            }
            if let app = doc.app {
                if last != App.lookupKey(app) { commands.append(.open(app)) }
            }
            commands.append(.key(.new))
            if let text = doc.text {
                if doc.allowsReference, TextReference.isClipboard(text) { return Segment(commands + [.key(.paste)]) }
                if doc.allowsReference, let copy = TextReference(text)?.copy {
                    return Segment(copy + commands + [.key(.paste)])
                }
                guard !doc.allowsReference || !TextReference.needsSource(text, creating: true) else { throw unknownSource }
                // The content of a document is data. In particular, "into"
                // inside that content cannot introduce another destination.
                if let quote = scan(text)?.first, quote.lowerBound == text.startIndex {
                    guard quote.upperBound == text.endIndex else { throw unknownSource }
                    return Segment(commands + [.type(text.unquoted, field: nil)])
                }
                return Segment(commands + [.type(text, field: nil)], bounded: false)
            }
            return Segment(commands)
        }
        if let transfer = try transfer(clean, after: prior.last) { return Segment(transfer) }
        if let literal = try payload(in: raw, after: prior.last) {
            if case .search(let query, _) = literal.command, prior.last == .key(.newTab), literal.tab == nil {
                return Segment([.search(query, web: true)], bounded: literal.bounded)
            }
            let context = literal.app.map { [Command.open($0)] } ?? literal.tab?.steps(after: prior) ?? []
            if literal.tab?.new == false, case .search(let query, _) = literal.command {
                return Segment(context + [.key(.address), .type(query, field: nil), .key(.enter)], bounded: literal.bounded)
            }
            return Segment(context + [literal.command], bounded: literal.bounded)
        }
        switch clean.words {
        case "close it" where prior.reversed().prefix(while: { if case .open = $0 { false } else { true } }).contains(.key(.newTab)):
            return Segment([.key(.closeTab)])
        case "copy its address", "copy the address", "copy the url", "copy this url", "copy the current url",
             "copy this page s address", "copy the page url":
            return Segment(prior.last == .key(.address) ? [.key(.copy)] : [.key(.address), .key(.copy)])
        case "select the whole line", "select the entire line", "select this line", "select the current line":
            return Segment([.key(.lineStart), .key(.selectToLineEnd)])
        default: break
        }
        if case .open = prior.last, let local = clean.before("there"), let key = Shortcut.parse(local.words) {
            return Segment([.key(key)])
        }
        let pressed = clean.after("press", "hit")
        if let name = (pressed ?? clean).before("twice", "two times", "three times"),
           let key = Shortcut.parse(name.words), pressed != nil || [.zoomIn, .zoomOut, .nextTab, .previousTab, .findNext, .findPrevious].contains(key) {
            return Segment(Array(repeating: .key(key), count: clean.words.hasSuffix("three times") ? 3 : 2))
        }
        let command = parseOne(clean, after: prior.last)
        if case .goal = command, raw.hasSuffix("?") { return Segment([.ask(raw)], bounded: false) }
        return Segment([command])
    }

    private static func finderLocation(_ text: String, after previous: Command?) -> Segment? {
        guard let requested = text.after("open", "show me", "show", "go to", "navigate to", "take me to") else { return nil }
        let view = requested.before("in list view", "in icon view", "in column view", "in gallery view")
        let location = view ?? requested
        let inFinder = location.before("in finder")
        let target = inFinder ?? location
        let object = target.after("the", "my") ?? target
        let name = object.before("folder") ?? object
        guard let folder = FinderFolder.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        let scoped: Bool
        if case .open(let app, _) = previous { scoped = App.lookupKey(app) == "finder" }
        else { scoped = false }
        // "Go Home" and "Show Downloads" can be browser commands.
        guard scoped || inFinder != nil || name != object || view != nil ||
            (text.after("open") != nil && folder != .home) else { return nil }
        var steps: [Command] = [.folder(folder)]
        if view != nil, let mode = requested.words.split(separator: " ").dropLast().last {
            steps.append(.menu("View", item: "as " + mode.capitalized + (mode == "icon" || mode == "column" ? "s" : "")))
        }
        return Segment(steps)
    }

    private static let unknownSource = Guidance("Select the text to copy or put the exact words in quotes.")

    // “Type exactly:” owns everything to its right. Treat the data as
    // opaque even after an app, a field name or a previous action. A
    // marker inside a quoted label cannot start a new instruction.
    private static func actionSyntax(_ text: String) -> String? {
        if text.range(of: " exactly", options: .caseInsensitive) != nil {
            if exactDictation(text) != nil { return "" }
            for separator in join.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(128) {
                guard let split = Range(separator.range, in: text),
                      exactDictation(body(String(text[split.upperBound...]))) != nil,
                      let prefix = instructionText(String(text[..<split.upperBound])) else { continue }
                return prefix
            }
        }
        return instructionText(text)
    }

    private static func dictation(_ text: String) -> String? {
        text.after("type:", "write:", "insert:", "enter:", "type", "write", "enter", "insert")
    }

    private static func exactDictation(_ text: String, field: String? = nil) -> Command? {
        text.after("type exactly this:", "insert exactly this:", "write exactly this:", "enter exactly this:",
                   "type exactly:", "insert exactly:", "write exactly:", "enter exactly:").map { .type($0.unquoted, field: field) }
    }

    /// Only a singular, already selected item can be duplicated. A name,
    /// condition, second operation or alternate location isn't actionable.
    static func duplication(_ text: String) -> [Command]? {
        guard duplicateVerb.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
              instructionText(text) == text else { return nil }
        let words = text.words
        let task = words.before("leaving the original intact", "leaving the original alone") ?? words
        let request = task.after("make", "create", "give me", "i d like", "i want", "i need") ?? task
        guard let verb = request.range(of: #"^(?:duplicate|clone|(?:a|another|an) (?:(?:extra|second|new) )?(?:copy|duplicate)(?: right here)? of|use finder s duplicate command on) "#, options: .regularExpression) else { return nil }
        var object = String(request[verb.upperBound...])
        object = object.before("in finder") ?? object
        object = object.before("in the same folder", "right here", "here") ?? object
        let reference = #"^(?:(?:the|this|my) )?(?:(?:one|single) )?(?:(?:currently )?(?:selected|highlighted) )?(?:finder )?(?:file|item|folder|document)(?: (?:that s|that is|i(?: ve| have)?(?: currently)?(?: got)?) (?:selected|highlighted))?$"#
        guard object.range(of: reference, options: .regularExpression) != nil,
              object.hasPrefix("this ") || object.contains("selected") || object.contains("highlighted") else { return nil }
        return (task.contains("finder") ? [.open("Finder")] : []) + [.key(.duplicate)]
    }

    /// Split at a destination only if the entire suffix names a new document.
    /// In particular, "write X into a new note" never names a text field.
    private static func transfer(_ text: String, after previous: Command? = nil) throws -> [Command]? {
        if let duplicate = duplication(text) { return duplicate }
        if let subject = text.after("select") {
            // "So I can …" describes the user's purpose, not another
            // operation for Skydive to perform.
            let split = subject.range(of: " so i can ", options: .caseInsensitive)
            let scope = split.map { String(subject[..<$0.lowerBound]) } ?? subject
            if TextReference(scope) == .all { return [.key(.selectAll)] }
        }
        guard let arg = text.after("copy", "take", "grab", "transfer", "put", "paste", "write", "type") else { return nil }
        let verb = text.words.split(separator: " ").first
        if verb == "copy" || verb == "paste", let target = arg.after("into", "to", "in"),
           let app = blankDocument(target)?.app {
            return (verb == "copy" ? [.key(.copy)] : []) + [.open(app), .key(.new), .key(.paste)]
        }
        for separator in [" into ", " to ", " in "] {
            guard let split = arg.range(of: separator, options: [.caseInsensitive, .backwards]),
                  let doc = blankDocument(String(arg[split.upperBound...])), let app = doc.app else { continue }
            let source = String(arg[..<split.lowerBound]).trimmed
            let prefix: [Command]
            if let reference = TextReference(source) { prefix = reference.copy }
            else if ["paste", "put", "transfer"].contains(verb), TextReference.isClipboard(source) { prefix = [] }
            else if verb == "copy", ["the url", "the address"].contains(source.words) { prefix = [.key(.address), .key(.copy)] }
            else if source == source.unquoted, ["it", "them"].contains(source.words) {
                guard verb == "copy" || verb == "paste" || previous == .key(.copy) || previous == .key(.cut) else {
                    throw unknownSource
                }
                prefix = verb == "copy" ? [.key(.copy)] : []
            }
            else if verb == "put" || verb == "write" || verb == "type" {
                let value = quotedContent(source) ?? source
                guard !TextReference.needsSource(value, creating: verb != "type")
                else { throw unknownSource }
                return [.open(app), .key(.new), .type(value.unquoted, field: nil)]
            } else { return nil }
            return prefix + [.open(app), .key(.new), .key(.paste)]
        }
        if verb == "copy" || verb == "take" || verb == "grab",
           let scope = TextReference(arg.before("to the clipboard") ?? arg) { return scope.copy }
        return nil
    }

    /// Resolve references to a blank document before interpreting "write" as
    /// dictation. Values are data, never fed back through the command grammar.
    private static func composition(_ text: String) throws -> (app: String?, text: String?, allowsReference: Bool)? {
        let clean = phrase(text)
        if let body = text.after("put", "insert", "write", "type"), let colon = body.firstIndex(of: ":"),
           let spec = String(body[..<colon]).after("the following in", "the following into", "this in", "this into"),
           let doc = blankDocument(spec) {
            let content = String(body[body.index(after: colon)...]).trimmed
            guard !content.isEmpty else { throw unknownSource }
            return (doc.app, content, false)
        }
        let spec: String
        if let object = text.after("create", "make", "start", "compose", "take", "write", "add", "give me", "i want", "i need", "i'd like", "i’d like") {
            spec = object
        } else if clean.after("new") != nil {
            spec = text
        } else if let object = text.after("open"), object.after("a new", "new", "a blank", "a fresh", "a brand-new") != nil {
            spec = object
        } else { return nil }
        // The first content cue ends the destination. A colon can replace
        // the space after it; later cues belong to the supplied text.
        let cue = #"(?i) (?:that (?:just )?(?:says|reads|contains)|saying|reading|containing|with(?: the text)?|and (?:carry|bring) over)(?:\s*:\s*|\s+)"#
        if let split = spec.range(of: cue, options: .regularExpression),
           let doc = blankDocument(phrase(String(spec[..<split.lowerBound]))) {
            let separator = String(spec[split]).words
            let body = String(spec[split.upperBound...]).trimmed
            let marked = TextReference.suppliedText(body)
            let value = marked ?? body
            guard !value.isEmpty else { throw unknownSource }
            let outer = phrase(value)
            let source = marked == nil && (separator == "with" || separator.hasSuffix(" over"))
            if source, TextReference(outer) == nil, !TextReference.isClipboard(outer), outer.unquoted == outer { throw unknownSource }
            let reference = source || marked == nil && (separator.contains("contain") || separator == "with the text")
            return (doc.app, outer.unquoted == outer ? value : outer, reference)
        }
        guard let doc = blankDocument(phrase(spec)) else { return nil }
        return (doc.app, nil, false)
    }

    static func blankDocument(_ spec: String) -> (app: String?, kind: String)? {
        let spec = spec.before("of its own") ?? spec
        let descriptor = spec.after("a new", "a brand-new", "a brand new", "a blank new", "a blank", "a fresh", "a separate", "an empty",
                                    "a newly created", "its own new", "another", "new", "a", "an")
        let object = descriptor.flatMap { $0.after("blank", "empty") } ?? descriptor ?? spec
        let nouns = ["note", "document", "doc", "file", "window", "spreadsheet", "presentation", "email", "message"]
        if nouns.contains(object.lowercased()), object != spec {
            let app = ["note": "Notes", "email": "Mail", "message": "Messages"][object.lowercased()]
            return (app, object)
        }
        if let split = object.range(of: " in ", options: [.caseInsensitive, .backwards]),
           nouns.contains(object[..<split.lowerBound].lowercased()) {
            let name = String(object[split.upperBound...]).unquoted
            guard !name.trimmed.isEmpty else { return nil }
            return (name, String(object[..<split.lowerBound]))
        }
        if spec != object, let last = object.lowercased().split(separator: " ").last,
           nouns.contains(String(last)), let name = object.before(String(last)),
           name != name.unquoted || scopedApps.contains(where: { $0.lowercased() == name.lowercased() }) {
            return (name.unquoted, String(last))
        }
        return nil
    }

    static func body(_ input: String) -> String {
        let text = input.after("ok,", "okay,", "hey skydive,", "skydive,") ?? input
        if let question = text.after("hey,"), isQuestion(question) { return question }
        if text.after("i want to know", "i'd like to know", "i’d like to know") != nil { return text }
        return text.after("please", "please,", "could you please", "can you please", "could you", "can you",
                          "would you please", "would you", "let’s", "let's", "i'd like to", "i’d like to", "i want to") ?? text
    }

    static func isQuestion(_ text: String) -> Bool {
        if text.words.after("show", "show me")?.before("status", "state") != nil { return true }
        if text.words.after("give me")?.before("from this window", "from this page", "from this screen") != nil { return true }
        return text.after("what", "which", "where", "when", "when's", "when’s", "who", "why", "how", "summarize", "read", "describe", "tell me",
                   "is", "are", "does", "did", "do i", "can i", "will", "would", "explain", "what’s", "what's",
                   "see a", "see an", "see the", "name the", "list the", "list all",
                   "i want to know", "i’d like to know", "i'd like to know", "help me understand") != nil ||
            ScreenDemand.asksForContent(text)
    }

    static func phrase(_ text: String) -> String {
        let clean = text.first.map { ".!?".contains($0) } == true || text.last.map { ".!?".contains($0) } == true
            ? text.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).trimmed : text.trimmed
        let trimmed = clean.last == "," ? String(clean.dropLast()).trimmed : clean
        let body = trimmed.before("please", "for me") ?? trimmed
        return body.first == "," || body.last == "," ? body.trimmingCharacters(in: CharacterSet(charactersIn: ",")) : body
    }

    private struct Payload {
        let command: Command
        let bounded: Bool
        let tab: BrowserTab?
        let app: String?
    }

    private static func fieldLabel(_ raw: String) throws -> String {
        let name = raw.trimmed
        if let range = scan(name)?.first, range.lowerBound == name.startIndex {
            let suffix = name[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard ["", "field", "box", "text area"].contains(suffix.lowercased()) else {
                throw Guidance("Put just the field’s name in quotes.")
            }
            return String(name[range]).unquoted
        }
        return name
    }

    private static func fieldInstruction(_ text: String) throws -> (field: String, instruction: String)? {
        guard let context = text.after("in the", "into the", "in", "into"), let masked = actionSyntax(context),
              let comma = masked.range(of: ","), let split = Range(NSRange(comma, in: masked), in: context) else { return nil }
        let instruction = body(String(context[split.upperBound...]).trimmed)
        guard dictation(instruction) != nil else { return nil }
        guard !constrained(String(masked[..<comma.lowerBound])) else { throw unknownSource }
        return (try fieldLabel(String(context[..<split.lowerBound])), instruction)
    }

    private static func quotedContent(_ text: String) -> String? {
        let value = TextReference.suppliedText(text) ?? text
        guard let span = scan(value)?.first, span == value.startIndex..<value.endIndex else { return nil }
        return value
    }

    private static func payload(in text: String, after previous: Command?) throws -> Payload? {
        let newDocument = previous == .key(.new)
        let target = try fieldInstruction(text)
        let destination = target?.field
        let instruction = target?.instruction ?? text
        if let destination, let literal = exactDictation(instruction, field: destination) {
            return Payload(command: literal, bounded: false, tab: nil, app: nil)
        }
        let writing = instruction.after("write") != nil
        // “Add” by itself can describe creating a person, attachment, or
        // other object. Only an explicit literal in a new document is text.
        let addition = newDocument ? phrase(instruction).after("add", "put in", "put") : nil
        let raw = dictation(instruction) ?? addition.flatMap(quotedContent)
        let supplied = writing || newDocument ? raw.flatMap(TextReference.suppliedText) : nil
        let typed = supplied ?? raw
        let request = typed == nil ? phrase(text) : text
        let inTab = typed == nil ? BrowserTab.searchScope(request) : nil
        let clean = inTab?.body ?? request
        let inFind = previous == .key(.find) && inTab == nil
        let find = TextReference.findQuery(clean, fieldOpen: inFind)
        if typed == nil, let find, find.query.isEmpty {
            return Payload(command: .key(.find), bounded: true, tab: nil, app: find.app)
        }
        if typed == nil, let find, ["next", "previous"].contains(find.query.lowercased()) {
            return Payload(command: .key(find.query.lowercased() == "next" ? .findNext : .findPrevious),
                           bounded: true, tab: nil, app: find.app)
        }
        let web = clean.after("search the web for", "search online for", "google")
            ?? clean.after("find", "search for", "look up")?.before("on the web", "online")
        let search = clean.after("search for", "search", "look up")
        let term = find.map { TextReference.suppliedText($0.query) ?? $0.query.after("the word", "the words", "the phrase", "the string", "the term", "the search term") ?? $0.query }
        guard let argument = typed ?? term ?? web ?? search else { return nil }
        func make(_ value: String, _ field: String? = nil, bounded: Bool = true) -> Payload {
            let command: Command
            if typed != nil { command = .type(value, field: field ?? destination) }
            else if let find { command = inFind && find.app == nil ? .type(value, field: nil) : .findText(value) }
            else { command = .search(value, web: web != nil || inTab != nil) }
            return Payload(command: command, bounded: bounded, tab: inTab?.tab, app: find?.app)
        }
        if let range = scan(argument)?.first, range.lowerBound == argument.startIndex {
            let value = String(argument[range]).unquoted
            let rest = phrase(String(argument[range.upperBound...]).trimmed)
            if rest.isEmpty || newDocument && ["in it", "into it", "as its text", "as its contents"].contains(rest.words) { return make(value) }
            if typed != nil, destination == nil, let field = rest.after("in the", "into the", "in", "into") {
                return try make(value, fieldLabel(field))
            }
            throw Guidance("I can’t separate the quoted text from the next step. Try one instruction at a time.")
        }
        if typed == nil {
            if find == nil, web == nil, clean.after("search for") == nil, let raw = clean.after("search"),
               raw.range(of: " for ", options: .caseInsensitive) != nil ||
               raw.after("through", "within", "inside", "across", "in", "on") != nil {
                throw Guidance("Open the place to search first, or say “Search for” and the exact words.")
            }
            guard !TextReference.indirectQuery(argument, inDocument: find != nil) else { throw unknownSource }
        } else if supplied == nil, writing {
            guard !TextReference.needsSource(argument, creating: true) else { throw unknownSource }
        }
        if typed != nil, destination == nil {
            let phrase = phrase(argument)
            let name = phrase.before("field", "box", "text area")
            let candidate = name ?? phrase
            if let separator = candidate.range(of: name == nil ? #" (?i:into) (?:the )?"# : #" (?i:in|into) (?:the )?"#,
                                               options: [.regularExpression, .backwards]) {
                let label = try fieldLabel(String(candidate[separator.upperBound...]))
                if !label.isEmpty { return make(String(candidate[..<separator.lowerBound]), label) }
            }
        }
        let value = typed == nil ? argument.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")) : argument
        return make(value, bounded: inTab != nil)
    }

    static func scrollDirection(_ words: String, onPage: Bool = false) -> Direction? {
        switch words.before("once") ?? words {
        case "page down", "go down a page": return .pageDown
        case "page up", "go up a page": return .pageUp
        default: break
        }
        let scroll = words.after("scroll the page", "scroll this page", "keep scrolling", "scroll")
        let move = onPage ? words.after("move the page", "move this page", "move", "go", "take me") : nil
        guard let body = scroll ?? words.after("go to the", "take me to the", "take me back to the", "right back to the",
                                               "back to the", "go back to the", "jump to the", "jump straight to the",
                                               "show me the") ?? move else { return nil }
        let motion = body.after("back") ?? body
        let target = motion.before("of the page", "of this page", "of the window", "of this web page", "of the web page", "of this webpage",
                                   "of the webpage", "of this site", "of the site", "the page", "this page")
            ?? (onPage ? motion.before("of the article", "of this article") : nil)
        if words.hasPrefix("show me ") && target == nil { return nil }
        return scrollAmount(target ?? motion, scope: scroll != nil ? .any : move != nil ? .vertical : .edge)
    }

    enum ScrollScope { case any, vertical, edge }

    /// A spoken "one" may be rendered as a digit. Keep the distance
    /// separate from the direction, including when only one is understood.
    static func fullScreenStep(_ words: String) -> String? {
        guard let match = words.wholeMatch(of: /(?:(.+) )?(?:a|one|1) (?:full )?(?:screen|page)(?: (.+))?/),
              match.1 == nil || match.2 == nil else { return nil }
        return String(match.1 ?? match.2 ?? "")
    }

    /// The same closed set of directions and amounts is accepted on its own
    /// only when answering a pending scroll question, never as a shortcut.
    static func scrollAmount(_ target: String, scope: ScrollScope = .any) -> Direction? {
        let goal = target.after("all the way to the", "all the way to", "all the way", "right to the", "to the", "to") ?? target
        let end = goal.after("very") ?? goal
        switch end {
        case "top", "beginning", "start": return .top
        case "bottom", "end": return .bottom
        default: break
        }
        guard scope != .edge else { return nil }
        if target.hasPrefix("all the way ") {
            return end == "up" ? .top : end == "down" ? .bottom : nil
        }
        if let edge = end.before("as far as you can", "all the way") {
            return edge == "up" ? .top : edge == "down" ? .bottom : nil
        }
        let full = fullScreenStep(end)
        if full == "up" { return .pageUp }
        if full == "down" { return .pageDown }
        let movement = end.before("a little", "a bit", "a little more", "a bit more", "some more", "a little ways", "once",
                                  "half a screen", "half a page")
            ?? end.after("a little further", "a bit further", "a little farther", "a bit farther", "a little", "a bit",
                         "further", "farther", "half a screen", "half a page") ?? end
        if let toward = movement.after("toward the", "towards the") {
            return toward == "top" ? .up : toward == "bottom" ? .down : nil
        }
        switch movement {
        case "up", "higher", "upward", "upwards": return .up
        case "down", "lower", "downward", "downwards": return .down
        case "left", "right": return scope == .any ? Direction(rawValue: movement) : nil
        default: return nil
        }
    }

    private static func parseOne(_ clean: String, after previous: Command?) -> Command {
        let words = clean.words
        if let direction = scrollDirection(words) { return .scroll(direction) }
        if let key = Shortcut.parse(words, after: previous) { return .key(key) }
        if PageNavigation.otherTab(words) { return .goal(clean) }
        if let pressed = clean.after("press", "hit") {
            let keyName = pressed.after("the") ?? pressed
            if let key = Shortcut.parse((keyName.before("key") ?? keyName).words) { return .key(key) }
        }
        if let menu = clean.after("open", "show", "click")?.before("menu") {
            return .menu((menu.after("the") ?? menu).unquoted, item: nil)
        }
        if let pick = clean.after("choose", "select"), let split = pick.range(of: " from ", options: [.caseInsensitive, .backwards]) {
            let bar = String(pick[split.upperBound...])
            let name = bar.before("menu") ?? bar
            return .menu(name.after("the") ?? name, item: String(pick[..<split.lowerBound]).unquoted)
        }
        let activation = clean.after("launch", "start up", "go back to", "go over to", "switch back to", "switch me back to", "switch over to", "switch to", "activate", "bring up",
                                     "pull up", "take me back to", "return to")
            ?? clean.after("bring")?.before("to the front", "to front")
        if var app = activation ?? clean.after("open", "go to", "go into", "take me to", "navigate to") {
            if activation != nil {
                app = app.before("instead", "for a moment", "for a second") ?? app
                app = app.after("my") ?? app
            }
            if let name = app.before("window"), let target = name.after("the open", "the", "my open", "my", "a", "an") {
                return .open(target.unquoted)
            }
            if let name = app.before("app", "application") { return .open((name.after("the", "my") ?? name).unquoted) }
            let key = App.lookupKey(app.unquoted)
            // A creation request is never an instruction to click an
            // existing item, even when its document syntax is unfamiliar.
            let applicationOnly = activation != nil || app.after("the app", "the program", "the application",
                                                                 "a new", "a fresh", "a blank", "a brand-new", "another", "new") != nil
                || scopedApps.contains { App.lookupKey($0) == key }
            return .open(app.unquoted, applicationOnly: applicationOnly)
        }
        if let name = clean.after("double click", "double-click", "right click", "right-click") {
            let item = name.after("on") ?? name
            let label = item.after("that file called", "the file called", "the item named", "the file named") ?? item
            return .interact(label.unquoted, words.hasPrefix("double ") ? .double : .right, literal: label != label.unquoted)
        }
        if let name = clean.after("click on", "click", "tap", "select", "press", "choose", "hit", "use") {
            return .interact(name.unquoted, .single, literal: name != name.unquoted)
        }
        for (verb, desired) in [("on", true), ("off", false)] {
            let direct = desired ? clean.after("enable", "check", "tick") : clean.after("disable", "uncheck", "untick")
            if let name = direct ?? clean.after("turn " + verb, "switch " + verb) ?? clean.after("turn", "switch")?.before(verb) {
                return .toggle(name.unquoted, desired)
            }
        }
        if let spec = clean.after("drag") ?? clean.after("put")?.before("by dragging it there", "by dragging") {
            for separator in [" onto ", " to ", " on "] {
                if let to = spec.range(of: separator, options: [.caseInsensitive, .backwards]) {
                    return .drag(String(spec[..<to.lowerBound]).unquoted, String(spec[to.upperBound...]).unquoted)
                }
            }
        }
        return .goal(clean)
    }
}

extension Command {
    package var description: String {
        switch self {
        case .open(let name, _): "Open \(name)"
        case .folder(let folder): "Open \(folder.rawValue) in Finder"
        case .menu(let name, let item): item.map { "\(name) → \($0)" } ?? "Open the \(name) menu"
        case .interact(let label, let kind, _): "\(kind.rawValue) \(label)"
        case .control(let intent): "Find " + (intent.names.first ?? "control")
        case .result(let number): "Open result \(number)"
        case .toggle(let label, let on): "Turn \(label) \(on ? "on" : "off")"
        case .type(let text, let field): "Type “\(text)”" + (field.map { " in \($0)" } ?? "")
        case .message(_, _, .focus): "Focus the ChatGPT message box"
        case .message(let text, _, _): text.map { "Draft “\($0)” in ChatGPT" } ?? "Ask for the message"
        case .sendMessage: "Confirm sending to ChatGPT"
        case .key(let key): key.title
        case .scroll(let direction): "Scroll \(direction.rawValue)"
        case .drag(let a, let b): "Drag \(a) to \(b)"
        case .search(let query, let web): (web ? "Search the web for " : "Search for ") + query
        case .query(let query): "Search for “\(query)”"
        case .findText(let query): "Find \(query) on this page"
        case .ask(let question): question
        case .goal(let task): task
        case .missingMovement(_, let question): "Which way? Then: \(question)"
        case .page(let page): page.action.description
        }
    }
}
