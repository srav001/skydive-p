import Foundation

/// References prepare a new review, never confirmation.
enum FollowUp: Equatable {
    struct Pick: Equatable {
        enum Position: Equatable {
            case start(Int), end(Int), middle, other, current

            func index(count: Int, current: Int?) -> Int? {
                let index: Int?
                switch self {
                case .start(let i): index = i
                case .end(let offset): index = count - 1 - offset
                case .middle: index = count % 2 == 1 ? count / 2 : nil
                case .other: index = count == 2 ? current.map { 1 - $0 } : nil
                case .current: index = current
                }
                return index.flatMap { (0..<count).contains($0) ? $0 : nil }
            }
        }

        struct Reference: Equatable {
            let position: Position
            let role: String?

            func index(count: Int, current: Int?, roleAt: (Int) -> String?) -> Int? {
                guard let index = position.index(count: count, current: current),
                      role == nil || roleAt(index) == role else { return nil }
                return index
            }
        }

        let anchor: Reference
        let offset: Int
        let resultsOnly: Bool
        let role: String?
        let guide: Bool
        let rejected: Reference?

        func index(count: Int, current: Int?, roleAt: (Int) -> String?) -> Int? {
            let current = current.flatMap { (0..<count).contains($0) ? $0 : nil }
            guard let anchor = anchor.index(count: count, current: current, roleAt: roleAt) else { return nil }
            let index = anchor + offset
            guard (0..<count).contains(index), role == nil || roleAt(index) == role else { return nil }
            if let rejected {
                guard let old = rejected.index(count: count, current: current, roleAt: roleAt),
                      current == old, index != old else { return nil }
            }
            return index
        }
    }
    case pick(Pick)
    case bookmark
    case again, clarifyRepeat
    case scroll(reverse: Bool)
    case direction(Command)
    case unresolved

