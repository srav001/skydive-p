import Foundation

/// Parse the object independently of the verb. An action label, an item's
/// name, its native role, its container and the sender are different slots.
/// Every supplied slot must be supported by the *same* native candidate.
struct NamedScope: Equatable, Sendable {
    private enum Kind: String, CaseIterable {
        case tabGroup = "tab group", groupChat = "group chat", direct = "direct conversation"
        case note, album, playlist, track, song, list, tab, folder, file, pdf, photo, message, email, conversation, chat
        case entry, reminder, section
    }
    private enum Role { case row, action, checkbox, button, menu }
    private let role: Role
    private var kind: Kind?
    private let title: String
    private var location: String?
    private var sender: String?
    private var recipient: String?
    private var category: String?
    var isAddressedRow: Bool { role == .row && title.isEmpty }

    private init?(_ phrase: String, role: Role) {
        self.role = role
        var text = phrase.after("just the", "only the", "the", "my") ?? phrase
        // An address identifies a row by its native fields, not by a
        // similar-looking subject or a person anywhere else in the row.
        if let route = text.after("message", "email", "mail", "transfer", "shipment") {
            if let person = route.after("addressed to", "sent to", "to") { recipient = person }
            if let path = route.after("going from", "sent from", "from") {
                let stops = path.components(separatedBy: " to ")
                guard stops.count <= 2 else { return nil }
                sender = stops[0]
                if stops.count == 2 { recipient = stops[1] }
            }
            if sender != nil || recipient != nil {
                guard [sender, recipient].compactMap({ $0 }).allSatisfy(Self.valid) else { return nil }
                title = ""
                return
            }
        }
        if let destination = text.after("alias that points to", "alias to") {
            guard Self.valid(destination) else { return nil }
            category = "alias to " + destination
            title = ""
            return
        }
        // Split from the outside in. An ordinary “in” in a title isn't a
        // scope marker unless followed by a named native container.
        for separator in [" in ", " on ", " using ", " under ", " by "] {
            guard let range = text.range(of: separator, options: .backwards) else { continue }
            let suffix = String(text[range.upperBound...])
            let place = suffix.after("the", "this", "my") ?? suffix
            if let artist = place.after("artist"), separator == " by " {
                guard Self.valid(artist) else { return nil }
                category = "artist: " + artist
                text = String(text[..<range.lowerBound])
                break
            }
            let containers = ["folder", "list", "group", "section", "album", "playlist", "mailbox", "account", "chat", "project"]
            guard separator == " under " || ["sidebar", "toolbar", "recently deleted", "favorites"].contains(place) ||
                    containers.contains(where: { place.hasSuffix(" " + $0) }) else { continue }
            location = place.before("section") ?? place
            text = String(text[..<range.lowerBound])
            break
        }
        if let range = text.range(of: " from ", options: .backwards) {
            let suffix = String(text[range.upperBound...])
            if suffix == "recently deleted" { location = suffix }
            else {
                guard Self.valid(suffix) else { return nil }
                sender = suffix
            }
            let head = String(text[..<range.lowerBound])
            text = (head.before("the one") ?? head).trimmingCharacters(in: CharacterSet(charactersIn: ","))
        }
        if let name = text.after("chat with", "conversation with") {
            if let one = name.before("the direct conversation") {
                kind = .direct
                text = one.trimmingCharacters(in: CharacterSet(charactersIn: ","))
            } else { kind = .chat; text = name }
        } else if let draft = text.after("sticky-note draft", "sticky note", "note draft")?.after("named", "called", "titled") {
            kind = .note
            text = draft
        } else {
            for noun in Kind.allCases {
                if let rest = text.after(noun.rawValue) {
                    if let name = rest.after("called", "named", "labeled", "labelled", "titled", "saying") {
                        kind = noun
                        text = name
                        break
                    }
                    if phrase != text || category != nil {
                        kind = noun
                        text = noun == .reminder ? (rest.after("to") ?? rest) : rest
                        break
                    }
                }
                if noun != .reminder, let name = text.before(noun.rawValue) {
                    kind = noun
                    text = name
                    break
                }
            }
            if kind == nil, let split = text.firstRange(of: #/ (?:called|named|titled) /#) {
                category = String(text[..<split.lowerBound])
                text = String(text[split.upperBound...])
            }
        }
        guard Self.valid(text), !["button", "link", "checkbox", "menu item", "menu"].contains(text),
              text.before("button", "link", "checkbox", "menu item", "menu") == nil,
              let end = text.split(separator: " ").last, !["the", "a", "this", "my", "in", "on", "from", "under", "for"].contains(end),
              sender == nil || !Kind.allCases.contains(where: { $0.rawValue == text }) else { return nil }
        if role == .row, kind == .tab, ["new", "a new", "next", "previous", "last", "first", "recently closed"].contains(text) {
            return nil
        }
        title = text
    }

