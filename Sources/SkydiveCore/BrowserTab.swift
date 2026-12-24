import Foundation

/// A browser name describes the destination, never part of the URL or
/// search query. An existing tab is distinct from opening a URL externally.
struct BrowserTab {
    let browser: String?
    let new: Bool

    private init(browser: String, new: Bool) {
        self.browser = browser
        self.new = new
    }

    init?(_ spec: String) {
        let trailing = spec.range(of: " tab in ", options: [.caseInsensitive, .backwards])
        let head: String
        if let trailing { head = String(spec[..<trailing.lowerBound]) }
        else if let prefix = spec.before("tab") { head = prefix }
        else { return nil }
        if trailing == nil, let possessive = head.range(of: #"['’]s "#, options: .regularExpression) {
            let owner = String(head[..<possessive.lowerBound])
            let which = head[possessive.upperBound...].lowercased()
            guard App.browserNames.contains(App.lookupKey(owner)), ["current", "new"].contains(which) else { return nil }
            browser = owner
            new = which == "new"
            return
        }
        let headword = head.after("a", "the", "its") ?? head
        let text = headword.replacingOccurrences(of: #"(?i)^(?:another|separate) (?=new\b)"#, with: "", options: .regularExpression)
        guard let first = text.lowercased().split(separator: " ").first,
              ["new", "brand-new", "fresh", "blank", "another", "current", "this"].contains(first) else { return nil }
        new = first != "this" && first != "current"
        let embedded = text.after(String(first))
        if trailing != nil && embedded != nil && embedded?.words != "browser" { return nil }
        let name = trailing.map { String(spec[$0.upperBound...]) } ?? embedded
        if let name, name.words != "browser" {
            guard App.browserNames.contains(App.lookupKey(name)) else { return nil }
            browser = name
        } else { browser = nil }
    }

    static func suffix(_ text: String) -> (body: String, tab: Self)? {
        let end = text.range(of: " tab in ", options: [.caseInsensitive, .backwards])?.lowerBound ?? text.endIndex
        guard let split = text.range(of: " in ", options: [.caseInsensitive, .backwards], range: text.startIndex..<end),
              let tab = Self(String(text[split.upperBound...])) else { return nil }
        return (String(text[..<split.lowerBound]), tab)
    }

    static func searchScope(_ text: String) -> (body: String, tab: Self)? {
        guard text.lowercased().contains("tab") else { return nil }
        if let target = request(text) ?? text.after("use"), let join = target.range(of: " to ", options: .caseInsensitive),
           let tab = Self(String(target[..<join.lowerBound])), tab.new {
            let search = String(target[join.upperBound...])
            if search.after("search for", "search the web for", "look up", "google") != nil { return (search, tab) }
        }
        let text = text.after("run a web search", "do a web search", "run a search", "do a search")
            .map { "search the web " + $0 } ?? text
        if let scope = suffix(text) { return scope }
        guard let split = text.range(of: " for ", options: .caseInsensitive),
              let (verb, tab) = suffix(String(text[..<split.lowerBound])) else { return nil }
        if let browser = verb.after("search"), App.browserNames.contains(App.lookupKey(browser)), tab.browser == nil {
            return ("search for " + text[split.upperBound...], Self(browser: browser, new: tab.new))
        }
        guard ["search", "search the web", "search online", "look"].contains(verb.words) else { return nil }
        return (verb + " for " + text[split.upperBound...], tab)
    }

    /// Exclusions are meaningful only if the requested tab is explicit.
    /// The caller also validates the entire remaining operation.
    static func preserving(_ text: String) -> (prefix: [Command], body: String, new: Bool)? {
        if let task = text.before("not an existing one", "not the current tab", "not this tab") {
            return ([], task.trimmingCharacters(in: CharacterSet(charactersIn: ",")), true)
        }
        if let task = text.before("not a new tab", "not another tab", "not a new one") {
            let request = task.trimmingCharacters(in: CharacterSet(charactersIn: ","))
            guard searchScope(request)?.tab.new == false else { return nil }
            return ([], request, false)
        }
        guard let body = text.after("keep", "leave"), let join = body.range(of: " and ", options: .caseInsensitive),
              let page = String(body[..<join.lowerBound]).before("open", "as it is", "alone", "unchanged"),
              let object = page.after("this", "the current", "my current") else { return nil }
        var prefix = [Command]()
        if let app = object.before("tab", "page"), App.browserNames.contains(App.lookupKey(app)) {
            prefix.append(.open(app))
        } else if !["tab", "page"].contains(object.words) { return nil }
        let action = String(body[join.upperBound...])
        if let task = action.after("open another one to", "open a new one to", "open a new tab to", "open another tab to") {
            return (prefix + [.key(.newTab)], task, true)
        }
        return (prefix, action, true)
    }

    func steps(after prior: [Command]) -> [Command] {
        if let browser { return [.open(browser)] + (new ? [.key(.newTab)] : []) }
        if !new { return [] }
        let previous = prior.last { if case .open = $0 { true } else { false } }
        if case .open(let name, _) = previous, App.browserNames.contains(App.lookupKey(name)) {
            return [.key(.newTab)]
        }
        return [.open("Ardia"), .key(.newTab)]
    }

    private static func request(_ text: String) -> String? {
        text.after("open up", "open", "make", "create", "start", "add", "give me", "go straight to", "go to", "navigate to", "visit", "take me to", "load",
                   "pull up", "i'd like", "i’d like", "i want", "i need")
    }

    static func navigation(_ text: String, after prior: [Command]) throws -> [Command]? {
        guard text.lowercased().contains("tab") else { return nil }
        if let context = text.after("in"), let tab = Self(context), tab.new {
            return tab.steps(after: prior)
        }
        let object = request(text)
        guard let target = object ?? (text.after("a", "another") == nil ? nil : text) else { return nil }
        if let tab = Self(target), tab.new {
            if tab.browser != nil || target.words.hasSuffix("browser tab") { return tab.steps(after: prior) }
            // An unqualified tab belongs to the current browser, including
            // a browser explicitly opened by the preceding step.
            if text.after("open up", "open", "make", "create", "start", "add", "give me") != nil { return [.key(.newTab)] }
        }
        var context = suffix(target)
        if let split = target.range(of: #" (?i:at|with|for) "#, options: .regularExpression),
           let tab = Self(String(target[..<split.lowerBound])) {
            context = (String(target[split.upperBound...]), tab)
        }
        guard let (address, tab) = context else { return nil }
        var start = tab.steps(after: prior)
        var site = address
        if let split = site.range(of: " in ", options: [.caseInsensitive, .backwards]) {
            let browser = String(site[split.upperBound...])
            guard App.browserNames.contains(App.lookupKey(browser)), tab.browser == nil else {
                throw Guidance("Choose one browser for that address.")
            }
            start = [.open(browser)] + (tab.new ? [.key(.newTab)] : [])
            site = String(site[..<split.lowerBound])
        }
        guard let url = Planner.webURL(site.unquoted) else { throw Guidance("Give a complete web address for that tab.") }
        return start + [.key(.address), .type(url.absoluteString, field: nil), .key(.enter)]
    }
}
