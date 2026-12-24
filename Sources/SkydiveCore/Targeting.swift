import Foundation

/// Only the selection itself, never a button on that row or a question
/// about a different UI element (for example, a selected tab).
package enum RowReference {
    private static let kinds: Set<Substring> = [
        "entry", "row", "item", "file", "folder", "project", "document", "message", "record", "contact", "task",
        "track", "song", "album", "playlist", "event", "note", "spreadsheet", "thread", "conversation", "attachment"
    ]

    /// A spoken subject can include a determiner and an item type that
    /// aren't printed in the row, as in “the Trip budget spreadsheet”.
    static func title(_ subject: String) -> String {
        var parts = subject.split(separator: " ")[...]
        if parts.count > 1, parts.first == "the" { parts = parts.dropFirst() }
        if parts.count > 1, let last = parts.last, kinds.contains(last) { parts = parts.dropLast() }
        return parts.joined(separator: " ")
    }

    package static func target(_ label: String) -> Bool {
        let words = (label.after("the") ?? label).words.split(separator: " ")
        return (2...3).contains(words.count) && (words.first == "selected" || words.first == "highlighted") && words.last == "row"
    }

    package static func question(_ query: String) -> Bool {
        guard let subject = query.words.after("which", "what")?.before("is selected", "is highlighted", "is currently selected")
        else { return false }
        let terms = subject.split(separator: " ")
        return terms.count <= 2 && terms.last.map(kinds.contains) == true
    }
}

/// A label can be spoken with a role ("the Maps link"). Try the literal
/// first, and never treat a different native role as an exact match.
package struct SpokenLabel {
    let name: String
    let role: String?
    let explicit: Bool

    package init(_ raw: String) {
        let text = raw.after("the actual page", "the") ?? raw
        let suffixes = ["menu item", "text field", "checkbox", "button", "link", "tab", "field",
                        "switch", "toggle", "slider", "dropdown", "row"]
        for kind in suffixes where text.lowercased().hasPrefix(kind + " ") {
            if let caption = text.after(kind)?.after("that says", "named", "called", "labeled", "labelled", "titled") {
                role = kind
                name = caption.unquoted
                explicit = true
                return
            }
        }
        explicit = false
        role = suffixes.first { text.lowercased().hasSuffix(" " + $0) }
        name = (role.map { String(text.dropLast($0.count + 1)).trimmed } ?? text).unquoted
    }

    // A field's label may be outside its actual hit area.
    package var textAlias: String? { role == nil || role == "link" || role == "button" ? name : nil }

    func accepts(_ item: Control) -> Bool {
        switch role {
        case "menu item": item.role == "AXMenuItem"
        case "field", "text field": item.editable
        case "checkbox", "switch", "toggle": item.role == "AXCheckBox" || item.role == "AXSwitch"
        case "slider": item.role == "AXSlider"
        case "dropdown": ["AXPopUpButton", "AXMenuButton", "AXComboBox"].contains(item.role)
        case "button": ["AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton"].contains(item.role)
        case "link": item.role == "AXLink"
        case "row": item.role == "AXRow"
        case "tab": item.role == "AXTab" || item.role == "AXRadioButton"
        default: true
        }
    }
}

struct Targeting {
    let reasoning: any Reasoning
    let workspace: any Workspace
    let app: String

    struct Match {
        let control: Control
        let inferred: Bool
    }

    /// Preserve punctuation and symbols (e.g. “+”, “−”, “C++”) on the exact pass.
    /// Trim articles and role names only when the literal label is absent.
    static func matches(_ raw: String, in controls: [Control], hints: Bool = true, literalOnly: Bool = false) throws -> [Match] {
        let literal = raw.trimmed
        guard !literal.isEmpty, !controls.isEmpty else { return [] }
        if literalOnly {
            return controls.filter { canonical($0.label) == canonical(literal) }
                .map { Match(control: $0, inferred: $0.role == "AXStaticText") }
        }
        let spoken = SpokenLabel(literal)
        var inferred = false
        var found = spoken.explicit ? [] : controls.filter { $0.label.localizedCaseInsensitiveCompare(literal) == .orderedSame }
        // A spoken role distinguishes “Maps link” from a button literally
        // captioned “Maps Link”. A quoted caption has no role to infer.
        if hints, !found.isEmpty, spoken.role != nil {
            let sameRole = controls.filter { spoken.accepts($0) && canonical($0.label) == canonical(spoken.name) }
            if !sameRole.isEmpty { found = sameRole }
        }
        if found.isEmpty {
            let wanted = canonical(spoken.name)
            // Fold each label only once, even in a long phrase with several
            // possible row qualifiers. A whole caption outranks any split.
            let rows = spoken.explicit ? [] : qualifiers(literal)
            var contextual = [Control]()
            var possible = [(item: Control, owner: String, hint: String)]()
            for control in controls where !control.label.isEmpty {
                let title = canonical(control.label)
                if title == wanted, spoken.accepts(control) {
                    found.append(control)
                } else if !rows.isEmpty {
                    for row in rows where row.title == title && row.item.accepts(control) {
                        let owner = canonical(control.context)
                        if NativeContext(control).names(row.context) ||
                            (["the selection", "selection"].contains(row.context) && control.role == "AXMenuItem"
                             && control.inSelectedRow == nil && control.context.isEmpty && !Safety.requiresEvidence(title)) {
                            contextual.append(control)
                            break
                        }
                        if hints { possible.append((control, owner, row.context)) }
                    }
                }
            }
            if found.isEmpty { found = contextual }
            // An abbreviated row can only narrow the named control, never
            // authorize a different button in a seemingly relevant row.
            if found.isEmpty, !possible.isEmpty {
                if !Commands.requiresExactLabel(raw), !Safety.requiresEvidence(raw) {
                    found = possible.filter {
                        ownerKey($0.owner).contains(ownerKey($0.hint)) || $0.owner == RowReference.title($0.hint)
                    }.map(\.item)
                }
                guard !found.isEmpty else {
                    throw Guidance("I couldn’t find that control in the requested row. Include the full row or group name.")
                }
                inferred = true
            }
        }
        if found.count > 1 {
            let interactive = found.filter { $0.role != "AXStaticText" }
            if !interactive.isEmpty { found = interactive }
        }
        return found.map { Match(control: $0, inferred: inferred || $0.role == "AXStaticText") }
    }