    private static func valid(_ name: String) -> Bool {
        let tokens = name.split(separator: " ")
        guard (1...9).contains(tokens.count), !name.isEmpty,
              name.allSatisfy({ $0.isLetter || $0.isNumber || " .'-’_&:#()".contains($0) }),
              !Commands.constrained(name), !Safety.sensitiveLabel(name) else { return false }
        return Set(tokens).isDisjoint(with: ["this", "that", "it", "them", "selected", "current", "active", "all",
            "every", "other", "others", "another", "everything", "everyone", "alone", "entire", "whole",
            "only", "just", "not", "or", "and", "then", "except", "but", "without", "instead", "please"])
    }

    func accepts(_ item: Control, on screen: Screen, facts: NativeContext) -> Bool {
        if let location, !facts.names(location) {
            guard kind == .message, let chat = location.before("chat"), facts.names(chat) else { return false }
        }
        if let sender, !facts.from(sender) { return false }
        if let recipient, !facts.to(recipient) { return false }
        if let category, !facts.fields.contains(category) { return false }
        let context = " " + item.context.words + " "
        func has(_ word: String) -> Bool { context.contains(" " + word + " ") }
        if role == .row {
            guard item.role == "AXRow" || screen.app.bundle == "com.apple.finder" && ["AXCell", "AXIcon"].contains(item.role) else { return false }
            if title.isEmpty { return sender != nil || recipient != nil || category != nil }
            switch kind {
            case .folder:
                return has("folder") || has("folders") ||
                    (["com.apple.finder", "com.apple.Notes"].contains(screen.app.bundle) && location != nil
                     && !has("document") && !has("files") && !has("file row") && !has("note") && !has("notes"))
            case .file, .pdf:
                return (has("file list") || has("files") || has("document") ||
                    screen.app.bundle == "com.apple.finder" && item.label.contains("."))
                    && !has("folder") && !has("sidebar")
            case .entry: return true
            case .note: return has("note") || has("notes") || screen.app.bundle == "com.apple.Notes" && !has("folders") && !has("folder")
            case .track, .song: return has("track") || has("song") || has("tracks") || has("songs") || category?.hasPrefix("artist: ") == true
            case .list: return has("lists") || (screen.app.bundle.lowercased() == "com.apple.reminders" && has("sidebar"))
            case .message, .email: return sender != nil || has("messages") || has("inbox") || has("mail")
            case .chat, .conversation: return screen.app.bundle == "com.apple.MobileSMS" || has("chat") || has("conversation")
            case .direct: return !has("group") && (has("direct") || has("one to one"))
            case .groupChat: return has("group")
            case .none: return location != nil
            case .some(let kind): return has(kind.rawValue) || has(kind.rawValue + "s")
            }
        }
        switch role {
        case .button: guard item.role == "AXButton" else { return false }
        case .menu: guard item.role == "AXMenuItem" else { return false }
        case .checkbox: guard item.role == "AXCheckBox" else { return false }
        case .action: guard ["AXButton", "AXMenuItem", "AXMenuButton"].contains(item.role) else { return false }
        case .row: return false
        }
        if title.isEmpty { return sender != nil || recipient != nil }
        if kind == .direct && (!has("direct") || has("group")) { return false }
        if kind == .groupChat && !has("group") { return false }
        if kind == .tab && !has("tab") { return false }
        if kind == .message, let location, location.hasSuffix(" chat") {
            return facts.fields.contains { $0.after("message:") == title }
        }
        let kinds: [String]?
        switch kind {
        case .none: kinds = nil
        case .direct, .chat, .groupChat, .conversation: kinds = ["chat", "conversation", "group chat"]
        case .message, .email: kinds = ["email", "message", "thread"]
        case .track, .song: kinds = ["song", "track"]
        case .photo: kinds = ["picture", "photo"]
        case .some(let value): kinds = [value.rawValue]
        }
        return facts.subject(title, kinds: kinds)
    }