    private static let nouns = ["search result", "result", "link", "choice", "option", "button", "item", "row", "one"]
    private static let namedNouns = Array(nouns.dropLast())
    private static let numberLabels = namedNouns.map { $0 + " number" } + ["number"] + namedNouns
    private static let choiceWords: Set<Substring> = [
        "result", "results", "link", "links", "choice", "choices", "option", "options",
        "button", "buttons", "item", "items", "row", "rows", "one"
    ]
    private static let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
    private static let numbers = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]

    private static func ordinal(_ text: String) -> Int? {
        if let i = ordinals.firstIndex(of: text) ?? numbers.firstIndex(of: text) { return i }
        let digits = text.prefix(while: \.isNumber)
        guard let n = Int(digits), (0...99).contains(n) else { return nil }
        let suffix = text.dropFirst(digits.count)
        let expected = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return suffix.isEmpty || suffix == expected ? n - 1 : nil
    }

    /// Keep clause boundaries until the corresponding correction or courtesy
    /// has been consumed. Punctuation cannot glue two fragments into a pick.
    private static func phrase(_ text: String) -> String {
        var body = "", start = text.startIndex
        for i in text.indices where ".,!?;".contains(text[i]) || text[i].isNewline {
            body += String(text[start..<i]).words + (text[i].isNewline ? " ; " : " \(text[i]) ")
            start = text.index(after: i)
        }
        body += String(text[start...]).words
        return body.split(separator: " ").joined(separator: " ")
    }

    private static func after(_ text: String, _ prefixes: [String]) -> String? {
        for prefix in prefixes where text.hasPrefix(prefix + " ") {
            return String(text.dropFirst(prefix.count + 1))
        }
        return nil
    }

    private static func before(_ text: String, _ suffixes: [String]) -> String? {
        for suffix in suffixes where text.hasSuffix(" " + suffix) {
            return String(text.dropLast(suffix.count + 1))
        }
        return nil
    }

    private static func role(in text: String) -> String? {
        let words = text.split(separator: " ")
        if words.contains("button") { return "AXButton" }
        if words.contains("row") { return "AXRow" }
        return nil
    }

    private static func reference(_ position: Pick.Position, in text: String) -> Pick.Reference {
        Pick.Reference(position: position, role: role(in: text))
    }

    private static func absolute(_ text: String) -> Pick.Position? {
        var body = text.after("the very", "the") ?? text
        let reversed = body.before("from the bottom", "from the end")
        let ordered = reversed ?? body.before("down", "from the top")
        body = ordered ?? body
        body = body.after("button on the") ?? body
        if let location = (after(body, nouns) ?? body).after("in the") { body = location }
        body = after(body, numberLabels) ?? before(body, nouns) ?? body
        let penultimate = body.before("to last")
        if let i = ordinal(penultimate ?? body) {
            guard !(penultimate != nil && ordered != nil) else { return nil }
            return reversed != nil || penultimate != nil ? .end(i) : .start(i)
        }
        guard ordered == nil else { return nil }
        switch body {
        case "top": return .start(0)
        case "last", "bottom", "final": return .end(0)
        case "middle", "center", "centre": return .middle
        case "other": return .other
        default: return nil
        }
    }

    private static func distance(_ text: String) -> Int? {
        if text.isEmpty { return 1 }
        let value = before(text, ["spot", "spots", "position", "positions", "place", "places", "step", "steps"]) ?? text
        if let i = numbers.firstIndex(of: value) { return i + 1 }
        guard let n = Int(value), (1...99).contains(n) else { return nil }
        return n
    }

    private static func current(_ body: String) -> Bool {
        switch body {
        case "this", "that", "it", "here", "the selection", "my selection", "the selected one", "the one i picked":
            return true
        default:
            guard let noun = body.after("this", "that", "the current", "the selected") else { return false }
            return nouns.contains(noun)
        }
    }

    private static func relative(_ text: String) -> (Pick.Reference, Int, String?)? {
        let body = text.after("the very", "the") ?? text
        if let selection = body.after("move the selection"),
           let direction = selection.split(separator: " ", maxSplits: 1).first,
           let amount = selection.after(String(direction)).flatMap(distance), direction == "up" || direction == "down" {
            return (reference(.current, in: ""), direction == "up" ? -amount : amount, nil)
        }
        if let movement = body.after("go forward", "go back"),
           let amount = movement.before("result", "results", "option", "options").flatMap(distance) {
            return (reference(.current, in: ""), body.hasPrefix("go back ") ? -amount : amount, nil)
        }
        let qualified = after(body, nouns) ?? body
        let next = before(qualified, nouns) ?? qualified
        if ["next", "previous", "prior", "preceding"].contains(next) {
            // A position may qualify a noun on either side, not both.
            guard qualified == body || next == qualified else { return nil }
            return (reference(.current, in: ""), next == "next" ? 1 : -1, role(in: body))
        }
        let words = body.split(separator: " ")
        guard let i = words.firstIndex(where: { ["after", "below", "under", "down", "before", "above", "up"].contains($0) }),
              i < words.count - 1 else { return nil }
        let lhs = words[..<i].joined(separator: " ")
        let rhs = words[(i + 1)...].joined(separator: " ")
        let measure = nouns.contains(lhs) ? "" : after(lhs, nouns) ?? lhs
        let proximity = ["right", "directly", "just", "immediately"]
        let magnitude = proximity.contains(measure) ? "" : before(measure, proximity) ?? measure
        guard let n = distance(magnitude) else { return nil }
        let anchor = rhs.after("from") ?? rhs
        let position: Pick.Position?
        if current(anchor) { position = .current }
        else { position = absolute(anchor) }
        guard let position, position != .other else { return nil }
        return (reference(position, in: anchor), ["before", "above", "up"].contains(words[i]) ? -n : n, role(in: lhs))
    }

    init?(_ text: String, after previous: Command? = nil, answering question: LiveVoice.Question? = nil) {
        guard text.utf8.count <= 256, Commands.instructionText(text) == text else { return nil }
        let unpunctuated = text.replacingOccurrences(of: "-to-", with: " to ", options: .caseInsensitive)
        guard unpunctuated.allSatisfy({ $0.isLetter || $0.isNumber || $0.isWhitespace || ".,!?;‘’'#".contains($0) }) else { return nil }
        if let marker = unpunctuated.firstIndex(of: "#") {
            guard unpunctuated[unpunctuated.index(after: marker)...].first?.isNumber == true,
                  !unpunctuated[unpunctuated.index(after: marker)...].contains("#") else { return nil }
        }
        var body = Self.phrase(unpunctuated)
        body = body.before(".", "!", "?", ",") ?? body
        body = body.after("ok ,", "okay ,", "hey skydive ,", "skydive ,") ?? body
        // Speech recognition may omit the comma in “No, the other one”.
        // Never discard an arbitrary leading negation.
        if let other = body.after("no"), Self.absolute(other) == .other || other.after("i meant", "i mean") != nil {
            body = other
        }
        // “Wait, right?” and “Can I …?” may introduce a choice for
        // review, but are not authorization to move the page hands-free.
        var movement = true
        for _ in 0..<2 {
            let pause = body.after("wait", "hold on", "hang on", "never mind", "scratch that")
            if pause != nil { movement = false }
            guard let cue = pause ?? body.after("no ,", "no .", "no ;", "no !", "that s not it",
                                                "on second thought", "actually", "sorry", "instead") else { break }
            body = cue.after(",", ".", ";", "!") ?? cue
        }

        var rejected: Pick.Reference?
        var excluded = ""
        if let not = body.after("not that", "not this") {
            let words = not.split(separator: " ")
            guard let split = words.firstIndex(where: { [",", ".", ";", "!"].contains($0) }),
                  split < words.count - 1 else { self = .unresolved; return }
            excluded = words[..<split].joined(separator: " ")
            guard Self.nouns.contains(excluded) else { self = .unresolved; return }
            rejected = Self.reference(.current, in: excluded)
            body = words[(split + 1)...].joined(separator: " ")
        }
        body = body.after("please ,", "please", "just") ?? body
        if body.after("can i", "could i", "may i") != nil { movement = false }
        body = body.after("i meant", "i mean", "i want to", "i want", "i wanted", "i d like to", "i d like",
                          "i d rather", "i d prefer", "i ll", "i m going with", "can i", "could i", "may i", "can we",
                          "could we", "can you", "could you", "would you", "let s", "how about") ?? body
        body = body.after("please ,", "please", "just") ?? body
        for _ in 0..<3 {
            guard let stem = body.before("is the one i want", "works for me", "would be better", "for me",
                                         "please", "thanks", "thank you", "instead", "this time", "after all") else { break }
            body = stem.before(",") ?? stem
        }
        if rejected == nil, movement {
            // An abbreviated change of direction is meaningful only in
            // the live turn that performed that operation. Session rechecks
            // the lifetime, document and window before using the reply.
            switch (previous, question) {
            case (.scroll, _), (_, .scroll):
                if let d = Commands.scrollAmount(body) { self = .direction(.scroll(d)); return }
            case (_, .pageStep):
                if body == "up" { self = .direction(.scroll(.pageUp)); return }
                if body == "down" { self = .direction(.scroll(.pageDown)); return }
                if let d = Commands.scrollAmount(body), d == .pageUp || d == .pageDown {
                    self = .direction(.scroll(d)); return
                }
            case (.key(.zoomIn), _), (.key(.zoomOut), _), (_, .zoom):
                if let key = Shortcut.zoomChange(body) { self = .direction(.key(key)); return }
                if body == "one more notch" { self = .again; return }
            case (_, .tab), (_, .history), (_, .edge):
                let reply: Command? = switch (question, body) {
                case (.tab, "previous"), (.tab, "left"), (.tab, "the previous one"): .key(.previousTab)
                case (.tab, "next"), (.tab, "right"), (.tab, "the next one"): .key(.nextTab)
                case (.history, "back"), (.history, "backwards"): .key(.back)
                case (.history, "forward"), (.history, "forwards"): .key(.forward)
                case (.edge, _): Commands.scrollAmount(body.after("the") ?? body, scope: .edge).map { .scroll($0) }
                default: nil
                }
                if let reply, let page = PageNavigation(reply: reply) { self = .direction(.page(page)); return }
            default: break
            }
            // “Take me to the bottom” is page navigation, not a request
            // to act on the last choice in a prior list.
            if Commands.scrollDirection(body) != nil { return nil }
            switch body {
            case "do that again", "do it again", "repeat that", "repeat the last action", "again",
                 "one more time", "once more", "do that once more", "do it one more time": self = .again; return
            case "keep scrolling", "scroll some more", "a little more", "a bit more", "a little further":
                self = .scroll(reverse: false); return
            case "scroll the other way", "the other way", "scroll in the other direction", "the other direction":
                self = .scroll(reverse: true); return
            case "bookmark that", "bookmark it", "bookmark that page", "add that to bookmarks": self = .bookmark; return
            default: break
            }
            // An incomplete reference to a verified movement can only
            // prompt. Never turn a soundalike into a repeat or a click.
            if previous != nil, body.wholeMatch(of: /(?:do (?:that|it)|repeat)(?: [a-z]+)?/) != nil {
                self = .clarifyRepeat
                return
            }
        }
        let guide = body.after("show me how to", "show me where to", "show me", "point to", "highlight", "guide me to")
        body = guide ?? body
        body = body.after("make it", "make that", "switch that to", "switch it to", "switch me to", "switch to",
                          "change it to", "take me to", "get me", "give me", "have", "open", "follow",
                          "go with", "go to", "choose", "pick", "select", "use", "click on", "click",
                          "press", "hit", "take", "do", "see", "look at", "try") ?? body

        if let exclusion = body.range(of: " not "), Self.refersToChoice(body) {
            excluded = String(body[exclusion.upperBound...])
            guard rejected == nil,
                  let position = Self.absolute(excluded), position != .other
            else { self = .unresolved; return }
            rejected = Self.reference(position, in: excluded)
            let stem = String(body[..<exclusion.lowerBound])
            body = stem.before(",") ?? stem
        }
        let inResults = body.before("in the results")
        body = inResults ?? body.before("on the list") ?? body
        let terms = Set(body.split(separator: " ") + excluded.split(separator: " "))
        let resultsOnly = inResults != nil || !terms.isDisjoint(with: ["result", "results", "link", "links"])

        let selection = Self.absolute(body).map { (Self.reference($0, in: body), 0, nil as String?) } ?? Self.relative(body)
        guard let (anchor, offset, role) = selection else {
            guard rejected != nil || Self.refersToChoice(body) else { return nil }
            // “Go to the top … and read …” contains a position, but
            // its first step is self-contained, not a choice ordinal.
            if rejected == nil, let steps = try? Commands.parse(text), steps.first?.movesView == true { return nil }
            self = .unresolved
            return
        }
        self = .pick(Pick(anchor: anchor, offset: offset, resultsOnly: resultsOnly, role: role,
                          guide: guide != nil, rejected: rejected))
    }

    /// An incomplete position is not a caption. Ordinary named controls and
    /// commands, including quoted ordinals, belong to the general parser.
    private static func refersToChoice(_ text: String) -> Bool {
        let body = text.after("the very", "the") ?? text
        let words = body.split(separator: " ")
        guard let first = words.first else { return false }
        if current(body) || (["it", "that", "this"].contains(first) &&
            words.dropFirst().first.map({ choiceWords.contains($0) || $0 == "again" }) == true) { return true }
        if let tail = after(body, nouns + ["number"]),
           let next = tail.split(separator: " ").first,
           ordinal(String(next)) != nil || next == "number" { return true }
        if ["both", "either", "neither", "whichever", "any", "maybe"].contains(first),
           !choiceWords.isDisjoint(with: words.dropFirst()) { return true }
        let positions = ["other", "next", "previous", "prior", "preceding", "last", "final", "middle", "bottom", "top"]
        return (ordinal(String(first)) != nil || positions.contains(String(first))) &&
            (!choiceWords.isDisjoint(with: words.dropFirst()) ||
             words.contains(where: { ["or", "and", "not", "before", "after", "above", "below"].contains($0) }))
    }
}

