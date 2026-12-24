import Foundation

/// Attributes supplied by the native ancestry of a control. "From Jo; cc
/// Alex" is evidence for a private reply to Jo, never a private reply to Alex.
struct NativeContext {
    let fields: [String]
    private let locations: [String]
    private let addresses: [String]

    init(_ item: Control) {
        let text = item.context.replacingOccurrences(of: " — ", with: "·")
        fields = text.split(whereSeparator: { "·|•;\n".contains($0) }).map { Targeting.canonical(String($0)) }
        // Mail lists often put the address in the row's own label, whereas
        // a button gets the same information from its enclosing row.
        if item.role == "AXRow" {
            addresses = [Targeting.canonical(item.label.components(separatedBy: " — ")[0])] + fields
        } else { addresses = fields }
        locations = item.owners.compactMap {
            ["AXGroup", "AXTabGroup", "AXMenuBarItem", "AXMenuItem"].contains($0.role) ? Targeting.canonical($0.label) : nil
        }
    }

    func names(_ hint: String) -> Bool {
        let full = hint.after("the", "my") ?? hint
        let name = full.before("account", "folder", "mailbox", "section", "project") ?? full
        return locations.contains(full) || locations.contains(name) || fields.contains { part in
            if part == name || part == hint || part == full { return true }
            if let type = full.split(separator: " ").last, full != name, part == "\(type): \(name)" { return true }
            switch name {
            case "pinned": return part == "pinned conversations" || part == "pinned chats"
            case "message", "email": return part == "message body" || part == "email body"
            case "toolbar", "sidebar", "menu", "footer", "header": return part.hasSuffix(" " + name)
            default: return ["section", "row", "menu", "playlist", "album"].contains { part == full + " " + $0 }
            }
        }
    }

    func subject(_ value: String, kinds: [String]? = nil) -> Bool {
        let roles = kinds ?? ["message", "email", "thread", "note", "favorite", "tab", "chat", "channel", "conversation",
                     "folder", "file", "album", "playlist", "mailbox", "photo", "picture", "contact", "track", "song"]
        return fields.contains { part in
            let name = part.after("selected:", "selected", "recurring", "current") ?? part
            if name == value || name.before("context menu", "row", "menu") == value { return true }
            let object = name.before("context menu", "audio menu", "row", "menu") ?? name
            return roles.contains { object == value + " " + $0 || object == $0 + ": " + value ||
                object == $0 + " with " + value }
        }
    }

    func from(_ person: String) -> Bool {
        let authors = addresses.compactMap { $0.after("from", "from:", "sender:", "sender") }
        if let name = authors.first {
            guard authors.count == 1 else { return false }
            if let at = name.range(of: " at "), name[at.upperBound...].first?.isNumber == true {
                return name[..<at.lowerBound] == person
            }
            return name.components(separatedBy: " to ")[0] == person
        }
        // A chat may expose “<author> · <description> message” instead
        // of a From field. A recipient or subject alone isn't a sender.
        return fields.first == person && fields.dropFirst().contains { $0.hasSuffix(" message") }
    }

    func to(_ person: String) -> Bool {
        let recipients = addresses.compactMap { part -> String? in
            if let route = part.after("from", "from:"), let split = route.range(of: " to ") {
                return String(route[split.upperBound...])
            }
            return part.after("to", "to:", "recipient:", "recipient")
        }
        return recipients == [person]
    }

    func about(_ topic: String, sender: String?) -> Bool {
        let subjects = fields.dropFirst(fields.first == sender ? 1 : 0)
        guard let first = subjects.first, first.after("from", "from:", "cc", "cc:", "bcc", "to", "sender") == nil else { return false }
        let subject = first.after("selected:", "re:", "subject:", "selected", "current") ?? first
        return (" " + subject + " ").contains(" " + topic + " ")
    }

    var current: Bool {
        fields.contains { field in
            field.after("current", "selected", "selected:", "active") != nil || field.contains(" for selected ") ||
                ["menu", "toolbar", "invitation"].contains { field == $0 || field.hasSuffix(" " + $0) }
        }
    }

    /// The direct parent of an open menu is exposed as an AX label,
    /// whether it came from the menu bar or the regular window tree.
    /// A caption belonging to a particular row isn't a global menu.
    var globalMenu: Bool {
        fields.count == 1 && ["file", "edit", "view", "message", "conversation", "tab", "window",
                              "format", "history", "mailbox", "note", "photo"].contains(fields[0])
    }
}