    /// The grammar below only consumes a *named* object. Broad or current
    /// scopes (all tabs, the selected message) use their own closed rules.
    static func parse(_ raw: String) -> ControlIntent? {
        let original = Targeting.canonical(raw)
        let guide = original.after("where is", "which button", "which option", "which control", "show me", "point to", "point me to")
        let action = guide ?? original
        let verb = action.after("click on", "click", "use", "select", "choose", "point out", "press", "activate") ?? action
        var clause = verb.after("the option that", "the control for", "the button that", "the") ?? verb
        clause = clause.after("would") ?? clause
        let opens = original.after("open", "go to", "switch to") != nil
        func result(_ names: [String], _ scope: NamedScope, open: Bool = false) -> ControlIntent {
            ControlIntent(names: names, target: .named(scope), opens: open, guide: guide != nil && !open)
        }
        func named(_ value: String, _ labels: String..., role: Role = .action) -> ControlIntent? {
            guard let subject = NamedScope(value, role: role) else { return nil }
            return result(labels, subject)
        }

        if let comma = action.range(of: ", "), let owner = String(action[..<comma.lowerBound]).after("in the row for", "in", "for"),
           let command = String(action[comma.upperBound...]).after("click", "press", "choose", "select") {
            let caption = SpokenLabel(command)
            guard Self.valid(caption.name), caption.role == nil || caption.role == "button" else { return nil }
            return named(owner, caption.name, role: caption.role == "button" ? .button : .action)
        }
        let roles = ["button": "AXButton", "link": "AXLink", "menu item": "AXMenuItem"]
        if action.hasPrefix("activate ") || verb != action && verb.contains(", not ") {
            let pieces = verb.components(separatedBy: ", not ").map(SpokenLabel.init)
            let first = pieces[0]
            if let role = roles[first.role ?? ""], Self.valid(first.name),
               pieces.count == 1 || pieces.count == 2 && first.name == pieces[1].name &&
                roles[pieces[1].role ?? ""] != nil && first.role != pieces[1].role {
                return ControlIntent(names: [first.name], target: .role(role), guide: guide != nil)
            }
        }

        let openIt = clause.before("and open it")
        let selected = action.after("select", "choose")
        if var value = (openIt ?? clause).after("open", "opens", "switch to", "go to") ?? (openIt != nil ? openIt : selected) {
            // A tab destination belongs to the browser grammar, not to
            // the name of an existing row or tab.
            if opens, BrowserTab.suffix(value) != nil { return nil }
            // A bare “switch to X” is the app grammar, including spoken
            // names which may themselves end in “List” or “Album”.
            if value.after("the", "my") == nil,
               clause.hasPrefix("switch to ") || (clause.hasPrefix("open ") &&
                !value.contains(#/ (?:named|called|titled|under|in|using) /#)) { return nil }
            if let range = value.range(of: ", not ") {
                let contrast = String(value[range.upperBound...])
                guard contrast == "the sidebar favorite" || contrast == "the track of the same name" ||
                        contrast.hasSuffix(" button") else { return nil }
                value = String(value[..<range.lowerBound])
            }
            if let item = NamedScope(value, role: .row), item.kind != nil || item.isAddressedRow || item.location != nil && selected == nil {
                if item.isAddressedRow { return result([], item, open: opens) }
                if selected != nil && item.sender != nil { return nil }
                if item.kind == .folder, item.location == nil, FinderFolder.allCases.contains(where: {
                    App.nameKey($0.rawValue) == item.title
                }) { return nil }
                let caption = item.kind == .pdf && !item.title.hasSuffix(".pdf") ? item.title + ".pdf" : item.title
                return result([caption], item, open: opens || openIt != nil)
            }
        }

        // Native “verb [button/option] for <title>” requests keep the
        // spoken role. A checkbox is not a neighbouring Delete menu item.
        if let range = clause.range(of: " for ") {
            let head = String(clause[..<range.lowerBound])
            let value = String(clause[range.upperBound...])
            let caption = head.before("button", "option", "menu item") ?? head
            if caption == "checkbox" { return named(value, "complete", "mark as completed", role: .checkbox) }
            if ["reply", "reply all", "forward", "pin note", "get info", "archive", "rename", "close tab", "details", "open"].contains(caption) {
                return named(value, caption, role: head.hasSuffix(" button") ? .button :
                    head.hasSuffix(" menu item") ? .menu : .action)
            }
        }
        if let part = clause.after("reply all to", "reply to everyone on", "reply to all on") {
            return named(part, "reply all", "reply to all")
        }
        if let value = clause.after("reply", "respond") {
            let privateOnly = value.after("privately", "only", "just") ?? value
            if let title = privateOnly.after("to the sender of", "to the person who sent", "to the author of") {
                let name = title.before("not everybody", "not everyone", "not all") ?? title
                return named(name.trimmingCharacters(in: CharacterSet(charactersIn: ",")), "reply", "reply to sender")
            }
        }
        if let name = clause.after("forward", "open a forward for", "open forward for") {
            return named(name, "forward", "forward message")
        }
        if let name = clause.after("archive", "archives") {
            return named(name.before("without deleting it", "without trashing it") ?? name, "archive", "archive message")
        }
        if let name = clause.after("change the filename of", "change the name of", "change the title of", "rename") { return named(name, "rename") }
        if let value = clause.after("move", "moves", "put", "send") {
            let what = value.before("without deleting it immediately", "without deleting it permanently") ?? value
            if let item = what.before("to trash", "in the trash", "to the trash", "into the trash") {
                return named(item, "move to trash", "delete")
            }
        }
        if let value = clause.after("close", "shut"), let item = NamedScope(value, role: .action), item.kind == .tab {
            return result(["close tab"], item)
        }
        if let keep = clause.after("keep", "leave"),
           let name = keep.before("and close its neighbors", "and close the others", "and close all other tabs",
                                  "open and shut the other tabs in this window", "open and close the other tabs"),
           let item = NamedScope(name, role: .action), item.kind == .tab {
            return result(["close other tabs"], item)
        }
        if let value = clause.after("recover", "restore"), let item = NamedScope(value, role: .action),
           item.location == "recently deleted" { return result(["recover", "restore"], item) }
        if let value = clause.after("remove", "take", "drop"),
           let from = value.range(of: " out of ") ?? value.range(of: " from "),
           var item = NamedScope(String(value[..<from.lowerBound]), role: .action) {
            let tail = String(value[from.upperBound...])
            let place = tail.before("only", "but leave it in the library", "but keep it in my library") ?? tail
            item.location = ["this album", "this playlist"].contains(place) ? nil : place.after("the") ?? place
            if place.hasSuffix(" album") { return result(["remove from album", "remove 1 photo from album"], item) }
            if place.hasSuffix(" playlist") { return result(["remove from playlist"], item) }
        }
        if let value = clause.after("remove the download for", "remove the download of", "clear the downloaded copy of") {
            let name = value.before("but keep the track in my library", "but keep it in icloud") ?? value
            return named(name.trimmingCharacters(in: CharacterSet(charactersIn: ",")), "remove download")
        }
        if let value = clause.after("mark", "check off") {
            let title = value.replacingOccurrences(of: " as done in ", with: " in ")
                .replacingOccurrences(of: " complete in ", with: " in ")
            if title != value || clause.hasPrefix("check off ") {
                return named(title, "complete", "mark as completed", role: .checkbox)
            }
        }
        guard let split = clause.firstIndex(of: " ") else { return nil }
        let operation = String(clause[..<split])
        var object = String(clause[clause.index(after: split)...])
        if operation == "quiet" || operation == "mute" { object = object.before("without deleting it") ?? object }
        if operation == "delete", let name = object.before("not the whole folder") {
            object = name.trimmingCharacters(in: CharacterSet(charactersIn: ","))
        }
        guard let item = NamedScope(object, role: .action) else { return nil }
        let labels: [String]
        switch (operation, item.kind) {
        case ("delete", .message): labels = ["delete message"]
        case ("delete", .chat), ("delete", .conversation), ("delete", .direct): labels = ["delete conversation"]
        case ("delete", .note): labels = ["delete note"]
        case ("delete", .none) where item.sender != nil: labels = ["delete", "move to trash"]
        case ("pin", .note): labels = ["pin note", "pin"]
        case ("play", .album), ("play", .track), ("play", .song), ("play", .playlist): labels = ["play"]
        case ("flag", _) where item.sender != nil || item.recipient != nil: labels = ["flag", "flag message"]
        case ("favorite", .track), ("favorite", .photo), ("favourite", .track), ("favourite", .photo):
            labels = ["favorite", "favourite"]
        case ("expand", _), ("collapse", _), ("pause", _): labels = [operation]
        case ("close", _) where item.location != nil: labels = ["close"]
        case ("lock", .note): labels = ["lock note"]
        case ("pin", .tab): labels = ["pin tab"]
        case ("mute", .tab): labels = ["mute tab"]
        case ("pin", .chat), ("pin", .conversation): labels = ["pin", "pin conversation"]
        case ("mute", .chat), ("quiet", .chat), ("muting", .groupChat): labels = ["hide alerts", "mute conversation"]
        default: return nil
        }
        return result(labels, item)
    }
}