extension URL {
    var canBookmark: Bool {
        guard let host, !host.isEmpty, let scheme, ["http", "https"].contains(scheme.lowercased()) else { return false }
        return user == nil && password == nil && absoluteString.utf8.count <= 8192
    }

    /// Bind the page the browser actually reached to the literal search.
    /// Host suffixes, lookalikes and duplicate query parameters don't count.
    func displaysSearch(_ query: String) -> Bool {
        guard canBookmark, scheme?.lowercased() == "https", port == nil || port == 443,
              let host = host?.lowercased(), let parts = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let parameters = parts.percentEncodedQuery else { return false }
        switch host {
        case "www.google.com", "google.com", "www.google.co.in", "www.google.co.uk", "www.google.ca",
             "www.google.com.au", "www.bing.com", "bing.com", "search.brave.com":
            guard parts.path == "/search" else { return false }
        case "duckduckgo.com", "www.duckduckgo.com": guard ["", "/"].contains(parts.path) else { return false }
        default: return false
        }
        var parsed = URLComponents()
        parsed.percentEncodedQuery = parameters.replacingOccurrences(of: "+", with: "%20")
        let values = parsed.queryItems?.filter { $0.name == "q" }
        return values?.count == 1 && values?.first?.value == query && !query.trimmed.isEmpty
    }
}