    /// “More for Project Atlas” names a control and its containing row.
    /// If two interpretations match, ask instead of picking a preposition.
    private static func qualifiers(_ text: String) -> [(item: SpokenLabel, title: String, context: String)] {
        text.ranges(of: #/(?i) (?:for|in|on|under|next to) /#).compactMap { range in
            let item = SpokenLabel(String(text[..<range.lowerBound]))
            let title = canonical(item.name)
            let context = canonical(String(text[range.upperBound...]).trimmed.unquoted)
            return title.isEmpty || context.isEmpty ? nil : (item, title, context)
        }
    }

    // A menu's trailing ellipsis is optional in speech. Other punctuation is
    // meaningful: C, C++, +, −, file extensions and numbered names stay distinct.
    static func canonical(_ raw: String) -> String {
        var name = raw.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current).trimmed
        if name.count > 1 && name.hasSuffix("…") { name.removeLast() }
        else if name.count > 3 && name.hasSuffix("...") { name.removeLast(3) }
        return name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func exact(_ raw: String, in controls: [Control], literalOnly: Bool = false) throws -> Control? {
        let matches = try matches(raw, in: controls, hints: false, literalOnly: literalOnly)
        guard matches.count < 2 else { throw Guidance("More than one “\(raw)” is visible. Which one do you mean?") }
        return matches.first?.control
    }

    static func single(_ raw: String, in controls: [Control], hints: Bool = true) throws -> Match? {
        let found = try matches(raw, in: controls, hints: hints)
        guard found.count < 2 else { throw Guidance("More than one “\(raw)” is visible. Which one do you mean?") }
        return found.first
    }

