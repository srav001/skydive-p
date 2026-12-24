import Foundation

/// Page-relative language that would be ambiguous in another app. Preserve
/// an explicitly named browser and resolve against the foreground document,
/// not an app launch, a “Forward message” button, or a file called “Zoom”.
package struct PageNavigation: Sendable, Equatable {
    let action: Action
    private let browser: String?

    /// A short clarification must re-establish the readable page, not
    /// fall through to a generic arrow key or an editable field.
    init?(reply: Command) {
        switch reply {
        case .key(let key) where [.nextTab, .previousTab, .back, .forward].contains(key): action = .key(key)
        case .scroll(let direction): action = .scroll(direction, nil)
        default: return nil
        }
        browser = nil
    }

    static func otherTab(_ words: String) -> Bool {
        words.after("go to", "switch to", "move to", "take me to") == "the other tab"
    }

    init?(_ text: String) {
        guard text.utf8.count <= 110 else { return nil }
        var words = text.lowercased().replacingOccurrences(of: "’", with: "'")
        if words.contains("web page") { words = words.replacingOccurrences(of: "web page", with: "webpage") }
        let collective = words.after("can we", "could we")
        if let collective, let direction = Commands.scrollDirection(collective) {
            action = .scroll(direction, nil)
            browser = nil
            return
        }
        var name: String?
        if let split = words.range(of: " in ", options: .backwards) {
            let scope = String(words[split.upperBound...])
            let owner = scope.components(separatedBy: "'s ")
            let app = App.lookupKey(owner[0])
            if owner.count <= 2, App.browserNames.contains(app), !["browser", "web browser"].contains(owner[0]) {
                words = String(words[..<split.lowerBound]) + (owner.count == 2 ? " in the " + owner[1] : "")
                name = app
            }
        }
        guard let action = Self.operation(words, named: name != nil) else { return nil }
        self.action = action
        browser = name
    }

    func matches(_ app: App) -> Bool {
        app.isBrowser && (browser == nil || browser == App.nameKey(app.name))
    }

    static func readable(_ screen: Screen) -> Bool {
        screen.app.isBrowser && !screen.secure && screen.scanComplete && !screen.containsSecrets &&
            screen.documentURL != nil && screen.focused?.editable != true
    }

    func resolve(on screen: Screen) throws -> Action {
        guard matches(screen.app) else {
            throw Guidance("Select a window in \(browser ?? "your browser") first.")
        }
        // Restoring a closed tab targets the browser window, not the
        // document underneath it. A blank tab has no URL. Safety checks
        // the window and requires review for every route to this shortcut.
        guard action == .key(.reopenTab) || Self.readable(screen) else {
            throw Guidance("Select the page in \(browser ?? "your browser") first, outside any text field.")
        }
        return action
    }

    // One exact expression per operation, compiled once. Opposite directions
    // share a grammar, not an embedding or a similarity threshold.
    private struct Rule {
        let pattern: NSRegularExpression
        let key: Shortcut

        init(_ key: Shortcut, _ expression: String) {
            pattern = try! NSRegularExpression(pattern: "\\A(?:" + expression + ")\\z")
            self.key = key
        }
    }

    private static let rules: [Rule] = {
        func zoom(_ sign: String, _ size: String, _ verb: String, _ way: String) -> String {
            let amount = "(?: a notch| a little| a bit| one (?:step|level)| once)?"
            let level = "(?:the )?(?:browser |page )?zoom(?: level)?"
            let page = "(?:this|the) (?:page|webpage|site)"
            return "make (?:(?:the text|everything) on )?\(page) (?:look |appear )?(?:a bit |a little )?\(size)" +
                "|(?:(?:\(verb)|(?:turn|bump) \(way)) \(level)(?: on \(page))?|(?:turn|bump) \(level) \(way)|zoom \(sign) on \(page))" + amount
        }
        func tab(_ direction: String, _ side: String, _ order: String) -> String {
            let change = "(?:show me|show|go to|take me to|move (?:me )?to|switch to|cycle to) (?:the )?"
            let relative = "tab (?:right |just |immediately )?(?:(?:to|on) (?:my |the )?\(side)(?: of this one)?|\(order) (?:this|the current) (?:one|tab))"
            return change + "(?:\(direction) (?:browser )?tab|\(relative))"
        }
        let closed = "(?:most recently|recently|last) closed (?:browser )?tab|(?:last )?tab i (?:just )?(?:closed|shut)"
        return [
            Rule(.address, "(?:highlight|select|focus) (?:the )?(?:current )?(?:url|web address) in the (?:address|location|url) (?:bar|field)"),
            Rule(.address, "(?:put|move|place) (?:the |my )?cursor (?:in|into) (?:the )?(?:address|url|location) field"),
            Rule(.address, "let me (?:type|enter|put)(?: in)? (?:a|an|the) (?:new )?(?:web address|url)"),
            Rule(.zoomIn, zoom("in", "(?:larger|bigger)", "increase", "up")),
            Rule(.zoomOut, zoom("out", "smaller", "decrease|reduce", "down")),
            Rule(.zoomIn, "(?:enlarge|magnify) (?:this|the) (?:web)?page(?: view)?"),
            Rule(.zoomOut, "shrink (?:this|the) (?:web)?page(?: view)?"),
            Rule(.resetZoom, "(?:restore|reset) (?:the )?(?:default (?:browser |page )?|browser |page )zoom(?: level)?"),
            Rule(.resetZoom, "(?:(?:put|set|return) (?:the |this )?(?:page|zoom|page zoom)(?: back)?|back) to (?:(?:its )?(?:normal|actual|original) size|100%|(?:100|a hundred|one hundred) percent)(?: zoom)?"),
            Rule(.nextTab, tab("(?:next|following)", "right", "after")),
            Rule(.previousTab, tab("(?:previous|preceding)", "left", "before")),
            Rule(.reopenTab, "(?:restore|reopen|bring back) (?:my|the) (?:\(closed))|undo closing (?:that|the|my) (?:last )?tab"),
            Rule(.back, "(?:go|move) back(?: one page)? in (?:the |my )?browser history|(?:return|go back|take me back) to the previous (?:webpage|website)"),
            Rule(.back, "(?:return|take me|go back) to the (?:page|site|webpage) i (?:just )?came from"),
            Rule(.forward, "(?:go|move) (?:ahead|forward)(?: one page)? in (?:the |my )?browser history"),
            Rule(.reload, "give (?:this|the) (?:page|tab|site) a (?:refresh|reload)|(?:refresh|reload) (?:what i'm looking at|(?:the|this) (?:website|webpage|site))")
        ]
    }()

    static func historyButton(_ button: String) -> Shortcut? {
        guard let label = button.lowercased().before("button") else { return nil }
        switch label.after("the browser", "browser", "the") ?? label {
        case "back": return .back
        case "forward": return .forward
        default: return nil
        }
    }

    private static func operation(_ words: String, named: Bool) -> Action? {
        // “On this page, …” and “… in the current tab” narrow the
        // destination. Never strip a scope from an arbitrary shortcut.
        if let motion = words.after("on this page,", "on this page", "in this tab,", "in this tab",
                                    "in the current tab,", "in the current tab")
            ?? words.before("on this page", "in this tab", "in the current tab") {
            if let direction = Commands.scrollDirection(motion, onPage: true) { return .scroll(direction, nil) }
            if let key = Shortcut.parse(motion),
               [.back, .forward, .zoomIn, .zoomOut, .resetZoom, .reload].contains(key) { return .key(key) }
        }
        if named || words.hasPrefix("move ") || words.hasPrefix("go ") || words.hasPrefix("take me ") || words.hasPrefix("scroll "),
           let direction = Commands.scrollDirection(words, onPage: true),
           named || Commands.scrollDirection(words) == nil { return .scroll(direction, nil) }
        if named, let address = words.after("select", "focus"), ["the web address", "the url", "the current url"].contains(address) {
            return .key(.address)
        }
        if let button = words.after("hit", "press", "click", "tap"), named || button.contains("browser"),
           let key = historyButton(button) { return .key(key) }
        guard words.contains("tab") || words.contains("page") || words.contains("zoom") ||
              words.contains("site") || words.contains("history") || words.contains("address") ||
              words.contains("url") || words.hasPrefix("refresh ") || words.hasPrefix("reload ") else { return nil }
        if !named, words.hasSuffix(" tab"), let key = Shortcut.parse(words), key == .nextTab || key == .previousTab { return nil }
        let range = NSRange(words.startIndex..., in: words)
        guard let rule = rules.first(where: { $0.pattern.firstMatch(in: words, range: range) != nil }) else { return nil }
        return .key(rule.key)
    }
}