/// A compact proof, not an AX reference, ordinal, permission or screen copy.
package struct WindowProof: Equatable, Sendable {
    let app: App
    let id: Int
    let title: String
    let document: URL?

    package init(browser: App, windowID: Int, title: String, document: URL) {
        app = browser
        id = windowID
        self.title = title
        self.document = document
    }

    init?(_ screen: Screen) {
        guard let window = screen.windowID, screen.app.pid != 0, !screen.secure, !screen.containsSecrets else { return nil }
        app = screen.app
        id = window
        title = screen.window
        document = screen.documentURL
    }
}

struct Options {
    enum Source {
        case search
        case controls(String, Click, Bool)
    }
    private struct Identity: Hashable {
        let label, role, context: String
        let owners: [Control.Owner]
        let destination: URL?
    }
    let anchor: WindowProof
    let source: Source
    let expires: ContinuousClock.Instant
    private let identities: [Identity]
    var selection: Int?

    private static func contents(_ source: Source, in screen: Screen) throws -> [Control] {
        guard screen.scanComplete, !screen.containsSecrets, !screen.secure else { throw changed }
        let list: [Control]
        switch source {
        case .search:
            guard screen.app.isBrowser else { throw changed }
            list = screen.controls.filter { candidate in
                candidate.role == "AXLink" && candidate.source == .accessibility && !candidate.label.isEmpty &&
                    screen.resultLinks[candidate.id]?.canBookmark == true
            }
        case .controls(let label, _, let literal):
            list = try Targeting.matches(label, in: screen.controls, literalOnly: literal).map(\.control)
        }
        guard !list.isEmpty, list.count <= 20 else { throw changed }
        return list.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
    }

