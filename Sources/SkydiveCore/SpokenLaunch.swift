import Foundation

/// Extract one *app-name slot*, never replace words in the transcript. The
/// normal command grammar still owns questions, URLs, fields and multi-step plans.
struct SpokenLaunch: Equatable, Sendable {
    let name: String
    let fused: String?

    private static func argument(_ body: String) -> String? {
        body.after("open", "launch", "start up", "start", "activate", "switch to", "switch back to",
                   "switch over to", "go over to", "bring up", "pull up", "bring", "take me to", "let me see",
                   "go back to", "take me back to", "return to")
    }

    /// Normalize launch scaffolding only around one complete unquoted
    /// clause. In particular, never shave words off a dictation or workflow.
    static func phrase(_ text: String) -> String? {
        guard text.utf8.count <= 256 else { return nil }
        let request = text.after("go ahead and", "hey,", "just", "could we", "can we", "i need you to",
                                 "i’d like you to", "i'd like you to", "i want you to") ?? text
        guard argument(request) != nil || request.after("get", "mind opening", "mind launching") != nil,
              Commands.instructionText(request) == request else { return nil }
        let plain = request.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).trimmed
        var body = plain
        if let comma = body.lastIndex(of: ","),
           ["please", "for me", "thanks", "thank you", "would you", "could you", "can you", "when you can"].contains(String(body[comma...]).words) {
            body = String(body[..<comma]).trimmed
        } else if let simpler = body.before("when you can") { body = simpler }
        guard !Commands.requiresExactLabel(body), !Commands.constrained(body) else { return nil }
        if let name = body.after("get")?.before("open for me", "open") { return "launch " + name }
        if let name = body.after("open up", "mind opening") { return "open " + name }
        if let name = body.after("mind launching", "let me see") { return "launch " + name }
        guard argument(body) != nil else { return nil }
        if let name = body.after("open the application", "open the app", "launch the application", "launch the app") {
            return "launch " + name
        }
        guard request != text || body != plain else { return nil }
        return body
    }

    init?(_ input: String, commands: [Command]) {
        guard commands.count == 1, input.utf8.count <= 256,
              Commands.instructionText(input) == input else { return nil }
        let request = Commands.body(input)
        let phrase = (Self.phrase(request) ?? request).trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).trimmed
        guard !Commands.requiresExactLabel(phrase) else { return nil }
        let body = phrase.before("please", "for me") ?? phrase
        switch commands[0] {
        case .open(let app, _):
            guard Self.argument(body) != nil, !app.contains("."), !app.contains("/") else { return nil }
            name = app
            fused = nil
        case .goal where body.after("start") != nil, .ask where body.after("start") != nil:
            guard let app = body.after("start"), !Commands.constrained(app) else { return nil }
            name = app.before("app", "application") ?? app
            fused = nil
        case .goal where body.hasPrefix("Open") && body.dropFirst(4).first?.isUppercase == true &&
                body.allSatisfy(\.isLetter):
            // A missing word boundary is usable *only* when explicitly
            // taught. Check the unsplit spelling for collisions, too.
            name = String(body.dropFirst(4))
            fused = body
        default: return nil
        }
    }

    func match(_ names: [SpokenName], origin: Session.Origin) throws -> SpokenName? {
        guard origin != .typed, !names.isEmpty else { return nil }
        let key = App.nameKey(name)
        let short = key.before("now")
        let hits = names.filter { $0.key == key || $0.key == short }
        guard hits.count < 2 else { throw Self.conflict }
        return hits.first
    }

    /// A courtesy suffix may itself be part of an app or control name.
    /// Verify the full spelling as well as the shorter taught name.
    func alternative(to alias: SpokenName) -> String? {
        App.nameKey(name) == alias.key ? fused : name
    }

    static let conflict = Guidance("That spoken name could mean more than one thing. Say the app’s full name.")
    static let unavailable = Guidance("The saved app is missing or has changed. Check its entry in Saved.")
}

extension Planner {
    /// Re-resolve all names in a single fresh installed-app snapshot. A
    /// changed bundle must not inherit a saved name or a prior approval.
    func resolve(_ alias: SpokenName, fused: String? = nil) async throws -> App {
        let names = [alias.target.name, alias.spoken] + (fused.map { [$0] } ?? [])
        let apps = try await workspace.resolveCurrent(names)
        try Task.checkCancellation()
        guard apps.count == names.count, let target = apps[0], alias.target.matches(target) else {
            throw SpokenLaunch.unavailable
        }
        guard apps.dropFirst().allSatisfy({ $0 == nil }) else { throw SpokenLaunch.conflict }
        try Safety.checkApp(target)
        return target
    }

    func observe(_ alias: SpokenName, fused: String?) async throws -> (Screen, App) {
        let target = try await resolve(alias, fused: fused)
        let screen = try await workspace.observe(.window, expecting: nil)
        try Task.checkCancellation()
        guard screen.scanComplete, !screen.secure else { throw SpokenLaunch.conflict }
        for name in [alias.spoken, fused].compactMap({ $0 }) {
            let key = Targeting.canonical(name)
            guard !(screen.controls + screen.disabledSettings).contains(where: {
                Targeting.canonical($0.label) == key
            }) else { throw SpokenLaunch.conflict }
        }
        return (screen, target)
    }
}
