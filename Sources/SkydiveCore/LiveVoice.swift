import Foundation

/// A live session is explicit, visible, temporary and independent of app
/// trust. This can remove only an ordinary app prompt. Safety.inspect still
/// blocks secure input and requires review for consequential/inferred steps.
package enum LiveVoice {
    /// Classify only an exact, single movement. An independent acoustic
    /// reading can veto a direction, never substitute a different one.
    package static func movement(_ text: String) -> (question: Question, action: Action)? {
        let action: Action
        if let direction = Commands.scrollAmount(Commands.phrase(text).words) {
            action = .scroll(direction, nil)
        } else {
            guard let commands = try? Commands.parse(text), commands.count == 1 else { return nil }
            switch commands[0] {
            case .page(let page): action = page.action
            case .key(let key): action = .key(key)
            case .scroll(let direction): action = .scroll(direction, nil)
            default: return nil
            }
        }
        switch action {
        case .scroll(.pageUp, _), .scroll(.pageDown, _): return (.pageStep, action)
        case .scroll(.top, _), .scroll(.bottom, _): return (.edge, action)
        case .scroll: return (.scroll, action)
        case .key(.zoomIn), .key(.zoomOut): return (.zoom, action)
        case .key(.back), .key(.forward): return (.history, action)
        case .key(.nextTab), .key(.previousTab): return (.tab, action)
        default: return nil
        }
    }

    /// Ask for the missing slot, never substitute the closest sounding
    /// action. A complete unrelated command can always replace the question.
    package enum Question: Sendable {
        case scroll, pageStep, zoom, application, tab, history, edge, target, listening, repetition

        package var prompt: String {
            switch self {
            case .scroll: "“Scroll the page up a little” or “Scroll the page down a little”?"
            case .pageStep: "“Go up a page” or “Go down a page”?"
            case .zoom: "“Zoom in a little” or “Zoom out a little”?"
            case .application: "Which app? Say its name, then “app”."
            case .tab: "Which tab? “The previous one” or “The next one”?"
            case .history: "“Go back one page” or “Go forward one page”?"
            case .edge: "“Scroll to the top” or “Scroll to the bottom”?"
            case .target: "Say a label or a new command."
            case .listening: "Say “Stop listening” or a new command."
            case .repetition: "Say “Again” to repeat the movement, or give a new command."
            }
        }

        // A trailing question mark alone isn't a request to read the screen.
        // These cues may ask for clarification, but never authorize an action.
        private static let requests: Set<Substring> = [
            "make", "change", "switch", "bring", "put", "move", "hide", "reveal", "open", "close",
            "click", "select", "press", "tap", "increase", "reduce", "decrease", "restore", "go",
            "navigate", "take", "jump", "scroll", "zoom", "turn", "set", "send", "type", "write"
        ]

        /// A recognizer may punctuate an incomplete request as a question.
        /// Keep real screen questions read-only and existing control names
        /// available. A partial match can only ask, never select an action.
        static func clarification(for command: Command, on screen: Screen) throws -> Self? {
            let task: String
            switch command {
            case .goal(let text), .missingMovement(let text, _): task = text
            case .ask(let text) where !Commands.isQuestion(text): task = Commands.phrase(text)
            default: return nil
            }
            guard task.utf8.count <= 110, Commands.instructionText(task) == task,
                  !Commands.constrained(task), !Commands.requiresExactLabel(task) else { return nil }
            guard let topic = topic(task.words) else {
                if case .ask = command, let verb = task.words.split(separator: " ").first,
                   requests.contains(verb), screen.scanComplete, !Safety.sensitiveLabel(task) { return .target }
                return nil
            }
            if [.tab, .history, .edge].contains(topic), !PageNavigation.readable(screen) { return nil }
            guard try Targeting.matches(task, in: screen.controls, hints: false).isEmpty else { return nil }
            return topic
        }

        private static func topic(_ words: String) -> Self? {
            if ["zoom", "zooming", "zoom the page"].contains(words) { return .zoom }
            if words.wholeMatch(of: /(?:switch|change|cycle|move|go)(?: between| through)? (?:browser )?tabs/) != nil ||
                words.wholeMatch(of: /(?:move|go|switch) (?:one|a) (?:tap|tab) to the (?:left|right)/) != nil ||
                PageNavigation.otherTab(words) { return .tab }
            return movement(words)
        }

        /// Only these prompts can be followed by a pending view question.
        static func movement(_ words: String) -> Self? {
            if words == "scroll" || words == "scrolling" { return .scroll }
            if let tail = words.after("scroll"), tail.after("to", "in", "inside", "through") == nil {
                return Commands.fullScreenStep(tail) == nil ? .scroll : .pageStep
            }
            if words.wholeMatch(of: /(?:go|move|navigate) (?:(?:back|forward)(?: (?:one |a )?[a-z]+)? )?(?:in|through) (?:(?:the |my )?(?:browser|(?:browser |browsing )?history)|(?:this|the current) tab)/) != nil { return .history }
            if words.wholeMatch(of: /(?:take|go|move|jump)(?: [a-z]+){0,3} the (?:top|bottom)(?: of (?:this|the) (?:page|webpage|site))?/) != nil { return .edge }
            return nil
        }

        enum Reply { case resolve(Command), repeatPrompt, newRequest }

        func answer(_ text: String, in context: Outcome? = nil) -> Reply {
            let input = Commands.phrase(text.trimmed)
            guard !input.isEmpty, input.utf8.count <= 80, Commands.instructionText(input) == input else { return .newRequest }
            if self != .application {
                let reply = FollowUp(input, answering: self)
                if case .direction(let movement) = reply { return .resolve(movement) }
                if self == .repetition, reply == .again, let step = context?.repeatable { return .resolve(step) }
            }
            let name = input.after("i meant", "i mean") ?? input
            if self == .target, context?.labelHints.contains(Targeting.canonical(name).hashValue) == true {
                // A visible caption like “Next Tab” or “Open Finder” is
                // still a name. Session resolves the literal again for review.
                return .resolve(.interact(name, .single, literal: true))
            }
            let unclear: Reply = name.contains(" ") ? .newRequest : .repeatPrompt
            guard !Commands.constrained(name), !["yes", "okay", "ok", "sure", "go ahead"].contains(name.words),
                  let commands = try? Commands.parse(name), commands.count == 1 else { return unclear }
            let command = commands[0]
            switch self {
            case .listening: return .newRequest
            case .repetition: break
            case .scroll:
                if case .scroll = command { return .resolve(command) }
            case .pageStep:
                if command == .scroll(.pageUp) || command == .scroll(.pageDown) { return .resolve(command) }
            case .zoom:
                if command == .key(.zoomIn) || command == .key(.zoomOut) { return .resolve(command) }
            case .tab, .history, .edge:
                let page: PageNavigation?
                if case .page(let value) = command { page = value }
                else { page = PageNavigation(reply: command) }
                if let page {
                    switch (self, page.action) {
                    case (.tab, .key(.nextTab)), (.tab, .key(.previousTab)),
                         (.history, .key(.back)), (.history, .key(.forward)),
                         (.edge, .scroll(.top, _)), (.edge, .scroll(.bottom, _)):
                        return .resolve(.page(page))
                    default: return .newRequest
                    }
                }
            case .target:
                // A short answer supplies only a name. Even if it sounds
                // like “Close” or “Return”, it cannot authorize a shortcut.
                switch command {
                case .goal: break
                case .key where !name.contains(" "): break
                default: return .newRequest
                }
                return .resolve(.interact(name, .single, literal: true))
            case .application:
                // Only the exact app resolver may consume a short answer,
                // never URL, control, model or spoken-name fallback.
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }),
                      name.split(separator: " ").count <= 4,
                      case .goal = command else { return .newRequest }
                let app = name.before("app", "application").map { $0.after("the") ?? $0 } ?? name
                return .resolve(.open(app, applicationOnly: true))
            }
            if case .goal = command, let first = name.words.split(separator: " ").first {
                // A garbled short answer is not a new goal. Keep the same
                // prompt and deadline, while explicit instructions can replace it.
                return Self.requests.contains(first) ? .newRequest : .repeatPrompt
            }
            return .newRequest
        }
    }

    /// A recognizer can put a period after a subordinate clause. Don't
    /// detach “cancel the operation” from “if the connection drops”.
    /// This only extends a pause; it never supplies or approves an action.
    package static func unfinished(_ text: String) -> Bool {
        let words = text.words
        if ["actually", "instead", "please", "skydive", "sky dive", "hey skydive", "hey sky dive",
            "i mean", "i meant", "don t", "do not", "never", "if", "unless"].contains(words) { return true }
        if words.after("if", "unless", "only if", "provided that", "as soon as", "as long as",
                       "before", "after", "until", "in case", "please don t", "please do not") != nil { return true }
        if let clause = words.after("when"), clause.after("is", "are", "does", "do", "did", "will", "can") == nil {
            return true
        }
        if words.before("and then", "then", "and", "but", "unless", "if", "do not", "don t") != nil { return true }
        // Require a reporting phrase, not just a trailing verb: “what
        // I said was…” introduces a quote, “tell me what the fee is”
        // and “read what the label says” are complete requests.
        let subject = words.before("is", "are", "was", "were")
        if let subject, subject.wholeMatch(of: /(?:a|an|the|another|my|your) (?:[a-z]+ )?(?:example|phrase|quote|sentence|instruction|command|word)(?: (?:in|on|from) .+)?/) != nil { return true }
        guard (subject ?? words).before("said", "says", "say", "reads", "asked me", "told me") != nil else { return false }
        return subject != nil || (!words.hasPrefix("what ") && !words.contains(" what "))
    }

    /// New speech has already interrupted the task. An unclear request
    /// about listening is not a screen target or approval to do anything.
    static func needsStopHint(_ command: Command, text: String) -> Bool {
        guard text.utf8.count <= 110, Commands.instructionText(text) == text else { return false }
        switch command {
        case .control, .goal:
            if text.words.wholeMatch(of: /(?:please )?(?:wait|hold on|hang on|pause)(?:(?: for)? (?:a|one) (?:moment|second|bit))?(?: please)?/) != nil { return true }
        default: return false
        }
        guard case .goal(let task) = command else { return false }
        let words = task.words
        return words.before("listening session", "voice session", "live session") != nil ||
            words.wholeMatch(of: /(?:wait|hold on|hang on)(?: [a-z]+){1,3} (?:the|this|that) (?:current )?(?:task|operation|command|action|request)/) != nil
    }

    package static func endsSession(_ text: String) -> Bool {
        guard text.utf8.count <= 160 else { return false }
        var intent = text.words
        // Courtesy and urgency can surround the instruction in either
        // order. Never match a substring in dictation or a condition.
        for _ in 0..<6 {
            guard let rest = intent.before("please", "skydive", "sky dive", "skydived", "sky dived", "thank you", "thanks", "right now", "for now",
                                           "now", "immediately", "right away", "right there", "here", "for a bit") ??
                    intent.after("hey skydive", "hey sky dive", "skydive", "sky dive", "please",
                                 "you can", "go ahead and", "could you", "can you", "would you",
                                 "okay", "ok", "just", "i want you to", "i need you to", "let s",
                                 "no", "hold on", "actually", "on second thought", "never mind",
                                 "that s enough", "that s all for now", "that s all") else { break }
            intent = rest
        }
        if ["never mind", "nevermind", "that s all", "that s enough", "scratch that",
            "turn off listening", "stop scrolling", "stop doing that"].contains(intent) { return true }
        if intent.wholeMatch(of: /(?:stop |cancel )*(?:stop|cancel|abort)/) != nil { return true }
        guard let object = intent.after("stop", "cancel", "end", "quit", "abort", "call off") else { return false }
        if ["that", "it", "this", "listening", "listening to me", "recording"].contains(object) { return true }
        if object.wholeMatch(of: /(?:what|whatever) you (?:re|are) (?:doing|working on)/) != nil { return true }
        let task = object.after("this", "that", "the", "my", "your") ?? object
        return task.wholeMatch(of: /(?:current |last )?(?:command|action|request|task|operation|(?:voice |live |live voice |listening )?session)(?: in progress)?/) != nil
    }

    static func ordinary(_ proposal: Proposal, after key: Shortcut? = nil) -> Bool {
        guard !proposal.needsReview, !proposal.screen.secure else { return false }
        switch proposal.action {
        case .launch, .folder, .scroll: return true
        case .type(let text, let field?, false):
            if proposal.isMessageDraft { return true }
            guard let key, field == proposal.screen.focused, field.source == .accessibility,
                  field.acceptsInput(after: key), !Safety.sensitiveLabel(text) else { return false }
            // The native executor binds the preceding shortcut to a verified
            // blank document or selected Find query under this request ID.
            return (key == .new && proposal.app.isEditor) || key == .find
        case .type: return proposal.isMessageDraft
        case .key(let key):
            switch key {
            case .new: return proposal.app.isEditor
            case .selectToLineEnd: return proposal.app.isEditor && proposal.screen.focused?.editable == true
            case .back, .forward: return proposal.app.isBrowser && proposal.screen.scanComplete && !proposal.screen.containsSecrets
            case .find, .findNext, .findPrevious, .zoomIn, .zoomOut, .resetZoom, .minimize,
                 .newTab, .nextTab, .previousTab, .address, .lineStart, .lineEnd, .documentStart, .documentEnd:
                return true
            default: return false
            }
        case .click(let target, .single):
            guard target.source == .accessibility, proposal.screen.scanComplete else { return false }
            if target.editable, target == (try? ChatComposer.field(on: proposal.screen)) { return true }
            return target.isSearchField || ["AXTab", "AXDisclosureTriangle"].contains(target.role)
                || target.role == "AXButton" && ["sidebar", "show sidebar", "hide sidebar",
                                                "toggle sidebar", "search", "find"].contains(target.label.words)
        default: return false
        }
    }

    /// This is not a generic “yes” recognizer. Quotes, questions, modifiers
    /// and extra clauses must not authorize an external action.
    static func confirmsSend(_ text: String) -> Bool {
        let phrase = text.trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        return ["send it", "send it now", "send the message", "yes, send it", "yes send it",
                "go ahead and send it", "send it to chatgpt"].contains(phrase)
    }
}