    private static func keys(_ items: [Control], on screen: Screen) -> [Identity] {
        items.map { Identity(label: $0.label, role: $0.role, context: $0.context, owners: $0.owners,
                             destination: screen.resultLinks[$0.id]) }
    }

    init?(_ source: Source, on screen: Screen, expires: ContinuousClock.Instant) {
        guard let proof = WindowProof(screen), !proof.app.isBrowser || proof.document != nil,
              let items = try? Self.contents(source, in: screen),
              items.allSatisfy({ !$0.isVisual && !$0.label.isEmpty && $0.label.utf8.count <= 512 && $0.context.utf8.count <= 512 })
        else { return nil }
        let keys = Self.keys(items, on: screen)
        guard Set(keys).count == keys.count else { return nil }
        self.source = source
        self.anchor = proof
        self.identities = keys
        self.expires = expires
    }

    static let changed = Guidance("I can’t verify the same choices. Ask again in the original window.")
    var detail: ScreenDetail { if case .search = source { .results } else { .window } }
    var count: Int { identities.count }

    func index(_ pick: FollowUp.Pick) -> Int? {
        guard !pick.resultsOnly || detail == .results else { return nil }
        return pick.index(count: count, current: selection) { identities[$0].role }
    }

    func recheck(on screen: Screen, now: ContinuousClock.Instant) throws -> Proposal {
        guard expires > now, WindowProof(screen) == anchor, let index = selection,
              identities.indices.contains(index) else { throw Self.changed }
        let items = try Self.contents(source, in: screen)
        guard identities == Self.keys(items, on: screen) else { throw Self.changed }
        let kind: Click
        switch source {
        case .controls(_, let original, _): kind = original
        case .search: kind = .single
        }
        return Proposal(.click(items[index], kind), on: screen, needsReview: true)
    }
}

/// One verified operation can feed a short follow-up. Only navigational
/// steps are repeatable; never replay insertion, submission, deletion or sharing.
package struct Outcome {
    let window: WindowProof
    let expires: ContinuousClock.Instant
    let repeatable: Command?
    var readAfterReply: String?
    // Only used to prefer a reviewed label over an identically named
    // shortcut. A match is never proof of a control or authority to act.
    var labelHints: Set<Int> = []
    var page: URL? { window.app.isBrowser && window.document?.canBookmark == true ? window.document : nil }

    func scroll(reverse: Bool) throws -> Command {
        guard case .scroll(let direction) = repeatable else { throw Guidance("Which way should I scroll?") }
        let next: Direction = switch direction {
        case .up, .top: reverse ? .down : .up
        case .down, .bottom: reverse ? .up : .down
        case .pageDown: reverse ? .pageUp : .pageDown
        case .pageUp: reverse ? .pageDown : .pageUp
        case .left: reverse ? .right : .left
        case .right: reverse ? .left : .right
        }
        return .scroll(next)
    }

    static func repeatable(_ action: Action) -> Command? {
        switch action {
        case .scroll(let direction, _): .scroll(direction)
        case .key(let key) where [.zoomIn, .zoomOut, .findNext, .findPrevious].contains(key): .key(key)
        default: nil
        }
    }
}
