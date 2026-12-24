import Foundation

/// The native executor accepts a permit, never free-form model output. A permit is
/// bound to the reviewed proposal; the executor must still revalidate its live target.
package struct Permit: Sendable {
    package let proposal: Proposal
    package let requestID: UUID
    package let writesNext: Bool
    package let launchOnly: Bool
    fileprivate init(_ proposal: Proposal, requestID: UUID, next: Command?) {
        self.proposal = proposal
        self.requestID = requestID
        writesNext = next?.writesToFocus == true
        if case .launch = proposal.action { launchOnly = next == nil } else { launchOnly = false }
    }
}

package enum Review: Sendable, Equatable {
    case app
    case once(String)
}

package enum Safety {
    private static let restricted: Set<String> = [
        "com.apple.securityagent", "com.apple.loginwindow", "com.apple.coreauthui",
        "com.apple.systempreferences.security", "com.apple.securityuikit.useragent",
        "com.apple.passwords", "com.apple.keychainaccess", "com.1password.1password",
        "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.terminal",
        "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts"
    ]
    private static let sensitive = [
        "password", "passcode", "one time code", "verification code", "recovery key",
        "private key", "signing key", "secret key", "recovery phrase", "seed phrase", "security code",
        "login code", "sign in code", "credit card", "card number", "api key", "access token",
        "authentication code", "two factor", "allow access", "unlock", "touch id"
    ]
    private static let highImpact: [(words: [String], reason: String)] = [
        (["delete", "trash", "remove", "clear", "erase", "discard", "reset", "wipe", "destroy", "purge", "empty"],
         "This may remove data. Check what’s selected."),
        (["pay", "buy", "purchase", "order", "book", "checkout", "check out", "donate", "transfer", "subscribe"],
         "This may charge you. Check the amount and recipient."),
        (["send", "reply", "forward", "submit", "share", "publish", "post", "tweet", "invite", "upload"],
         "This can share information. Check the recipient and content."),
        (["install", "download", "run", "execute", "allow", "authorize", "grant", "trust"],
         "This may change access or run software on your Mac."),
        (["confirm", "proceed", "continue", "agree", "accept", "sign", "log in", "log out", "cancel", "save",
          "overwrite", "replace", "move", "rename", "close", "quit", "block", "disable", "archive", "print",
          "restart", "shut down", "apply", "yes", "ok", "join", "leave", "start", "unsubscribe"],
         "Check what will change before continuing.")
    ]

    /// Review isn't a licence to offer a different consequential action.
    /// Native exact matches and independently verified intent are handled
    /// before any speculative selector gets a chance to pick a control.
    private static let protectedVerbs = Set(highImpact.flatMap(\.words) + [
        "respond", "lock", "mute", "unmute", "restore", "unarchive", "undo", "reject",
        "decline", "revoke", "deselect", "uncheck", "permanently", "replying", "responding",
        "response", "mark", "unsubscribe", "unblock", "uninstall", "shut", "reopen", "silence",
        "recover", "pin", "unpin", "unshare", "export", "unpublish", "unfollow"
    ])

    /// The planner may paraphrase an object only within the same verified
    /// operation. A printer isn't a message recipient, nor is an export a
    /// request to overwrite the original.
    enum Operation: Equatable {
        case ordinary, printItem, exportCopy, exactOnly
    }

    static func operation(_ label: String) -> Operation {
        let words = label.words
        let object: String?
        let result: Operation
        if words.hasPrefix("print ") || words.after("send")?.before("to printer", "to the printer") != nil {
            result = .printItem
            object = words.after("print") ?? words.after("send")?.before("to printer", "to the printer")
        } else if let value = words.after("export", "save a copy of", "download a copy of") ??
            words.after("download")?.before("copies") {
            result = .exportCopy
            object = value
        } else {
            result = .ordinary
            object = words
        }
        let subject = object ?? ""
        let tokens = subject.split(separator: " ")
        if result != .ordinary && (!Set(tokens).isDisjoint(with: [
            "all", "every", "other", "selected", "and", "or", "except", "s", "from", "for", "by", "under",
            "in", "his", "her", "their", "our", "my", "your", "yesterday", "today"
        ]) || tokens.contains(where: { $0.contains(where: \.isNumber) })) {
            return .exactOnly
        }
        if tokens.contains(where: { protectedVerbs.contains(String($0)) }) { return .exactOnly }
        let phrase = " " + words + " "
        return ["log in", "log out", "check out", "put back", "mark as"].contains {
            phrase.contains(" " + $0 + " ")
        } ? .exactOnly : result
    }

    static func requiresEvidence(_ label: String) -> Bool { operation(label) != .ordinary }

    static func compatible(_ phrase: String, with control: Control) -> Bool {
        let intent = operation(phrase)
        guard intent != .exactOnly, intent == operation(control.label), SpokenLabel(phrase).accepts(control) else { return false }
        if intent != .ordinary, !control.context.isEmpty, control.source != .menu {
            let whereShown = NativeContext(control)
            guard whereShown.current || (control.role == "AXMenuItem" && whereShown.globalMenu) else { return false }
        }
        return true
    }

    package static func sensitiveLabel(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let label = " " + text.words + " "
        return sensitive.contains { label.contains(" " + $0 + " ") }
    }

    /// On macOS 27.3 the app-control panel may no longer include the
    /// words “Privacy” or “Security” in its title.
    package static func permissionSettings(_ app: App, _ name: String) -> Bool {
        guard app.bundle == "com.apple.systempreferences" else { return false }
        let title = " " + name.words + " "
        return ["privacy", "security", "system app protection override", "bypass system protections",
                "full disk access", "input monitoring", "screen system audio recording", "screen recording"]
            .contains { title.contains(" " + $0 + " ") }
    }

    static func checkShortcut(_ key: Shortcut, in app: App) throws {
        if key == .duplicate && app.bundle != "com.apple.finder" {
            throw Guidance("Use the Duplicate menu item in this app. Command-D can have a different effect.")
        }
        if key.browserOnly && !app.isBrowser {
            throw Guidance("“\(key.title)” needs a browser window.")
        }
    }

    static func inspect(_ proposal: Proposal, allowed: Set<String>) throws -> Review? {
        let screen = proposal.screen
        try checkApp(proposal.app)
        if proposal.action.destination == nil {
            try checkApp(screen.app)
            guard !screen.secure else { throw Guidance("I can’t control passwords or system permission prompts.") }
        }
        var caution: String?
        if case .click(let target, let kind) = proposal.action {
            if target.source == .menu, !screen.menusComplete { throw Guidance("I couldn’t verify the full menu.") }
            let compatible: Bool
            switch proposal.evidence {
            case .native: compatible = true
            case .composer: compatible = false
            case .intent(let intent):
                compatible = intent.accepts(target, on: screen) && kind == intent.click(for: target, in: screen.app)
            case .navigation:
                let orderInfo = target.role == "AXLink" && ["order history", "order details", "order status", "order tracking"].contains(target.label.words)
                compatible = ["AXRow", "AXCell", "AXIcon", "AXTab"].contains(target.role) || orderInfo || !requiresEvidence(target.label)
            case .suggestion(let phrase):
                compatible = Self.compatible(phrase, with: target)
            }
            guard compatible else { throw Guidance("I couldn’t verify that exact action. Name the control and its full label.") }
        }
        for target in proposal.action.targets {
            let label = " " + (target.label + " " + target.context).words + " "
            if sensitiveLabel(label) || permissionSettings(screen.app, label) {
                throw Guidance("That control needs your input. I won’t act on it.")
            }
            if target.isVisual { caution = "Check the highlighted location before clicking." }
            if let risk = highImpact.first(where: { group in
                group.words.contains { label.contains(" " + $0 + " ") }
            }) { caution = risk.reason }
        }
        switch proposal.action {
        case .sendMessage(let text, _, _):
            guard !text.trimmed.isEmpty, proposal.action == (try ChatComposer.send(text, on: screen)) else {
                throw ChatComposer.noSend
            }
            return .once("Check the message and conversation. Sending shares this text with ChatGPT.")
        case .visit(let url, _):
            guard ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else {
                throw Guidance("Use a web address without sign-in details.")
            }
            return .once("Confirm this web address.")
        case .type(let value, let field, let replaceExisting):
            guard !value.isEmpty, value.utf16.count <= 8_192, !value.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && $0 != "\n"
            }) else { throw Guidance("Use plain text without control keys.") }
            guard (field ?? screen.focused)?.editable == true else {
                throw Guidance("Click the text field you want to use, then try again.")
            }
            if proposal.isMessageDraft {
                guard replaceExisting == (proposal.priorMessage != nil),
                      field == (try ChatComposer.field(on: screen, afterInsertion: replaceExisting,
                                                       byPlaceholder: proposal.byPlaceholder)), !value.trimmed.isEmpty,
                      !sensitiveLabel(value) else { throw Guidance("Check the message. I can’t enter private credentials.") }
            } else if replaceExisting {
                guard field?.isSearchField == true, !value.contains("\n") else {
                    throw Guidance("Choose one search field and use a single line of text.")
                }
                return .once("This replaces the current search text.")
            }
            if !proposal.isMessageDraft && (value.count > 124 || value.contains("\n") || screen.app.isBrowser) {
                return .once("Check the text and destination.")
            }
            if !proposal.isMessageDraft && Commands.needsDictationReview(value) {
                return .once("I’ll type the whole phrase shown. Check the text and destination.")
            }
        case .key(let key):
            if let focus = screen.focused, focus.editable && sensitiveLabel(focus.label) {
                throw Guidance("Please finish entering private information yourself.")
            }
            if key.requiresTextField, screen.focused?.editable != true {
                throw Guidance("Click the text field you want to edit first.")
            }
            try checkShortcut(key, in: screen.app)
            switch key {
            case .bookmark:
                guard screen.app.isBrowser, let page = screen.documentURL, page.canBookmark else {
                    throw Guidance("Open a regular web page in a browser first.")
                }
                return .once("Check the current page. The browser may ask you to finish saving it.")
            case .duplicate: return .once("This creates a copy of the selected Finder item.")
            case .enter: return .once("Return may submit a form or send a message.")
            case .delete, .cut: return .once("This can remove the current selection.")
            case .paste: return .once("Check the destination. Skydive reads pasted text locally to verify it.")
            case .reopenTab:
                guard screen.windowID != nil, screen.scanComplete, !screen.containsSecrets else {
                    throw Guidance("Select a browser window I can verify before reopening a tab.")
                }
                return .once("This may show the contents of a previously closed page.")
            case .space, .save, .close, .closeTab, .undo, .redo, .print:
                return .once("Check the active window before continuing.")
            default: break
            }
        case .drag: return .once("Check the source and destination.")
        case .click(let control, _) where Control.toggleRole(control.role) || screen.app.bundle == "com.apple.systempreferences":
            return .once("Check this setting before changing it.")
        case .click(let control, _) where !screen.scanComplete && control.source == .accessibility:
            return .once(caution ?? "I couldn’t check the whole window for other matches. Check the highlighted control.")
        default: break
        }
        if let caution { return .once(caution) }
        if proposal.needsReview { return .once("Skydive inferred this step. Check it before continuing.") }
        return allowed.contains(proposal.app.bundle) ? nil : .app
    }

    static func authorize(_ proposal: Proposal, allowed: Set<String>, confirmed: Bool,
                          requestID: UUID = UUID(), next: Command? = nil) throws -> Permit {
        let review = try inspect(proposal, allowed: allowed)
        guard review == nil || confirmed else { throw Guidance("This step needs your confirmation.") }
        return Permit(proposal, requestID: requestID, next: next)
    }

    package static func checkApp(_ app: App) throws {
        guard !app.bundle.isEmpty, !restricted.contains(app.bundle.lowercased()) else {
            throw Guidance("For privacy, I can’t control \(app.name).")
        }
    }
}
