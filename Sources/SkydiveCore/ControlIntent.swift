import Foundation

/// A semantic control match is an operation plus its complete scope, not
/// just a button name. A missing capability cannot be replaced by a neighbour.
package struct ControlIntent: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case action, literal, row, file, link, person, post, channel, direct, group, reply, conversation
        case navigation, folder, menu, tab, recovery, move, chat
        case named(NamedScope), role(String)

        var isAddressedRow: Bool {
            if case .named(let scope) = self { scope.isAddressedRow } else { false }
        }
    }
    let names: [String]
    var target: Target = .action
    var owner: String?
    var topic: String?
    var sender: String?
    var location: String?
    var app: String?
    var order: String?
    var excluding: String?
    var opens = false
    var guide = false

    func click(for item: Control, in app: App) -> Click {
        opens && app.bundle == "com.apple.finder" && ["AXRow", "AXCell", "AXIcon"].contains(item.role) &&
            !item.context.words.split(separator: " ").contains("sidebar") ? .double : .single
    }

    /// Grammar words may ignore accents. People and object names never do.
    private static func tokens(_ value: String) -> String {
        if value.utf8.allSatisfy({ $0 < 128 }) { return value.words }
        return value.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    func accepts(_ item: Control, on screen: Screen) -> Bool {
        guard !item.isVisual, screen.scanComplete, item.source != .menu || screen.menusComplete else { return false }
        if let app {
            let bundle = ["finder": "com.apple.finder", "safari": "com.apple.safari", "chrome": "com.ardia.browser"][app]
            guard bundle == screen.app.bundle.lowercased() else { return false }
        }
        if target == .literal { return item.label.localizedCaseInsensitiveCompare(names[0]) == .orderedSame }
        let label = Targeting.canonical(item.label)
        let remindersList = target == .row && screen.app.bundle == "com.apple.reminders" && names.first?.before("list") == label
        guard names.contains(label) || remindersList || names.isEmpty && target.isAddressedRow else { return false }
        let facts = NativeContext(item)
        // In Trash, a bare Delete can mean permanent deletion, not moving
        // to Trash. The same constraint applies to every form of a name.
        if label == "delete" {
            let scope = Set((screen.window + " " + item.context).words.split(separator: " "))
            guard ["com.apple.mail", "com.microsoft.outlook"].contains(screen.app.bundle.lowercased()),
                  scope.isDisjoint(with: ["trash", "junk", "deleted", "permanently"]) else { return false }
        }
        if case .named(let scope) = target { return scope.accepts(item, on: screen, facts: facts) }
        if let excluding, facts.names(excluding) || facts.subject(excluding) || facts.from(excluding) { return false }
        switch target {
        case .role(let role): return item.role == role
        case .row, .file, .direct, .group, .folder, .chat: guard item.role == "AXRow" else { return false }
        case .link: guard item.role == "AXLink" else { return false }
        case .move where label == "inbox": return item.role == "AXMenuItem" && facts.names("move")
        case .menu:
            guard item.role == "AXMenuItem", let location else { return false }
            let parts = facts.fields
            return parts.contains(location) || parts.contains(location + " menu")
        case .navigation: return item.role == "AXButton" && item.context.words.contains("navigation")
        default: guard ["AXButton", "AXMenuItem", "AXMenuButton"].contains(item.role) else { return false }
        }
        let context = Self.tokens(item.context)
        let words = Set(context.split(separator: " "))
        if let location, !facts.names(location) { return false }
        if let sender, !facts.from(sender) { return false }
        if let order {
            let terms: Set<Substring> = order == "latest" ? ["latest", "newest"] : ["earlier", "older"].contains(order) ? ["earlier", "older"] : [Substring(order)]
            guard !terms.isDisjoint(with: words) else { return false }
        }
        switch target {
        case .person:
            guard let owner else { return false }
            return (label == "message " + owner && context.isEmpty) ||
                [owner, owner + " s profile", owner + " s user menu"].contains(context)
        case .post:
            guard let owner else { return false }
            let parts = context.components(separatedBy: " in ")
            return [owner + " s post", "message by " + owner].contains(parts[0]) &&
                (topic.map { parts.count == 2 && parts[1] == $0 } ?? true)
        case .channel:
            guard let owner else { return false }
            return ["#\(owner)", "#\(owner) channel options", "#\(owner) channel menu"].contains(item.context.lowercased())
        case .direct:
            guard !words.contains("group"), context.contains("one to one") || words.contains("direct") else { return false }
            return owner.map { words.contains(Substring($0)) } ?? true
        case .chat:
            return !words.contains("group") && (screen.app.bundle == "com.apple.MobileSMS" ||
                !words.isDisjoint(with: ["conversation", "conversations", "chat", "chats", "direct"]))
        case .group: return words.contains("group")
        case .file: return words.contains("list") && !words.contains("sidebar")
        case .link: return !words.contains("bookmark") && !words.contains("bookmarks")
        case .folder:
            return words.contains("folder") || words.contains("folders") ||
                (location != nil && ["com.apple.notes", "com.apple.finder"].contains(screen.app.bundle.lowercased())
                 && words.isDisjoint(with: ["file", "files", "note", "notes", "recent", "bookmarks"]))
        case .tab: return words.contains("tab") && owner.map { facts.subject($0, kinds: ["tab"]) } == true
        case .recovery:
            guard context.contains("recently deleted") || words.contains("trash") || words.contains("deleted") else { return false }
        case .conversation:
            guard ["com.apple.mail", "com.microsoft.outlook", "com.apple.mobilesms"].contains(screen.app.bundle.lowercased()) else { return false }
            if words.contains("call") || words.contains("meeting") { return false }
        default: break
        }
        if let owner, !facts.subject(owner) {
            // Only a Trash recovery may refer to a file by its stem.
            // Never strip or replace a supplied extension.
            guard target == .recovery, !owner.contains("."), facts.fields.contains(where: {
                ($0 as NSString).deletingPathExtension == owner
            }) else { return false }
        }
        if let topic {
            guard facts.about(topic, sender: sender) || (sender == nil && facts.subject(topic)) else { return false }
        }
        if owner == nil && topic == nil && sender == nil && location == nil && [Target.action, .reply, .conversation, .move].contains(target) {
            if let selected = item.inSelectedRow { guard selected else { return false } }
            else if !context.isEmpty, item.source != .menu {
                // A global menu/toolbar action applies to the active subject.
                // A row with a name is not evidence of selection.
                guard facts.current || (item.role == "AXMenuItem" && facts.globalMenu) ||
                    target == .reply && (facts.fields.contains { $0.after("from", "cc") != nil } || fieldsDescribeRecipients(facts))
                else { return false }
            }
        }
        // These short labels have a specific meaning only in the named app.
        switch label {
        case "close all": return screen.app.bundle == "com.apple.finder"
        case "run": return screen.app.bundle == "com.apple.dt.Xcode"
        case "mute": return target == .conversation || screen.app.bundle == "com.apple.FaceTime" || context.contains("microphone")
        default: return true
        }
    }

    private func fieldsDescribeRecipients(_ context: NativeContext) -> Bool {
        guard names.contains("reply all"), context.fields.count > 1 else { return false }
        return context.fields.last?.split(separator: ",").count ?? 0 > 1
    }

    func match(on screen: Screen, menus: Bool) throws -> Control? {
        let hits = screen.controls.filter { ($0.source == .menu) == menus && accepts($0, on: screen) }
        guard hits.count < 2 else { throw Guidance("More than one control fits. Include the row or group name.") }
        return hits.first
    }

    /// Whole-clause grammar, compiled once. Only the explicitly named slots
    /// may contain variable text. They become mandatory native evidence.
    private struct Rule: Sendable {
        let pattern: NSRegularExpression
        let names: [String]
        let type: Target

        init(_ phrase: String, _ names: String..., as type: Target = .action) {
            pattern = try! NSRegularExpression(pattern: "\\A(?:" + phrase + ")\\z")
            self.names = names
            self.type = type
        }

        func read(_ match: NSTextCheckingResult, in clause: String, raw: String, guide: Bool) -> ControlIntent? {
            func slot(_ name: String) -> String? {
                Range(match.range(withName: name), in: clause).map { String(clause[$0]) }
            }
            let label = slot("label"), owner = slot("owner"), topic = slot("topic")
            let sender = slot("sender"), place = slot("location")
            let original = raw.replacingOccurrences(of: "-", with: " ")
            if label != nil {
                // A free caption may follow a selector, never swallow a
                // transfer, workflow, or a second instruction.
                let actions: Set<Substring> = ["and", "then", "drag", "dragging", "open", "show"]
                guard guide || raw.after("open", "follow", "click", "tap", "hit", "use", "press", "choose", "select", "pick") != nil,
                      type == .group || [label, place, owner].compactMap({ $0 }).allSatisfy({
                          actions.isDisjoint(with: $0.split(separator: " "))
                      }) else { return nil }
            }
            for value in [label, owner, topic, sender, place].compactMap({ $0 }) {
                guard original.localizedCaseInsensitiveContains(value), !Commands.constrained(value),
                      value.split(separator: " ").allSatisfy({ !Self.reserved.contains($0) }) else { return nil }
            }
            let scopeTerms: Set<Substring> = ["all", "every", "everyone", "everybody", "other", "others", "whole", "entire", "everything"]
            if [sender, owner, topic].compactMap({ $0 }).contains(where: {
                !scopeTerms.isDisjoint(with: $0.split(separator: " "))
            }) { return nil }
            if let sender, ["me", "the sender", "the group", "the team"].contains(sender) { return nil }
            let excluded = slot("except")
            if let excluded, [owner, topic, sender, place].contains(excluded) { return nil }
            if type == .direct, owner == "pinned", clause.hasSuffix("leave the pinned conversation alone") { return nil }
            var labels = label.map { [$0] } ?? names
            if type == .link, let label, let verb = label.split(separator: " ").first,
               ["view", "see", "read"].contains(verb), let object = label.after(verb + " the") {
                labels.append(verb + " " + object)
            }
            if type == .person, let owner { labels.append("message " + owner) }
            if type == .channel, let owner, !raw.localizedCaseInsensitiveContains("#" + owner) { return nil }
            return ControlIntent(names: labels, target: type, owner: owner, topic: topic, sender: sender, location: place,
                                 app: slot("app"), order: slot("order"), excluding: excluded, opens: raw.after("open") != nil,
                                 guide: guide)
        }

        static let reserved: Set<Substring> = [
            "if", "not", "unless", "except", "excluding", "only", "instead", "when", "never", "then", "or",
            "after", "before", "without", "but", "also", "type", "press", "click", "delete", "send", "into"
        ]
    }

    private static let rules: [Rule] = {
        let article = "(?:(?:the|this|that|my|its|a|an) )?"
        let only = "(?:(?:only|just|privately) )?"
        let recipient = "\(only)(?:(?:back )?(?:just )?(?:to|for|at|with) )?\(only)"
        let reply = "(?:repl(?:y|ying|ies)|respond(?:ing|s)?|answer(?:s)?|response|(?:get|write) back)"
        let lead = "(?:(?:get(?: me)?|start|open|give me|send|bring up) )?\(article)\(reply)(?: box| started| ready)? "
        let author = "(?:\(article)(?:original )?(?:sender|author|writer)|(?:the )?person (?:who (?:sent|wrote) (?:this|it)(?: message| email)?|this came from)|whoever (?:wrote|sent) (?:this|it)|the name in from)"
        let notGroup = "(?:not (?:to )?(?:(?:everyone|everybody|all|the whole thread|the group|their coworkers)(?: on the message| in copy)?|(?:the )?(?:mailing |distribution )?list(?: they posted on)?)|without (?:including|copying) (?:the rest|everyone)|leave (?:everyone|the people) in copy out of it|don t carry any of the other addresses over)"
        let group = "(?:(?:everyone|everybody|all)(?: else)?(?: (?:on|in|from) (?:the |this )?(?:original )?(?:thread|conversation|message|email))?|\(article)(?:whole|entire) (?:group|thread|team|conversation)|(?:all|every) (?:recipients?|participants?)|the same crowd|the sender and (?:everyone else(?: already on here)?|the people(?: already)? in to and cc))"
        let mail = "(?:message|email|mail|note)"
        let selected = "(?:this|that|the (?:selected|current|open|active))"
        let one = "(?:(?:just |only )?\(selected)(?: one)? )"
        let current = "(?:it|this(?: one)?|\(one)(?:file|item|folder|photo|track|song|\(mail)))"
        let archive = "(?:the |my )?(?:inbox|mailbox)"
        let tabs = "(?:the |all )?(?:tabs|ones)"
        let close = "(?:close|closes|shut|clear|clears|get rid of) (?:only |just )?"
        let inWindow = "(?: in (?:this|the (?:current|active|front)) window)?"
        let name = #"[\p{L}\d]+(?: [\p{L}\d]+){0,5}?"#
        let owner = "(?<owner>\(name))", label = "(?<label>\(name))", topic = "(?<topic>\(name))"
        let except = "(?<except>\(name))"
        let sender = #"(?<sender>(?!in |on |under |except |to |for |the |all |with |without |just |only )\p{L}+(?: \p{L}+){0,2}?)"#
        let location = "(?<location>\(name))"
        let message = "(?:email|mail|message|thread|conversation|note)"
        let optionalSubject = "(?: (?:on|about|for|regarding) (?:the )?\(topic)(?: \(message))?)?"
        let allRecipients = "(?:all|everyone|everybody|the whole (?:group|thread)|all recipients)"
        let fromOne = "(?:\(author)|\(sender))"
        let response = "(?:(?:start|open|create) )?(?:an? )?(?:(?:the )?(?:one to one|private|personal|sender only) )?\(reply)"
        let conversation = "(?:thread|conversation|chat|group)"
        let tab = "(?:the |my )?\(owner)(?: tab)?"
        let toggle = "(?:notifications|alerts|sound)"

        let about = "(?:the |this )(?:unopened )?\(mail) about (?:the )?"
        let file = "(?:put|move|send) (?:\(current)|\(about)\(topic)|(?:the )?selected \(owner)) (?:in|into|to) (?:the )?(?:trash|bin)"
        let chat = "(?:chat|conversation|dm|dms|direct message)"
        let picture = "(?:photo|picture|shot|image)"
        let copy = "(?:make|create) (?:a |another )(?:separate |second )?copy"
        let keepLibrary = "(?: but (?:keep it|leave the photo(?: itself)?) in my library| not out of the library| keep it in my library(?: and leave my download alone)?)?"
        let create = "(?:make|create|start|compose) (?:a )?new"
        return [
            Rule("(?:the )?\(label) (?:in|from|under) (?:the )?\(location) menu", as: .menu),
            // Recipient and visibility.
            Rule("(?:\(lead)|sends? my \(reply) (?:back up the chain )?)\(recipient)\(author)(?: alone| only| privately)?(?: \(notGroup))?", "reply", "reply to sender", "reply to author", as: .reply),
            Rule("\(lead)\(recipient)(?:whoever sent|the sender of|the author of) (?:\(about))?\(topic)", "reply", "reply to sender"),
            Rule("\(lead)(?:(?:that goes |that goes back |that includes )?\(recipient)\(group)(?: in one go)?(?: not just (?:\(author)|the person who hit send)| not a new post to the list address| don t forward it| without forwarding)?|without dropping (?:any of )?the (?:existing )?recipients|that keeps (?:everyone|everybody)(?: from this \(mail))? in the loop(?: including (?:the people in copy|cc))?)", "reply all", "reply to all", "reply everyone", as: .reply),
            Rule("\(lead)(?:privately|to \(one)\(mail))", "reply", "reply to sender", as: .reply),
            Rule("\(lead)\(recipient)(?:the )?(?:mailing )?list(?: address)?(?: itself)?(?: not all the individual addresses)?", "reply list", "reply to list"),
            Rule("write back off list(?: this time)? open the (?:one|response) that addresses only \(author)", "reply", "reply to sender"),
            Rule("(?:forward \(current)(?: instead of replying)?|(?:send|pass|forward) \(current)(?: along)? to (?:another recipient|someone (?:else|new)|a new recipient))", "forward", "forward message"),
            Rule("(?:the )?reply button (?:for|on) (?:the )?(?:(?<order>older|earlier|latest) )?message from \(sender)(?: not on the one from \(except))?", "reply"),
            Rule("(?:start |open )?(?:an? )?(?:inline )?reply to (?:the )?message from \(sender)(?: about (?:the )?\(topic))?", "reply"),
            Rule("(?:answer|reply) (?:under|beneath) (?:the )?\(owner) message(?: not under the \(except))?", "reply in thread"),
            Rule("(?:open|start|take me to) (?:a )?(?:direct |private |side )?\(chat) with \(owner)(?: just me and them)?(?: keep me out of the thread| instead of responding where the team can see it| not a quoted answer in \\p{L}+)?", "message", "direct message", as: .person),
            Rule("(?:open|start) (?:a )?(?:response|reply) (?:right )?(?:beneath|under|attached to) \(owner) s post(?: in (?<topic>\\p{L}+))?(?: where the rest of the channel can follow along| so others in the channel can see it| so it stays part of the channel thread)?(?: not a dm| don t message them directly)?", "reply in thread", "reply to thread", "reply", as: .post),
            Rule("open (?:my |the )?(?:(?<owner>unpinned|pinned) )?(?:one to one |one on one )?(?:chat |conversation )?(?:named|with) (?:just )?\(label)(?: leave the pinned conversation alone| not the one where \\p{L}+ is in it too| so i can answer privately(?: not in the \(except) channel)?)?", as: .direct),
            Rule("open (?:the |my )?(?:group )?\(chat)(?: i share)? with (?:both )?(?<label>\\p{L}+ and \\p{L}+)(?: in the same chat)?", as: .group),
            Rule("(?:mute|stop) (?:the channel )?\(owner)(?: from pinging me)?(?: but let the rest of my workspace come through)?", "mute channel", as: .channel),
            Rule("(?:turn off alerts for|hide alerts for|mute(?: \(toggle) for)?|quiet) (?:\(selected)|(?:the )?\(owner)) \(chat)(?: but leave me in it| without removing it from my list)?", "hide alerts", "mute conversation"),
            Rule("(?:turn alerts back on|show alerts|turn on alerts) for (?:\(selected)|(?:the )?\(owner)) \(chat)", "show alerts", "unmute conversation"),
            Rule("(?:mark|flag) (?:\(selected)|(?:the )?\(owner)) \(chat) (?:as )?unread(?: again)?(?: not the \(except) chat)?", "mark as unread", "mark unread"),
            Rule("(?:set|put|save) \(current)(?: aside)? (?:in|for) later(?: without pinning it(?: for the whole channel)?)?", "save for later"),
            Rule("(?:i want )?this conversation to go quiet(?: in my inbox)? use ignore(?: not junk)?", "ignore conversation"),

            // Named recipients must be the sender, not someone merely cc'd.
            Rule("\(response) (?:just |only )?(?:to |with )?\(allRecipients)\(optionalSubject)(?: still included)?", "reply all", "reply to all", as: .reply),
            Rule("\(response) to the (?:whole|entire) \(topic) (?:thread|list)", "reply all", "reply to all", as: .reply),
            Rule("(?:loop|keep|include) (?:\(allRecipients)|the cc (?:people|recipients))(?: in)? (?:in |on )?(?:my|the) (?:\(topic) )?reply", "reply all", "reply to all", as: .reply),
            Rule("(?:the )?(?:reply|respond) all (?:button|menu item)", "reply all", "reply to all", as: .reply),
            Rule("\(response) \(recipient)\(fromOne)\(optionalSubject)(?: only| privately| \(notGroup)| without copying \(except))?", "reply", "reply to sender", as: .reply),
            Rule("(?:give|send) \(sender) (?:a )?(?:private|personal|direct) reply", "reply", "reply to sender", as: .reply),
            Rule("\(response) (?:privately )?(?:to )?\(sender) s (?:(?<order>earlier|older|latest|first|second) )?(?:\(topic) )?\(mail)(?: just \\k<sender>| not \(except))?", "reply", as: .reply),

            // Current, named, other and all are distinct scopes.
            Rule("\(close)(?:\(one)tab|the tab i m on|the page i m looking at)(?: not the (?:whole |entire )?window| and (?:leave|keep) (?:the|my) (?:other tabs|tabs beside it)(?: exactly where they are| alone| open)?)?", "close tab", "close current tab"),
            Rule("\(close)(?:the )?tab (?:for|named) (?:the )?\(owner)(?: keep the current \(except) tab open)?", "close tab"),
            Rule("(?:keep (?:this tab|the current tab|the tab i m on) and )?\(close)(?:(?:all |every )?(?:the )?other tabs?|(?:all tabs|every tab) except (?:this one|this tab|the current tab))\(inWindow)(?: even ones to its left)?", "close other tabs"),
            Rule("keep (?:this tab|the current tab|the tab i m on) and \(close)(?:the rest|the others)\(inWindow)", "close other tabs"),
            Rule("\(close)(?:all (?:the )?tabs|every tab)\(inWindow)", "close all tabs"),
            Rule("\(close)\(tabs) (?:to|on) (?:the |my |its )?right(?: side)?(?: from here)?", "close tabs to the right", "close tabs to right"),
            Rule("\(close)\(tabs) (?:to|on) (?:the |my |its )?left(?: side)?(?: from here)?", "close tabs to the left", "close tabs to left"),
            Rule("\(close)(?:(?:this|that|the (?:current|active|front)) (?:entire )?|the (?=(?:\\w+ )?window i m in))(?:(?<app>finder|safari|chrome) )?window(?: i m in| including every tab in it)?(?: not (?:just )?(?:the|its) (?:active |current )?tab| i still need the (?:two |three )?other (?:finder )?windows| (?:and|but) leave the (?:other windows|others) (?:alone|open))?", "close window"),
            Rule("\(close)(?:every|all(?: the)?) (?:(?<app>finder|safari|chrome) )?windows?(?: together)?(?: not just what s in front)?", "close all windows", "close all"),
            Rule("(?:mute|quiet|silence) \(one)(?:site|website)(?: everywhere i have it open)?(?: not just in this tab)?", "mute site", "mute website"),
            Rule("(?:mute|quiet|silence) \(one)tab(?: only)?", "mute tab"),
            Rule("pin \(one)tab(?: so it stays (?:at|on) the left)?", "pin tab"),
            Rule("(?:save|add) \(one)page(?: to (?:go through|read) later)? (?:in|to) (?:my |the )?reading list(?: not under bookmarks)?", "add to reading list"),
            Rule("(?:mark \(current) (?:as )?read|clear the unread (?:dot|indicator|badge) (?:on|for) \(current)|\(one)\(mail) to stop showing as unread|make \(about)\(topic) look read)(?: i use the rest as reminders| not the whole inbox| leave the other mail alone)?", "mark as read", "mark read"),
            Rule("(?:mark (?:all (?:messages|emails)|every \(mail)) (?:as )?read|clear the unread (?:dots|badges|indicators) for (?:all messages|every \(mail)))(?: in (?:this|the open) (?:inbox|mailbox))?", "mark all messages as read", "mark all as read"),

            Rule("(?:leave|keep|keeps) (?:only |just )\(tab) open", "close other tabs", as: .tab),
            Rule("keep \(tab) \(close)(?:its neighbors|the others|other tabs|all other tabs)", "close other tabs", as: .tab),
            Rule("\(close)(?:all )?(?:the )?tabs except \(tab)", "close other tabs", as: .tab),
            Rule("\(close)\(tabs) (?:to the )?right of \(tab)", "close tabs to the right", "close tabs to right", as: .tab),
            Rule("\(close)\(tabs) (?:to the )?left of \(tab)", "close tabs to the left", "close tabs to left", as: .tab),
            Rule("(?:mute|silence) (?:every tab|all tabs) except \(tab)", "mute other tabs", as: .tab),
            Rule("move \(tab) (?:into|to) (?:its own|a new) window", "move tab to new window", as: .tab),
            Rule("(?:mute|silence|quiet) (?:\(toggle) for )?(?:only |just )?(?:\(selected)|(?:the )?\(owner)) \(conversation)", "mute", "mute conversation", "hide alerts", as: .conversation),
            Rule("ignore (?:\(selected)|(?:the )?\(owner)) \(conversation)", "ignore conversation", as: .conversation),
            Rule("(?:unmute|unsilence) (?:this|the (?:selected|current)|(?:the )?\(owner)) \(conversation)", "unmute", "show alerts", "unmute conversation", as: .conversation),
            Rule("turn \(toggle) (?:back )?on for (?:the )?\(owner)(?: \(conversation))?", "show alerts", "unmute", as: .conversation),
            Rule("turn \(toggle) off for (?:the )?\(owner)(?: \(conversation))?", "hide alerts", "mute", as: .conversation),
            Rule("collapse (?:the )?\(owner) folder(?: not \(except))?", "collapse"),
            Rule("expand (?:the )?\(owner) folder(?: not \(except))?", "expand"),
            Rule("(?:mark|make|flag) (?:only |just )?(?:\(one)|the \(topic) )\(message) (?:as )?unread(?: again)?", "mark as unread", "mark unread"),
            Rule("(?:mark|make|flag) (?:only |just )?(?:\(one)|the \(topic) )\(message) (?:as )?read", "mark as read", "mark read"),
            Rule("mark (?:the )?(?:whole |entire )?\(owner) (?:mailbox|folder) (?:as )?read", "mark all as read", "mark all messages as read"),
            Rule("mark (?:the )?(?:whole |entire )?\(owner) (?:mailbox|folder) (?:as )?unread", "mark all as unread", "mark all messages as unread"),

            // Reversible actions, storage, destructive reach.
            Rule("(?:archive \(current)|(?:get|take|move) \(current) out of \(archive)|(?:file|move|put) \(current)(?: away)? (?:in|into|to) (?:the )?archive)(?: without (?:trashing|deleting) it(?: i need to find it again later in the archive)?| but don t send it to trash(?: or junk)?| but keep (?:the message|it))?", "archive", "archive message"),
            Rule("(?:put|move|send) \(current)(?: back)? (?:in|into|to) (?:the )?inbox", "move to inbox", "inbox", as: .move),
            Rule("flag \(current)(?: for follow up)?", "flag", "flag message"),
            Rule("pin \(one)note(?: to the top)?", "pin note"),
            Rule("pin \(one)\(chat)(?: to the top| so it s at the top)?", "pin", "pin conversation", as: .conversation),
            Rule("\(create) folder(?: here)?", "new folder", "create folder"),
            Rule("\(create) (?:message|email)", "new message", "new mail", "compose"),
            Rule("(?:the )?(?:attachment download|download attachment)(?: button)?", "download attachment"),
            Rule("\(file)(?: please)?(?: where i can still recover it| so i can (?:fish|get) it out later| but leave me the option to pull it back out)?(?: don t (?:erase it permanently|just file it away)| not the archive)?", "move to trash", "delete"),
            Rule("the selected \(owner) can go for good use the immediate delete command on (?:that file|it) only", "delete immediately"),
            Rule("(?:get \(current) back out of|restore(?:s)? \(current) from) (?:the )?trash(?: to (?:where it came from|its original folder))?", "put back", "restore"),
            Rule("put (?:the )?(?:item |file )?(?:called |named )?\(owner) back where it came from", "put back"),
            Rule("(?:take|remove) (?:the )?\(owner) (?:folder |file )?(?:out of|from) (?:the )?(?:favorites|sidebar)(?: but keep the (?:folder|file) where it is)?", "remove from sidebar"),
            Rule("rename (?:on )?(?:the )?\(owner) (?:folder|file) in (?:the )?\(location)(?: not on its copy under \(except))?", "rename"),
            Rule("(?:change|edit) the (?:title|name) of \(owner)", "rename"),
            Rule("(?:strip|remove) (?:the |this )?(?:hyper)?link(?: from the selected (?:words|text))?(?: but keep the (?:note and the )?(?:words|text)(?: themselves)?)?", "remove link", "remove hyperlink", "unlink"),
            Rule("(?:take|remove) (?:this \(picture)|\(current)) (?:out of|from) (?:just )?(?:the current |the |this )?(?:\(owner) )?album(?: only)?\(keepLibrary)", "remove from album", "remove 1 photo from album"),
            Rule("(?:take|remove) \(current) (?:off|out of|from) (?:just )?(?:the current |the |this )?(?:\(owner) )?playlist\(keepLibrary)", "remove from playlist"),
            Rule("bring (?:the )?\(owner) \(picture) out of recently deleted(?: and back into my photos)?", "recover", "recover 1 photo"),
            Rule("(?:remove|free up)(?: disk space by removing)? the (?:local )?download(?: but keep the song in my library(?: and playlist)?| without losing the song from my library)?", "remove download"),
            Rule("(?:lock \(one)note|keep the note and put it behind the lock|protect \(one)note with a password|put a lock on (?:the )?\(owner) note)(?: i don t want it removed| not on the \(except))?", "lock note"),
            Rule("remove the lock from \(one)note(?: without deleting (?:it|what i wrote))?", "remove lock"),
            Rule("keep \(owner) at the top of (?:its|the) list(?: leave the folder itself alone)?", "pin note"),
            Rule("(?:mark|add) \(one)\(picture) (?:as |to )?(?:one of )?my favorites", "favorite", "add to favorites"),
            Rule("\(copy) of \(one)\(picture)(?: rather than copying its edits)?", "duplicate 1 photo", "duplicate photo"),
            Rule("\(copy)(?: to edit)? (?:while )?leaving the (?:open )?original as it is", "duplicate"),
            Rule("check off (?:the task to )?\(owner)(?: not the \(except))?", "complete", "mark as completed"),
            Rule("(?:delete|remove) \(one)occurrence of (?:the )?\(owner)(?: but keep the rest of the series)?", "delete only this event", "delete this occurrence"),
            Rule("tell the organizer i haven t decided yet(?: don t accept or turn it down)?", "maybe"),

            Rule("archive (?:just |only )?(?:the )?\(owner)(?: \(message))?(?: don t (?:delete|trash) it| not delete it)?", "archive", "archive message"),
            Rule("(?:put|move|send) (?:the )?\(owner) (?:in|into|to) (?:the )?(?:trash|deleted items|bin)", "move to trash", "delete"),
            Rule("(?:remove|clear|delete) (?:only |just )?(?:this |the |my )?(?:offline copy|download)(?: of \(owner))?(?: but keep (?:the song|it)(?: in my library)?)?", "remove download"),
            Rule("(?:recover|restore|bring back) (?:the )?\(owner)(?: from (?:the )?(?:trash|recently deleted)| to (?:its|the original) folder)?", "recover", "put back", "restore", as: .recovery),
            Rule("(?:drop|remove|take) (?:the )?\(owner) (?:from|off|out of) (?:the )?\(location) playlist(?: only)?", "remove from playlist"),
            Rule("(?:drop|remove|take) (?:the )?\(owner) (?:from|out of) (?:the )?\(location) album(?: only)?", "remove from album", "remove 1 photo from album"),
            Rule("delete (?:the )?\(owner) \(picture) from (?:the |my )?library", "delete photo", "delete 1 photo"),

            Rule("(?:delete|trash) (?:the )?\(owner)(?: not the \(except))?", "move to trash", "delete"),

            // Role and owner must agree even when there is one caption.
            Rule("(?:the |my )?\(chat) with (?:only |just )?\(label)", as: .chat),
            Rule("(?:the )?\(label) mailbox", as: .row),
            Rule("(?:the |my )?(?<location>\(name) (?:mailbox|account|folder)) s \(label)", as: .row),
            Rule("(?:the )?link (?:that )?(?:opens|to) (?:the )?\(label)", as: .link),
            Rule("(?:open )?(?:the )?\(label) link in \(selected) (?:note|message|document|page)", as: .link),
            Rule("(?:open )?(?:the )?\(label) folder row", as: .folder),
            Rule("(?:open )?(?:the )?\(label) navigation button", as: .navigation),
            Rule("(?:open |follow )?(?:the )?(?:order |package )?tracking link (?:in|on) (?:the )?\(location)", "track order", "track package", "tracking", as: .link),
            Rule("(?:open |follow )?(?:the )?\(label) link (?:in|under|on) (?:the )?\(location)", as: .link),
            Rule("follow (?:the )?\(label) (?:in|under|on) (?:the )?\(location)", as: .link),
            Rule("(?:open )?(?:the )?\(label) folder (?:in|under|on) (?:the )?\(location)", as: .folder),
            Rule("(?:the )?\(label) s (?:chat|conversation) from (?<location>pinned)(?: conversations)?", as: .row),
            Rule("(?:the )?(?:actual )?(?:page )?link (?:titled|named|called) \(label)(?: not the saved bookmark with the same name)?", as: .link),
            Rule("(?:the )?\(label) file in (?:the )?list(?: not the \(except) favorite)?", as: .file),
            Rule("open (?:the )?\(label) under \(owner)(?: not the one (?:under|in) \(except))?", as: .row),
            Rule("open \(label) s contact (?:saved )?in (?:the )?\(owner) list(?: not the personal one)?", as: .row),
            Rule("(?:see \(one)file s (?:details|info)(?: and size)?|(?:show|see|open) (?:the )?(?:details|info) (?:for|of|about) \(one)(?:file|item|folder))", "get info"),
            Rule("(?:show|display|view) (?:just |only )?(?:one|a single) (?:pdf )?page(?: at a time)?(?: not a spread(?: or a continuous roll)?)?", "single page"),
            Rule("(?:i zoomed in to check a detail )?(?:put|show|bring) (?:the |this )?(?:image|page|photo) (?:back )?at (?:its |the )?(?:original|actual) size(?: instead of fitting it to the window)?", "actual size"),
            Rule("fit (?:the )?(?:whole |entire )?(?:page|image) in the window(?: not just the width)?", "zoom to fit"),
            Rule("turn \(one)plain text (?:note|document) into rich text(?: for formatting)?", "make rich text"),
            Rule("(?:silence|mute|turn off) (?:just )?(?:my |the )?(?:microphone|mic)(?: but leave my camera alone)?", "mute", "mute microphone"),
            Rule("make this the (?:very )?next track(?: ahead of what s already lined up)?", "play next"),
            Rule("open the controls for (?:how large things look|scaling) on my screen", "displays", as: .row),
            Rule("(?:switch|change)(?: to)? (?:a |the )?(?:icon view|grid of (?:file )?(?:icons|thumbnails))", "show as icons", "as icons", "icon view"),
            Rule("(?:play|listen to) (?:my |the )?(?:songs|tracks|music) (?:in )?(?:random order|randomly)", "shuffle", "shuffle play"),
            Rule("(?:show|view|display) (?:me )?(?:all )?(?:open )?(?:browser )?tabs (?:at once|in (?:a )?grid)", "tab overview", "show all tabs"),
            Rule("(?:show|open|go to) (?:the )?map of (?:photo|picture) locations", "places", as: .row),
            Rule("(?:wireless|wi fi) (?:internet |network )?(?:settings|preferences)", "wi-fi", "wi‑fi", "wifi", as: .row),
            Rule("align (?:this|the|selected) (?:paragraph|text) (?:to|with) both margins", "justify", "justified")
        ]
    }()

    static func parse(_ request: String) -> Self? {
        guard (8...480).contains(request.utf8.count), !request.contains("\n") else { return nil }
        let words = tokens(request)
        guard let verb = words.split(separator: " ").first, starts.contains(verb),
              Commands.instructionText(request) == request else { return nil }
        if ["click", "choose", "hit", "tap", "press", "select", "open"].contains(verb),
           words.split(separator: " ").count <= 2 { return nil }
        if let scoped = NamedScope.parse(request) { return scoped }
        guard request.allSatisfy({ $0.isLetter || $0.isNumber || $0.isWhitespace || ".,;!?-'’#_".contains($0) }) else { return nil }
        if let name = exactName(request) { return Self(names: [name], target: .literal) }
        let guide = ["where", "which"].contains(verb) || words.hasPrefix("show me ")
        var task = words.after("where do i click to", "where do i", "where would i", "where can i", "where s", "where is",
                               "show me which", "show me how i d", "which", "click on", "click", "choose",
                               "hit", "tap", "press", "select", "use", "pick") ?? words
        task = task.after("the one that", "the option that", "the button for", "the button to", "the control to", "the option to",
                          "the switch to", "the command to", "the control that", "control would", "one",
                          "i only want to", "i need to") ?? task
        task = task.after("just", "only") ?? task
        if guide {
            task = task.before("don t click", "don t close anything", "just point to it", "only show me",
                               "don t open it yet", "just tell me") ?? task
        }
        if !guide, Shortcut.parse(words) != nil ||
            (["choose", "select"].contains(verb) && words.contains(" from ") && words.hasSuffix(" menu")) ||
            (words.contains(" folder ") && words.hasSuffix(" in finder")) { return nil }
        // A trailing “open that” can refer to the requested reply
        // composer. It never shortens a different multi-action request.
        let composer = task.before("open that")
        let clause = composer ?? task
        if composer == nil, let property = clause.after("sort by", "sort these files by", "sort files by", "sort this folder by", "sort items by"),
           ["name", "kind", "date added", "date created", "date modified", "date last opened", "size", "tags"].contains(property) {
            return Self(names: [property], target: .menu, location: "sort by", guide: guide)
        }
        let range = NSRange(clause.startIndex..., in: clause)
        for rule in rules {
            if rule.type == .channel && !request.contains("#") { continue }
            guard let match = rule.pattern.firstMatch(in: clause, range: range) else { continue }
            if composer != nil && rule.names.first?.hasPrefix("reply") != true { return nil }
            return rule.read(match, in: clause, raw: request, guide: guide)
        }
        return nil
    }

    private static let starts: Set<Substring> = [
        "in", "for", "activate", "favorite", "favourite", "pause",
        "click", "choose", "tap", "select", "hit", "press", "show", "which", "where", "use", "write", "pick", "go", "switch", "point",
        "open", "start", "answer", "reply", "respond", "get", "take", "give", "bring", "i", "keep", "loop", "include", "just", "only",
        "close", "shut", "rename", "mute", "silence", "quiet", "stop", "mark", "clear", "put", "move",
        "send", "restore", "remove", "strip", "lock", "file", "archive", "free", "display", "view", "pin", "create", "compose", "sort",
        "tell", "fit", "make", "turn", "flag", "set", "the", "check", "save", "protect", "pass", "forward", "change", "edit", "follow", "play", "leave", "unmute", "ignore", "collapse", "expand", "drop", "recover", "delete", "trash"
    ]

    private static func exactName(_ request: String) -> String? {
        guard let body = request.after("click", "choose", "select"), let comma = body.firstIndex(of: ",") else { return nil }
        let literal = String(body[..<comma]).trimmed
        let suffix = String(body[comma...]).words
        let count = literal.split(separator: " ").count
        let numbers = ["zero", "one", "two", "three", "four", "five", "six"]
        guard numbers.indices.contains(count), !literal.isEmpty, !Commands.constrained(literal),
              !Commands.requiresExactLabel(literal) else { return nil }
        let words = count == 1 ? " word" : " words"
        let tail = (suffix.after("the ordinary one with", "the one with", "with") ?? suffix)
        return ["exactly " + numbers[count] + words, "exactly those " + numbers[count] + words].contains(tail) ? literal : nil
    }
}
