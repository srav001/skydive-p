import Foundation

enum Resolution {
    case step(Proposal)
    case choices([Proposal])
    case expand([Command], inferred: Bool)
    case answer(String)
    case askMessage(send: Bool, window: WindowProof)
}

/// Text is interpreted only here. The planner's action vocabulary does not
/// include a shell, arbitrary code, file operations, or a way to grant access.
struct Planner {
    let workspace: any Workspace
    let reasoning: any Reasoning

    /// Use the tab we just opened. Passing the URL to the workspace here
    /// would open yet another tab, potentially in a different browser.
    static func steps(_ commands: [Command]) -> [Command] {
        var result = [Command]()
        for command in commands {
            if case .message(let text?, let send, let target) = command {
                if target == .named { result.append(.open("ChatGPT")) }
                result.append(command)
                if send { result.append(.sendMessage(text)) }
            } else if result.last == .key(.newTab), case .open(let site, false) = command, let url = webURL(site) {
                result += [.key(.address), .type(url.absoluteString, field: nil), .key(.enter)]
            } else { result.append(command) }
        }
        return result
    }

    static func missingApp(_ name: String) -> Guidance {
        Guidance("I couldn’t find the app “\(name)”. Check its name or open it first.", unmatchedName: true)
    }

    /// Don't overwrite a clipboard or begin editing only to discover that
    /// the destination is missing or prohibited. Re-resolve at use time too.
    func checkDestinations(_ commands: [Command]) async throws {
        for (index, command) in commands.enumerated() {
            guard case .open(let name, let required) = command else { continue }
            try Task.checkCancellation()
            guard let app = try await workspace.resolve(name) else {
                if required { throw Self.missingApp(name) }
                continue
            }
            try Safety.checkApp(app)
            // Reject an impossible shortcut in a known destination before
            // proposing to open it or asking for any macOS access.
            for step in commands.dropFirst(index + 1) {
                if case .open = step { break }
                if case .folder = step { break }
                if case .message = step, !app.isChatGPT { throw Self.missingApp("ChatGPT") }
                if case .page(let page) = step, !page.matches(app) {
                    throw Guidance("Choose the same browser for the whole instruction.")
                }
                if case .key(let key) = step { try Safety.checkShortcut(key, in: app) }
            }
            if index + 1 < commands.count { try await workspace.requireControl(of: app) }
        }
    }

    /// Launching a known app from an unrelated one doesn't require looking
    /// inside the source. A step within a plan still needs its bound window.
    func observe(_ command: Command, expecting expected: App?) async throws -> (Screen, App?) {
        var destination: App?
        var source = expected
        var detail = command.detail
        if case .open(let name, let required) = command {
            destination = try await workspace.resolve(name)
            if let destination {
                try Safety.checkApp(destination)
                if App.lookupKey(name) == "chatgpt", !destination.isChatGPT { throw Self.missingApp("ChatGPT") }
                if expected == nil {
                    let active = try await workspace.observe(.application, expecting: nil)
                    if !destination.matches(active.app) { return (active, destination) }
                    source = active.app
                }
            } else if required { throw Self.missingApp(name) }
            else if Self.webURL(name) == nil && !name.contains("://") {
                // A native item needs its entire window. Reading focus first
                // can omit a browser's AXWebArea document and give two
                // different identities for the very same observation.
                detail = .window
            }
        }
        try Task.checkCancellation()
        if detail == .application && expected != nil { detail = .focus }
        return (try await workspace.observe(detail, expecting: source), destination)
    }