    /// Calendars and mail lists commonly abbreviate dates in row titles.
    /// Only expand known date words, not arbitrary prefixes of people's names.
    private static let dateWords: [String: String] = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en")
        let full = calendar.weekdaySymbols + calendar.monthSymbols
        let short = calendar.shortWeekdaySymbols + calendar.shortMonthSymbols
        return Dictionary(uniqueKeysWithValues: zip(full, short).map { ($0.lowercased(), $1.lowercased()) })
    }()

    private static func ownerKey(_ folded: String) -> String {
        let terms = folded.split(separator: " ").map { dateWords[String($0)] ?? String($0) }
        return " " + terms.joined(separator: " ") + " "
    }

    /// A table can precede the toolbar in AX order. Repeated row actions
    /// must not consume all 51 identifiers and hide every distinct action.
    static func shortlist(_ controls: [Control], for phrase: String) -> [Control] {
        let candidates = controls.filter { !$0.label.isEmpty }
        guard candidates.count > 51 else { return candidates }
        let terms = Set(phrase.words.split(separator: " "))
        let ranked = candidates.compactMap { item -> (Control, Int)? in
            let title = Set(item.label.words.split(separator: " "))
            let caption = item.role == "AXStaticText"
            if caption && title.isDisjoint(with: terms) { return nil }
            let matches = title.union(item.context.words.split(separator: " ")).intersection(terms).count
            return (item, matches * 4 + (caption ? 0 : item.context.isEmpty ? 2 : 1))
        }.sorted { $0.1 > $1.1 }
        var seen = [String: Set<String>](), result = [Control]()
        for (item, _) in ranked where seen[item.role, default: []].insert(canonical(item.label)).inserted {
            result.append(item)
            if result.count == 51 { break }
        }
        return result
    }

    func choose(_ phrase: String, from controls: [Control]) async throws -> Match? {
        if let match = try Self.single(phrase, in: controls) { return match }
        return try await suggest(phrase, from: controls)
    }

    func suggest(_ phrase: String, from controls: [Control]) async throws -> Match? {
        guard !SpokenLabel(phrase).explicit, !Commands.requiresExactLabel(phrase) else {
            throw Guidance("I can’t match that full label. Name one control or step at a time.")
        }
        // A name is an identity, not a suggestion. Never trade a direct
        // conversation for a similarly named group (or vice versa).
        let words = " " + phrase.words + " "
        guard !["chat with", "conversation with", "message with", "dm with", "messages with"].contains(where: {
            words.contains(" " + $0 + " ")
        }), Safety.operation(phrase) != .exactOnly else {
            throw Guidance("I couldn’t verify that action. Name the exact control.")
        }
        guard SpokenLabel(phrase).role == nil else {
            throw Guidance("I couldn't verify that control’s name and role.")
        }
        // The model ranks paraphrases of actions, not approximations of
        // identifiers. Do not turn report-8.csv into report-9.csv, even if
        // only a single file is visible or the model is completely certain.
        guard !phrase.contains(where: { $0.isNumber || "_#@".contains($0) }),
              !phrase.contains(#/\w\.\w/#) else {
            throw Guidance("I couldn’t find that exact name or number.")
        }
        let options = Self.shortlist(controls, for: phrase)
        guard !options.isEmpty else { return nil }
        try Task.checkCancellation()
        let pick = try await reasoning.select(phrase, in: app, among: options)
        guard let id = pick.index, options.indices.contains(id), (0.85...1).contains(pick.confidence) else { return nil }
        let control = options[id]
        // A wrong action can score higher than 0.99. Neither the model nor a
        // second, visual guess may introduce an operation not requested.
        guard !["AXRow", "AXCell", "AXIcon", "AXGroup", "AXStaticText"].contains(control.role),
              Safety.compatible(phrase, with: control) else {
            throw Guidance("I couldn’t verify that action. Name the exact control.")
        }
        if Self.qualifiers(phrase).contains(where: { $0.title == Self.canonical(control.label) &&
            !NativeContext(control).names($0.context) }) {
            throw Guidance("I couldn’t verify the requested row or group.")
        }
        // Search can be a way to find an absent item. It is not that item.
        if control.isSearchField || control.acceptsInput(after: .address) || control.label.words == "search" {
            let terms = Set(phrase.words.split(separator: " "))
            guard !terms.isDisjoint(with: ["search", "find", "filter", "query", "look", "address", "url", "omnibox", "location"])
            else { return nil }
        }
        // A representative is not permission to guess a row. Check the full
        // window, including rows omitted from the model's prompt.
        let label = Self.canonical(control.label)
        let duplicates = controls.filter { $0.role == control.role && Self.canonical($0.label) == label }
        if duplicates.count > 1 {
            let request = Self.ownerKey(Self.canonical(phrase))
            let named = duplicates.filter {
                let owner = Self.canonical($0.context)
                return !owner.isEmpty && request.contains(Self.ownerKey(owner))
            }
            guard named.count == 1, named.first == control else {
                throw Guidance("There are several “\(control.label)” controls. Include the row or group name.")
            }
        }
        return Match(control: control, inferred: true)
    }

    enum MenuScope { case none, exact, suggest }

    /// Only after the exact window pass. Prefer named commands (even in
    /// closed menus) to speculative clicks.
    func fallback(_ phrase: String, on screen: Screen, menus: MenuScope = .exact, literalOnly: Bool = false) async throws -> (Match, Screen) {
        if !literalOnly, RowReference.target(phrase) {
            if let row = screen.selectedRow { return (Match(control: row, inferred: true), screen) }
            guard !screen.containsSecrets, let row = try await workspace.visualTarget(named: phrase, on: screen) else {
                throw Guidance("I couldn’t identify one selected row. Name the item instead.")
            }
            return (Match(control: row, inferred: true), screen)
        }
        var current = screen
        if menus != .none {
            let extended = try await workspace.includingMenus(screen)
            guard extended.matchesWindow(of: screen) else {
                throw Guidance("The active window changed. Try again in the intended window.")
            }
            if let item = try Self.exact(phrase, in: extended.controls.filter({ $0.source == .menu }), literalOnly: literalOnly) {
                guard extended.menusComplete else { throw Guidance("I couldn’t verify the full menu.") }
                return (Match(control: item, inferred: false), extended)
            }
            current = extended
        }
        guard !literalOnly else { throw Guidance("I couldn’t find a control named “\(phrase)”.", unmatchedName: true) }
        let options = menus == .suggest && current.menusComplete ? current.controls : current.controls.filter { $0.source != .menu }
        if let selected = try await suggest(phrase, from: options) { return (selected, current) }
        try Task.checkCancellation()
        if !current.containsSecrets, !Safety.requiresEvidence(phrase),
           let visual = try await workspace.visualTarget(named: phrase, on: current) {
            guard Safety.compatible(phrase, with: visual) else {
                throw Guidance("I couldn’t verify that visual control. Name the exact target.")
            }
            return (Match(control: visual, inferred: true), current)
        }
        throw Guidance("I couldn’t find “\(phrase)” in \(screen.app.name). Try the control’s exact name.", unmatchedName: true)
    }
}