    func resolve(_ command: Command, on screen: Screen, destination: App?, inferred: Bool, guiding: Bool,
                 binding: AppBinding? = nil) async throws -> Resolution {
        let targeting = Targeting(reasoning: reasoning, workspace: workspace, app: screen.app.name)
        func step(_ action: Action, screen current: Screen? = nil, review: Bool = false, evidence: Proposal.Evidence = .native) -> Resolution {
            .step(Proposal(action, on: current ?? screen, needsReview: inferred || review, evidence: evidence))
        }
        switch command {
        case .message(let text, let send, let target):
            guard screen.app.isChatGPT else { throw Guidance("Open a ChatGPT conversation or name the field to type in.") }
            let replacing: String? = if case .replacing(let original) = target { original } else { nil }
            let field: Control, placeholder: Bool
            if replacing == nil, let unnamed = try? ChatComposer.unnamedEditor(on: screen) {
                try await workspace.verifyPlaceholder(unnamed, on: screen)
                try Task.checkCancellation()
                (field, placeholder) = (unnamed, true)
            } else {
                field = try ChatComposer.field(on: screen, afterInsertion: replacing != nil)
                placeholder = false
            }
            if target == .focus {
                guard text == nil, !send else { throw ChatComposer.missing }
                if field.focused { return .answer("The message box is already focused.") }
                return step(.click(field, .single), review: placeholder)
            }
            guard let text else {
                guard target == .here, let window = WindowProof(screen) else { throw ChatComposer.missing }
                return .askMessage(send: send, window: window)
            }
            return step(.type(text, field, replaceExisting: replacing != nil),
                        evidence: .composer(replacing: replacing, byPlaceholder: placeholder))
        case .sendMessage(let text): return step(try ChatComposer.send(text, on: screen))
        case .result: throw Options.changed // Only an ordered, verified result list can resolve this.
        case .folder(let folder): return step(.folder(folder))
        case .key(let key): return step(.key(key))
        case .scroll(let direction): return step(.scroll(direction, nil))
        case .menu(let name, let item):
            guard name.words == "this" ? screen.scanComplete : screen.menusComplete else {
                throw Guidance("I couldn’t check the whole menu. Open it first, then name the command.")
            }
            let candidates = screen.controls.filter {
                if name.words == "this" { return $0.role == "AXMenuItem" && $0.source == .accessibility }
                return $0.source == .menu && (item == nil ? $0.role == "AXMenuBarItem" :
                    $0.role == "AXMenuItem" && $0.context.words == name.words)
            }
            guard let control = try Targeting.exact(item ?? name, in: candidates, literalOnly: true) else {
                throw Guidance("I couldn’t find that command in the \(name) menu.")
            }
            return step(.click(control, .single))
        case .open(let name, let applicationOnly):
            // Recorded visits have a specific destination browser. Neither
            // today’s frontmost app nor an app named like the URL can change it.
            if let binding, !applicationOnly {
                guard let url = Self.webURL(name), let app = try await workspace.resolve(binding.name),
                      app.isBrowser, binding.matches(app) else { throw Routine.unavailable }
                return step(.visit(url, app))
            }
            if let app = destination {
                if binding == nil, app.matches(screen.app),
                   !screen.bounds.isEmpty || !screen.window.isEmpty {
                    return .answer("\(app.name) is already active.")
                }
                return step(.launch(app))
            }
            guard !applicationOnly, !inferred else { throw Self.missingApp(name) }
            if let url = Self.webURL(name) {
                guard let browser = screen.app.isBrowser ? screen.app : try await workspace.resolve("Ardia") else {
                    throw Guidance("Open Ardia first, then try that address again.")
                }
                return step(.visit(url, browser))
            }
            guard !name.contains("://") else {
                throw Guidance("Give an HTTP or HTTPS address without sign-in details.")
            }
            let item: Control, current: Screen
            if let match = try Targeting.single(name, in: screen.controls) {
                (item, current) = (match.control, screen)
            } else {
                let (match, extended) = try await targeting.fallback(name, on: screen)
                (item, current) = (match.control, extended)
            }
            let twice = current.app.bundle == "com.apple.finder" && ["AXRow", "AXCell", "AXIcon"].contains(item.role)
            return step(.click(item, twice ? .double : .single), screen: current, review: true, evidence: .navigation)
        case .control(let intent):
            guard screen.scanComplete else { throw Guidance("I can’t check all the matching controls. Use the exact label.") }
            if let control = try intent.match(on: screen, menus: false) {
                return step(.click(control, intent.click(for: control, in: screen.app)), review: true, evidence: .intent(intent))
            }
            let current = try await workspace.includingMenus(screen)
            guard current.matchesWindow(of: screen),
                  let command = try intent.match(on: current, menus: true) else {
                throw Guidance("I couldn’t verify that exact action. Name a visible control.")
            }
            return step(.click(command, .single), screen: current, review: true, evidence: .intent(intent))
        case .interact(let name, let kind, let literal):
            let matches = try Targeting.matches(name, in: screen.controls, literalOnly: literal)
            if matches.count > 1 {
                guard matches.count <= 6 else { throw Guidance("There are too many matching controls. Use a more specific name.") }
                let ordered = matches.map(\.control).sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
                return .choices(ordered.map { Proposal(.click($0, kind), on: screen, needsReview: true) })
            }
            if let match = matches.first {
                return step(.click(match.control, kind), review: match.inferred || Commands.constrained(name))
            }
            if let disabled = try Targeting.exact(name, in: screen.disabledSettings) {
                throw Guidance("“\(disabled.title)” is disabled.")
            }
            // An explicitly named on-page button always wins. With no such
            // control, offer browser history for review, never an automatic
            // rewrite of an ambiguous “click the forward button”.
            if kind == .single, !literal, !guiding, PageNavigation.readable(screen),
               let key = PageNavigation.historyButton(name) {
                return step(.key(key), review: true)
            }
            let scope: Targeting.MenuScope = kind != .single ? .none : guiding ? .suggest : .exact
            let (match, current) = try await targeting.fallback(name, on: screen, menus: scope, literalOnly: literal)
            return step(.click(match.control, kind), screen: current, review: match.inferred,
                        evidence: match.inferred ? .suggestion(name) : .native)
        case .toggle(let label, let desired):
            if let disabled = try Targeting.exact(label, in: screen.disabledSettings) {
                if disabled.isOn == desired { return .answer("\(disabled.title) is already \(desired ? "on" : "off").") }
                throw Guidance("“\(disabled.title)” is disabled.")
            }
            let switches = screen.controls.filter { Control.toggleRole($0.role) }
            guard let choice = try await targeting.choose(label, from: switches), let state = choice.control.isOn else {
                throw Guidance("I can’t verify the current state of “\(label)”.")
            }
            let control = choice.control
            if state == desired { return .answer("\(control.title) is already \(desired ? "on" : "off").") }
            if control.role == "AXRadioButton" && !desired { throw Guidance("Select a different option to change this setting.") }
            return step(.click(control, .single), review: choice.inferred, evidence: choice.inferred ? .suggestion(label) : .native)
        case .type(let value, let field):
            if let field {
                guard let choice = try await targeting.choose(field, from: screen.controls.filter(\.editable)) else {
                    throw Guidance("Select \(field) first, then ask me to type.")
                }
                return step(.type(value, choice.control), review: choice.inferred)
            }
            return step(.type(value, screen.focused))
        case .drag(let from, let to):
            guard let a = try await targeting.choose(from, from: screen.controls),
                  let b = try await targeting.choose(to, from: screen.controls), a.control.id != b.control.id else {
                throw Guidance("I need two distinct visible targets to drag between.")
            }
            return step(.drag(a.control, b.control))
        case .findText(let query):
            return .expand([.key(.find), .type(query, field: nil)], inferred: false)
        case .search(let query, let web):
            if web {
                let start: [Command] = screen.app.isBrowser ? [] : [.open("Ardia")]
                return .expand(start + [.key(.address), .type(query, field: nil), .key(.enter)], inferred: false)
            }
            return .expand([.query(query)] + (screen.app.isBrowser ? [.key(.enter)] : []), inferred: false)
        case .query(let query):
            let fields = screen.controls.filter(\.isSearchField)
            if let field = fields.first, fields.count == 1 {
                return step(.type(query, field, replaceExisting: true))
            }
            guard fields.isEmpty else { throw Guidance("There are several search fields. Choose one before typing.") }
            return .expand([.key(screen.app.isBrowser ? .address : .find), .type(query, field: nil)], inferred: false)
        case .ask(let question):
            guard !screen.containsSecrets, !Safety.sensitiveLabel(question) else {
                throw Guidance("I won’t read sensitive information from the screen.")
            }
            if let fact = WindowFact(question) { return .answer(fact.answer(on: screen)) }
            if let answer = try SettingQuestion(question)?.answer(in: screen.readableSettings, complete: screen.scanComplete) {
                return .answer(answer)
            }
            if RowReference.question(question), let row = screen.selectedRow { return .answer("Selected row: " + row.title) }
            return .answer(try await workspace.answer(question, on: screen))
        case .page(let page): return step(try page.resolve(on: screen))
        case .missingMovement: throw Guidance("Which way should I move? Ask again on the page you want me to read.")
        case .goal(let goal):
            if let match = try Targeting.single(goal, in: screen.controls) {
                return step(.click(match.control, .single), review: true)
            }
            guard !inferred else { throw Guidance("I need a more specific action for “\(goal)”.") }
            if goal.after("show", "reveal", "hide", "view", "display", "take me to", "locate", "pick") != nil,
               let selected = try await targeting.suggest(goal, from: screen.controls) {
                return step(.click(selected.control, .single), review: true, evidence: .suggestion(goal))
            }
            let flow = try await reasoning.classify(goal, in: screen.app.name)
            try Task.checkCancellation()
            if let commands = flow?.commands(for: goal, active: screen.app.name), !commands.isEmpty {
                return .expand(commands, inferred: true)
            }
            if guiding {
                let (match, current) = try await targeting.fallback(goal, on: screen, menus: .suggest)
                return step(.click(match.control, .single), screen: current, review: true,
                            evidence: match.inferred ? .suggestion(goal) : .native)
            }
            throw Guidance("I can’t plan that reliably. Name the next control or app.", unmatchedName: true)
        }
    }

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// A dotted filename is not a request to visit a website. Use the same
    /// offline link recognition in every app, including in tab workflows.
    static func webURL(_ input: String) -> URL? {
        var input = input
        if input.localizedCaseInsensitiveContains(" dot ") {
            let host = input.lowercased()
            guard host.utf8.count <= 253,
                  host.wholeMatch(of: /[a-z0-9-]+(?: dot [a-z0-9-]+)+/) != nil else { return nil }
            input = host.replacingOccurrences(of: " dot ", with: ".")
        }
        guard input.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, !input.contains("\\") else { return nil }
        let explicit = input.lowercased().hasPrefix("https://") || input.lowercased().hasPrefix("http://")
        guard explicit || input.contains(".") && !input.contains(":") && !input.contains("@") else { return nil }
        guard let url = URL(string: explicit ? input : "https://" + input),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        if explicit && ["localhost", "[::1]"].contains(host) { return url }
        guard host.contains("."), host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
        }) else { return nil }
        let range = NSRange(host.startIndex..., in: host)
        guard explicit || host.hasSuffix(".dev") || links?.firstMatch(in: host, range: range)?.range == range else { return nil }
        return url
    }
}
