import Foundation

package enum Mode: String, CaseIterable, Sendable { case guide = "Preview", run = "Do it" }

package enum Phase {
    case idle
    case planning
    case awaitingMessage(send: Bool, here: Outcome? = nil)
    case clarifying(LiveVoice.Question, until: ContinuousClock.Instant)
    case reviewing(Proposal, Review?)
    case choosing([Proposal])
    case saving(RoutineDraft)
    case guiding(Proposal)
    case acting(Proposal)
    case paused(String, review: (Proposal, Review?)? = nil)
    case result(String)
    case stopped(Guidance)

    /// Keep a paused review bound to its original observation, not whatever
    /// happens to have focus when the user resumes or corrects the text.
    fileprivate var heldReview: (Proposal, Review?)? {
        switch self {
        case .reviewing(let proposal, let reason): (proposal, reason)
        case .paused(_, let review): review
        default: nil
        }
    }

    package var busy: Bool {
        switch self {
        case .planning, .reviewing, .guiding, .acting: true
        default: false
        }
    }
}

/// One request at a time. No action queue lives in the model or desktop driver:
/// every step requires a new observation and a permit for that exact step.
@MainActor
package final class Session {
    package private(set) var phase: Phase = .idle {
        didSet {
            revision &+= 1
            spokenReview = nil
            // The deadline belongs to the draft's review, not a rendering of
            // its card. Pausing and resuming cannot grant another 30 seconds.
            if handsFree, phase.heldReview?.0.action.isMessageSubmission == true {
                voiceReview = (voiceReview?.expires ?? now() + .seconds(30), nil)
            } else { voiceReview = nil }
            onChange?(phase)
            // Layout can itself hold up a queued mic callback. Do not count
            // that time, or time spent paused, as reading this presentation.
            if case .reviewing = phase { voiceReview?.ready = now() + .milliseconds(400) }
        }
    }
    package private(set) var revision: UInt64 = 0
    package private(set) var request = ""
    package private(set) var completed = 0
    package private(set) var hasAnswer = false
    package private(set) var allowed = Set<String>()
    package var onChange: ((Phase) -> Void)?
    package var speed: CursorSpeed = .smooth
    package var mode: Mode = .guide {
        didSet { if mode != oldValue { revokeAccess() } }
    }
    // Neither kind of open microphone inherits or extends app grants. A
    // deliberate Live Voice session permits only a small set of direct actions.
    package enum Origin: Sendable { case typed, speech, liveMic }
    private var origin: Origin = .typed
    private var liveVoice = false
    private var handsFree: Bool { liveVoice && origin == .liveMic }
    private var voiceReview: (expires: ContinuousClock.Instant, ready: ContinuousClock.Instant?)?
    package var sendTimeRemaining: Duration? {
        voiceReview.map { max(.zero, $0.expires - now()) }
    }
    private var spokenReview: UInt64?
    package var requestMode: Mode { handsFree ? .run : origin == .liveMic || running != nil ? .guide : mode }
    package var canResume: Bool { !pending.isEmpty }
    package var plan: [String] { pending.map { $0.command.description } }
    package var hasFollowUp: Bool { outcome != nil || options != nil }
    package var keepsChatDraft: Bool { handsFree && chatDraft != nil }
    package var messageTimeRemaining: Duration? {
        guard case .awaitingMessage(_, let here?) = phase else { return nil }
        return max(.zero, now().duration(to: here.expires))
    }

    package func endsSession(_ text: String, origin: Origin) -> Bool {
        // Esc is always available. In a typed reply the words “stop” and
        // “never mind” are literal text, not microphone controls.
        if case .awaitingMessage = phase, origin == .typed { return false }
        return LiveVoice.endsSession(text)
    }

    private struct Step {
        let command: Command
        let inferred: Bool
        var binding: AppBinding?
        var replyTo: Outcome?
    }
    private let planner: Planner
    package let saved: SavedItems
    private var heard: SpokenLaunch?
    private var alias: SpokenName?
    private var correction: SpokenLaunch?
    package private(set) var suggestion: SpokenName?
    private var requestID = UUID()
    private var pending: [Step] = []
    private var active: Task<Void, Never>?
    private var expectedApp: App?
    private var expectedWindow: Int?
    private var expectedField: Shortcut?
    private struct ChatDraft {
        let window: WindowProof
        let text: String
        let expires: ContinuousClock.Instant
    }
    private var chatDraft: ChatDraft?
    private var approvedApp: String?
    private var guiding = false
    private var summary = ""
    private let now: () -> ContinuousClock.Instant
    private var options: Options?
    private var outcome: Outcome?
    private var reference: Outcome?
    private var searchQuery: String?
    private var recording: RoutineTrace?
    private var running: Routine?
    private var draft: RoutineDraft?
    package var canSave: Bool {
        guard case .result = phase, let draft else { return false }
        return suggestion == nil && draft.steps.count > 1 && draft.expires > now()
    }

    package init(workspace: any Workspace, reasoning: any Reasoning, saved: SavedItems = SavedItems(),
                 now: @escaping () -> ContinuousClock.Instant = { .now }) {
        planner = Planner(workspace: workspace, reasoning: reasoning)
        self.saved = saved
        self.now = now
    }

    package func setLiveVoice(_ active: Bool) {
        guard liveVoice != active else { return }
        if liveVoice && !active, case .result = phase { clearContext() }
        if !active, case .clarifying = phase { stop() }
        liveVoice = active
        spokenReview = nil
        voiceReview = nil
    }

    /// Only a fresh speech onset *after* a visible Send review can confirm it.
    /// A late decode, a new request or another review invalidates that turn.
    package func speechBegan(at onset: ContinuousClock.Instant) -> Bool {
        // A new utterance begun after the prompt disappeared is independent.
        // A reply already in flight is still data; the dispatch check below
        // rejects it on expiry rather than running its words as instructions.
        let expiry: ContinuousClock.Instant? = switch phase {
        case .awaitingMessage(_, let here): here?.expires
        case .clarifying(_, let deadline): deadline
        default: nil
        }
        if let expiry, onset >= expiry, onset <= now() { stop() }
        spokenReview = nil
        if handsFree, case .reviewing = phase, let review = voiceReview {
            if let ready = review.ready, onset >= ready, onset <= now() { spokenReview = revision }
            return true
        }
        interrupt()
        return false
    }

    package func submit(_ text: String, origin: Origin = .typed, correcting: Bool = false) {
        let onset = spokenReview
        spokenReview = nil
        let continuingVoice = origin == .liveMic && handsFree
        // A courteous tail may fall after the endpoint ("Notes, … please").
        // It is neither a new instruction nor a confirmation. Inside a
        // message prompt it remains literal dictation, including “Thanks”.
        if origin == .liveMic, case .result = phase,
           ["please", "thanks", "thank you"].contains(text.words) { return }
        let spokenSend = continuingVoice && LiveVoice.confirmsSend(text)
        if continuingVoice, let remaining = sendTimeRemaining, case .reviewing = phase {
            guard remaining > .zero else { expireSend(revision: revision); return }
            if spokenSend {
                guard onset == revision else { return }
                confirm(revision: revision)
                return
            }
            if ["yes", "okay", "ok", "sure", "go ahead", "send", "send that message"].contains(text.words) {
                return
            }
        }
        // The reply to “What should I send?” is data, even if it looks like
        // a command, a routine or an approval. Never run it as an instruction.
        let reply: [Step]?
        if case .awaitingMessage(let send, let here) = phase {
            guard !text.trimmed.isEmpty, text.utf8.count <= 8192 else { return }
            let message = Command.message(text.trimmed, send: send, target: here == nil ? .named : .here)
            reply = Planner.steps([message]).map { Step(command: $0, inferred: false, replyTo: here) }
        } else { reply = nil }
        let follow = reply == nil ? FollowUp(text, after: continuingVoice ? outcome?.repeatable : nil) : nil
        if case .pick(let pick) = follow {
            if case .choosing(let list) = phase, !pick.resultsOnly {
                if origin == .liveMic { self.origin = origin }
                let index = pick.index(count: list.count, current: nil, roleAt: { list[$0].action.target?.role }) ?? -1
                // A number in text or speech carries no spatial evidence.
                // Only the physical picker can resolve indistinguishable
                // badges in the current native observation.
                if list.indices.contains(index), options == nil {
                    pending.removeAll()
                    phase = .stopped(Options.changed)
                    return
                }
                if pick.guide { guiding = true }
                choose(index, revision: revision)
                return
            }
            if let options, let index = options.index(pick), !guiding,
               (origin != .liveMic && self.origin != .liveMic) || (continuingVoice && options.selection != nil) {
                switch phase {
                case .result, .reviewing, .paused(_, .some):
                    guiding = pick.guide
                    select(index, in: options, prompt: text, origin: origin)
                    return
                default: break
                }
            }
        }
        let previous = outcome
        let recent = draft
        let editingMessage = origin == .typed && correcting && phase.heldReview?.0.action.isMessageSubmission == true
        let priorDraft = continuingVoice || editingMessage ? chatDraft : nil
        clearContext()
        // Only the pencil on an unresolved, deliberate voice launch can
        // connect two requests. A subsequent unrelated launch cannot teach.
        if correcting, origin == .typed, self.origin == .speech, case .stopped(let issue) = phase,
           issue.permission == nil, alias == nil { correction = heard }
        else { correction = nil }
        suggestion = nil
        heard = nil
        alias = nil
        self.origin = origin
        active?.cancel()
        completed = 0
        hasAnswer = false
        request = text.trimmed
        expectedApp = nil
        expectedWindow = nil
        expectedField = nil
        approvedApp = nil
        guiding = false
        summary = ""
        pending.removeAll()
        do {
            if let reply {
                requestID = UUID()
                pending = reply
                continueTask()
                return
            }
            let instruction = request.after("actually,", "actually", "instead,", "instead", "no,") ?? request
            let recipe = RoutineRequest(request)
            let replacement = editingMessage ? request :
                instruction.after("change that to", "change it to", "replace that with", "make that")?.unquoted
            // A correction edits only our own last verified insertion. It
            // keeps the native request identity but never the send approval.
            // "Send that message" can request a review of our last draft,
            // but isn't one of the verbs that can confirm the review itself.
            if let priorDraft, replacement != nil || spokenSend || continuingVoice && text.words == "send that message" {
                let send: Bool
                switch phase {
                case .reviewing(let proposal, _):
                    guard case .sendMessage = proposal.action else { throw Options.changed }
                    send = true
                case .result: send = replacement == nil
                default: throw Options.changed
                }
                guard priorDraft.expires > now() else { throw Options.changed }
                chatDraft = priorDraft
                expectedApp = priorDraft.window.app
                expectedWindow = priorDraft.window.id
                let commands: [Command]
                if let replacement {
                    commands = Planner.steps([.message(replacement, send: send, target: .replacing(priorDraft.text))])
                } else {
                    // “Draft” alone never arms Send. Show a new review first.
                    commands = [.sendMessage(priorDraft.text)]
                }
                pending = commands.map { Step(command: $0, inferred: false) }
                continueTask()
                return
            }
            if let replacement,
               phase.heldReview != nil || recipe == nil {
                // A replacement is data, even when it sounds like a shortcut.
                // Reuse the reviewed field, selection and request identity. Never
                // carry a trailing submit, send or other command into this edit.
                guard let (prior, _) = phase.heldReview, case .type(_, let field, let replace) = prior.action else {
                    if case .pick = follow { throw Options.changed }
                    throw Guidance("There’s no pending text to change. Say “Type” followed by the new text.")
                }
                let value = replacement
                let revised = Proposal(.type(value, field, replaceExisting: replace), on: prior.screen,
                                       needsReview: true, evidence: prior.evidence)
                _ = try Safety.inspect(revised, allowed: [])
                let edit: Command = replace ? .query(value) : .type(value, field: field?.title)
                pending = [Step(command: edit, inferred: true)]
                phase = .reviewing(revised, .once(replace ? "Replace the search text and stop here." : "Check the new text. I’ll stop after this edit."))
                return
            }
            requestID = UUID()
            if continuingVoice, case .clarifying(let question, let deadline) = phase {
                switch question.answer(text, in: previous) {
                case .resolve(let command):
                    if now() >= deadline {
                        // A complete new instruction is independent. A bare
                        // “Down” must never turn into an unrelated key press.
                        if (try? Commands.parse(text)) == [command] { break }
                        throw Options.changed
                    }
                    if question == .target {
                        guard let previous else { throw Options.changed }
                        // Bind lookup to the question's window. The review
                        // then retains that exact observation until approved.
                        pending = [Step(command: command, inferred: true, replyTo: previous)]
                    } else {
                        if question != .application {
                            guard let previous else { throw Options.changed }
                            reference = previous
                        }
                        pending = [Step(command: command, inferred: false)]
                        if command.movesView, let read = previous?.readAfterReply {
                            pending.append(Step(command: .ask(read), inferred: false))
                        }
                    }
                    continueTask(appReplyUntil: question == .application ? deadline : nil)
                    return
                case .repeatPrompt where now() < deadline:
                    outcome = previous
                    phase = .clarifying(question, until: deadline)
                    return
                default: break
                }
            }
            if let recipe {
                guard origin != .liveMic else { throw Guidance("Use the keyboard or hold the voice shortcut for routines.") }
                allowed.removeAll()
                try saved.checkCurrent()
                switch recipe {
                case .invalid: throw Guidance("Give the routine a name.")
                case .save(let name, let count):
                    guard case .result = phase, let recent, recent.expires > now(),
                          count == nil || count == recent.steps.count else { throw Routine.unsupported }
                    let title = name.isEmpty ? "" : try Routine.validateName(name)
                    draft = RoutineDraft(name: title, steps: recent.steps, expires: now() + .seconds(120))
                case .run(let name):
                    let title = try Routine.validateName(name)
                    guard let item = saved.routines.first(where: { $0.key == Routine.key(title) }) else {
                        throw Guidance("I couldn’t find that routine. Check its name in Saved.")
                    }
                    running = item
                    request = item.name
                    pending = item.steps.flatMap { step in
                        step.commands.map { Step(command: $0, inferred: false, binding: step.app) }
                    }
                }
                continueTask()
                return
            }
            if let follow {
                guard case .result = phase, origin != .liveMic || continuingVoice,
                      let previous, previous.expires > now() else {
                    throw Options.changed
                }
                let command: Command
                switch follow {
                case .again:
                    guard let repeatable = previous.repeatable else { throw Guidance("Give the full instruction again.") }
                    command = repeatable
                case .clarifyRepeat:
                    outcome = previous
                    phase = .clarifying(.repetition, until: previous.expires)
                    return
                case .scroll(let reverse):
                    command = try previous.scroll(reverse: reverse)
                case .direction(let movement): command = movement
                case .bookmark:
                    guard previous.page != nil else { throw Guidance("I couldn’t verify that page. Open it in a browser first.") }
                    command = .key(.bookmark)
                case .pick, .unresolved: throw Options.changed
                }
                reference = previous
                expectedApp = previous.window.app
                expectedWindow = previous.window.id
                allowed.removeAll()
                pending = [Step(command: command, inferred: !continuingVoice)]
                continueTask()
                return
            }
            let guide = Commands.guidance(instruction)
            guiding = guide != nil
            let liveRequest = handsFree && !guiding
            var commands = try Commands.parse(guide ?? instruction, clarifying: liveRequest)
            if liveRequest, commands.count == 1, LiveVoice.needsStopHint(commands[0], text: instruction) {
                phase = .clarifying(.listening, until: now() + .seconds(20))
                return
            }
            if case .message(nil, let send, .named) = commands.first {
                guard !guiding else { throw Guidance("Include the message to preview a walkthrough.") }
                phase = .awaitingMessage(send: send)
                return
            }
            if case .control(let intent) = commands.first, intent.guide { guiding = true }
            if !guiding, let launch = SpokenLaunch(instruction, commands: commands) {
                if origin != .typed { heard = launch }
                if let name = try launch.match(saved.names, origin: origin) {
                    alias = name
                    commands = [.open(name.target.name)]
                }
            } else { correction = nil }
            pending = Planner.steps(commands).map { Step(command: $0, inferred: alias != nil) }
            if origin != .liveMic, !guiding, alias == nil { recording = RoutineTrace() }
            continueTask()
        } catch {
            phase = .stopped(Guidance(error))
        }
    }

    /// Neither recognizing the correction nor confirming its launch saves
    /// anything. The receipt has a separate, revision-bound Remember button.
    package func rememberName(revision: UInt64) async throws {
        guard self.revision == revision, case .result = phase, let suggestion else { return }
        _ = try await planner.resolve(suggestion, fused: correction?.fused)
        try Task.checkCancellation()
        guard self.revision == revision, self.suggestion == suggestion else { return }
        try saved.add(suggestion)
        self.suggestion = nil
        correction = nil
        phase = .result("Saved “\(suggestion.spoken)” for voice")
    }

    package func addName(_ name: SpokenName) async throws {
        _ = try await planner.resolve(name)
        try Task.checkCancellation()
        try saved.add(name)
    }

    private func clearContext() {
        chatDraft = nil
        recording = nil
        running = nil
        draft = nil
        outcome = nil
        options = nil
        reference = nil
        searchQuery = nil
    }

    private func select(_ index: Int, in choices: Options, prompt: String? = nil, origin: Origin) {
        recording = nil
        draft = nil
        if let prompt {
            request = prompt.trimmed
            self.origin = origin
            requestID = UUID()
            approvedApp = nil
            allowed.removeAll()
        }
        if case .search = choices.source {
            completed = 0
            pending = [Step(command: .result(index + 1), inferred: true)]
            summary = ""
            hasAnswer = false
        }
        outcome = nil
        expectedApp = choices.anchor.app
        expectedWindow = choices.anchor.id
        options = choices
        options?.selection = index
        continueTask()
    }

    /// Picking a number locates the intended target. It never confirms it.
    package func choose(_ index: Int, revision: UInt64) {
        guard revision == self.revision, case .choosing(let options) = phase else { return }
        // An answer temporarily replaces the picker with the command field
        // or waveform. Re-present it if the number didn't name a target.
        guard options.indices.contains(index) else { phase = .choosing(options); return }
        if let choices = self.options {
            select(index, in: choices, origin: origin)
            return
        }
        let selected = options[index]
        do {
            let review = try Safety.inspect(selected, allowed: grants(for: selected))
            phase = guiding ? .guiding(selected) : .reviewing(selected, review)
        } catch {
            pending.removeAll()
            phase = .stopped(Guidance(error))
        }
    }

    /// The physical review control or the one-shot, draft-bound Send turn.
    package func confirm(revision: UInt64, allowApp: Bool = false) {
        guard revision == self.revision, case let .reviewing(proposal, review) = phase else { return }
        if sendTimeRemaining == .zero { expireSend(revision: revision); return }
        if review == .app || review == nil {
            approvedApp = proposal.app.bundle
            if allowApp && origin != .liveMic && requestMode == .run { allowed.insert(proposal.app.bundle) }
        }
        continueTask(approved: proposal)
    }

    package func expireSend(revision: UInt64) {
        guard revision == self.revision, voiceReview != nil else { return }
        pending.removeAll()
        clearContext()
        phase = .stopped(Guidance("I left the draft in ChatGPT. The time to confirm has passed."))
    }

    /// Guidance never dispatches. Only the user's “Next” advances a manual
    /// step, and the next target is located in a fresh observation.
    package func showMe(revision: UInt64) {
        guard revision == self.revision, case let .reviewing(proposal, _) = phase else { return }
        approvedApp = nil
        guiding = true
        phase = .guiding(proposal)
    }

    package func nextGuide(revision: UInt64) {
        guard revision == self.revision, case .guiding(let proposal) = phase, !pending.isEmpty else { return }
        clearContext()
        finishStep()
        expectedApp = proposal.app
        expectedWindow = nil
        if pending.isEmpty { phase = .result("End of guide") }
        else { continueTask() }
    }

    package func interrupt() {
        guard phase.busy else { return }
        active?.cancel()
        approvedApp = nil
        if case .acting = phase {
            // Cancellation may have arrived between posting and observation. Do not
            // risk repeating a partially applied action or continuing past it.
            pending.removeAll()
            clearContext()
            phase = .paused("Check the last action before giving another instruction.")
        } else {
            phase = .paused("You’re in control.", review: phase.heldReview)
        }
    }

    package func resume() {
        guard case .paused = phase, canResume else { return }
        if let (proposal, reason) = phase.heldReview {
            phase = .reviewing(proposal, reason)
            return
        }
        continueTask()
    }

    package func stop() {
        active?.cancel()
        active = nil
        clearContext()
        pending.removeAll()
        request = ""
        origin = .typed
        heard = nil
        alias = nil
        correction = nil
        suggestion = nil
        summary = ""
        expectedApp = nil
        expectedField = nil
        hasAnswer = false
        expectedWindow = nil
        approvedApp = nil
        completed = 0
        phase = .idle
    }

    package func close() {
        setLiveVoice(false)
        allowed.removeAll()
        stop()
    }

    package func revokeAccess() {
        allowed.removeAll()
        approvedApp = nil
        if case .result = phase { clearContext() }
        interrupt()
    }

    /// Conflicting acoustic readings are not commands. Bind the question to
    /// a fresh window without ever putting either direction in the plan.
    package func clarifyMovement(_ question: LiveVoice.Question) {
        guard liveVoice else { return }
        // Never reinterpret dictated message text or extend an existing deadline.
        switch phase {
        case .awaitingMessage, .clarifying: return
        default: break
        }
        stop()
        origin = .liveMic
        continueTask(clarifying: question)
    }

    private func continueTask(approved: Proposal? = nil, appReplyUntil: ContinuousClock.Instant? = nil,
                              clarifying: LiveVoice.Question? = nil) {
        active?.cancel()
        active = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                if let clarifying {
                    let screen = try await planner.workspace.observe(.window, expecting: nil)
                    try Safety.checkApp(screen.app)
                    guard screen.scanComplete, let window = WindowProof(screen),
                          !screen.app.isBrowser || PageNavigation.readable(screen) else { throw Options.changed }
                    try ask(clarifying, in: window, on: screen)
                    return
                }
                if let approved { try await execute(approved, confirmed: true) }
                try await advance()
            } catch {
                guard !Task.isCancelled else { return }
                let failure = Guidance(error)
                let deadline = appReplyUntil ?? now() + .seconds(20)
                let askApp = handsFree && !guiding && completed == 0 && pending.count == 1 &&
                    (heard != nil || appReplyUntil != nil) && deadline > now() && alias == nil && failure.unmatchedName
                clearContext()
                pending.removeAll()
                if failure.permission != nil {
                    approvedApp = nil
                    allowed.removeAll()
                }
                phase = askApp ? .clarifying(.application, until: deadline) : .stopped(failure)
            }
        }
        phase = .planning
    }

    private func ask(_ question: LiveVoice.Question, in window: WindowProof, on screen: Screen) throws {
        try Task.checkCancellation()
        let deadline = pending.first?.replyTo?.expires ?? now() + .seconds(20)
        guard deadline > now() else { throw Options.changed }
        outcome = Outcome(window: window, expires: deadline, repeatable: nil)
        if question == .target {
            outcome?.labelHints = Set(screen.controls.lazy.filter { !$0.label.isEmpty }
                .map { Targeting.canonical($0.label).hashValue })
        }
        if case .missingMovement(_, let read) = pending.first?.command { outcome?.readAfterReply = read }
        pending.removeAll()
        phase = .clarifying(question, until: deadline)
    }

    private func advance() async throws {
        if let draft {
            try await preflight(draft.steps, name: draft.name, saving: true)
            phase = .saving(draft)
            return
        }
        if completed == 0, let running { try await preflight(running.steps, name: running.name, saving: false) }
        if completed == 0, pending.count > 1 { try await planner.checkDestinations(pending.map(\.command)) }
        while let next = pending.first {
            try Task.checkCancellation()
            guard completed + pending.count <= 20 else { throw Guidance("That request needs too many steps. Split it into smaller tasks.") }
            if case .planning = phase {} else { phase = .planning }
            try Task.checkCancellation()
            let screen: Screen, destination: App?
            if let options, let selection = options.selection {
                let proposal = try await reevaluate(options)
                let reason = try Safety.inspect(proposal, allowed: [])
                if guiding { phase = .guiding(proposal) }
                else if case .search = options.source, let id = proposal.action.target?.id,
                        let host = proposal.screen.resultLinks[id]?.host {
                    phase = .reviewing(proposal, .once("Result \(selection + 1) of \(options.count) · \(host)"))
                } else { phase = .reviewing(proposal, reason) }
                return
            } else if let alias {
                (screen, destination) = try await checkAlias(alias)
            } else if let window = next.replyTo ?? reference {
                screen = try await check(window, detail: next.command.detail)
                destination = nil
            } else {
                (screen, destination) = try await planner.observe(next.command, expecting: expectedApp)
            }
            try Task.checkCancellation()
            try Safety.checkApp(screen.app)
            if next.binding != nil && screen.containsSecrets { throw Routine.unsupported }
            guard !screen.secure else { throw Guidance("Finish secure input or the permission request first.") }
            if next.command == .key(.new), pending.dropFirst().first?.command.writesToFocus == true, !screen.app.isEditor {
                throw Guidance("Open the new window and select the destination field first.")
            }
            if copyingToDocument, screen.focused?.acceptsInput(after: .new) != true,
               !(expectedField == .address && screen.focused?.acceptsInput(after: .address) == true) {
                throw Guidance("Select the source text in a document first. I couldn’t verify a text source.")
            }
            if next.command.writesToFocus, let expectedField, screen.focused?.acceptsInput(after: expectedField) != true {
                throw Guidance("The expected text field isn’t focused. Select where the text should go first.")
            }
            if let expectedApp, !expectedApp.matches(screen.app) {
                throw Guidance("The active app changed. Give the next instruction in \(screen.app.name).")
            }
            if let expectedWindow, screen.windowID != expectedWindow {
                throw Guidance("The active window changed. Give the next instruction in the intended window.")
            }
            switch next.command {
            case .sendMessage(let text), .message(_, _, .replacing(let text)):
                guard let chatDraft, WindowProof(screen) == chatDraft.window,
                      text.utf16.elementsEqual(chatDraft.text.utf16) else {
                    throw Guidance("The conversation changed. I didn’t press Send.")
                }
            default: break
            }
            expectedApp = screen.app
            expectedWindow = screen.windowID
            let conversational = handsFree && !guiding && completed == 0 && pending.count == 1 &&
                (!next.inferred || next.replyTo != nil) && (!screen.app.isBrowser || screen.documentURL != nil)
            let context = conversational ? WindowProof(screen) : nil
            if let context, let question = try LiveVoice.Question.clarification(for: next.command, on: screen) {
                try ask(question, in: context, on: screen)
                return
            }
            let resolution: Resolution
            do {
                resolution = try await planner.resolve(next.command, on: screen, destination: destination,
                                                        inferred: next.inferred, guiding: guiding, binding: next.binding)
            } catch let issue as Guidance where issue.unmatchedName && heard == nil {
                guard let context, screen.scanComplete else { throw issue }
                switch next.command {
                case .goal(let name), .interact(let name, .single, _):
                    guard Commands.instructionText(name) == name, !Commands.constrained(name),
                          !Commands.requiresExactLabel(name), !Safety.sensitiveLabel(name) else { throw issue }
                    try ask(.target, in: context, on: screen)
                    return
                default: throw issue
                }
            }
            try Task.checkCancellation()
            switch resolution {
            case .askMessage(let send, let window):
                guard !guiding, pending.count == 1, !next.inferred, running == nil else {
                    throw Guidance("Include the message to preview a walkthrough.")
                }
                pending.removeAll()
                phase = .awaitingMessage(send: send, here: Outcome(window: window, expires: now() + .seconds(60), repeatable: nil))
                return
            case .expand(let commands, let inferred):
                guard running == nil else { throw Routine.unsupported }
                if inferred { recording = nil }
                if pending.count == 1, case .search(let query, _) = next.command, !Safety.sensitiveLabel(query) {
                    searchQuery = query
                }
                try await planner.checkDestinations(commands)
                try Task.checkCancellation()
                pending.replaceSubrange(0..<1, with: commands.map { Step(command: $0, inferred: next.inferred || inferred) })
            case .answer(let text):
                // A request to open the already active app verified a
                // precondition (not a dispatch). Preserve its explicit app
                // requirement when the rest of the plan becomes a routine.
                if case .open = next.command, let destination, destination.matches(screen.app), !next.inferred {
                    if recording?.activeApp(on: screen) != true { recording = nil }
                } else { recording = nil }
                if case .ask = next.command { hasAnswer = true }
                summary = text
                pending.removeFirst()
            case .choices(let options):
                guard running == nil else { throw Routine.unsupported }
                recording = nil
                if case .interact(let name, let kind, let literal) = next.command {
                    self.options = Options(.controls(name, kind, literal), on: screen, expires: now() + .seconds(45))
                }
                phase = .choosing(options)
                return
            case .step(let proposal):
                var review = try Safety.inspect(proposal, allowed: grants(for: proposal))
                if let binding = next.binding {
                    guard binding.matches(proposal.app) else { throw Routine.unavailable }
                    if review == nil || review == .app { review = .once("Review this routine step on this Mac.") }
                }
                if let alias { review = .once("“\(alias.spoken)” is your spoken name for \(alias.target.name).") }
                if guiding { phase = .guiding(proposal); return }
                // Recognizing the instruction correctly doesn't guarantee
                // each dictated word was heard correctly. Even an approved
                // editor must show the actual insertion before modifying it.
                if case .type = proposal.action, origin != .typed, expectedField != .find,
                   !(handsFree && LiveVoice.ordinary(proposal, after: expectedField)),
                   review == nil || review == .app {
                    review = .once("Check the transcribed words and destination.")
                }
                switch proposal.action {
                case .type, .key, .sendMessage:
                    try await planner.workspace.bindInput(proposal, requestID: requestID)
                    try Task.checkCancellation()
                default: break
                }
                if review != nil {
                    phase = .reviewing(proposal, review)
                    return
                }
                try await execute(proposal, confirmed: false)
            }
        }
        try Task.checkCancellation()
        if let steps = recording?.completed {
            draft = RoutineDraft(name: "", steps: steps, expires: now() + .seconds(30))
        }
        recording = nil
        phase = .result(summary.isEmpty ? "Done." : summary)
    }

    /// Never select every file in Finder or copy a sidebar/search field
    /// just because the requested text document isn't focused. Check before
    /// both Command-A and Command-C, including in explicitly chained steps.
    private var copyingToDocument: Bool {
        var steps = pending[...]
        if steps.first?.command == .key(.selectAll) { steps = steps.dropFirst() }
        guard steps.first?.command == .key(.copy) else { return false }
        steps = steps.dropFirst()
        if case .open = steps.first?.command { steps = steps.dropFirst() }
        return steps.first?.command == .key(.new) && steps.dropFirst().first?.command == .key(.paste)
    }

    private func checkAlias(_ name: SpokenName) async throws -> (Screen, App) {
        try saved.checkCurrent()
        let result = try await planner.observe(name, fused: heard?.alternative(to: name))
        try Task.checkCancellation()
        try saved.checkCurrent()
        guard saved.names.contains(name) else { throw SpokenLaunch.unavailable }
        return result
    }

    private func execute(_ reviewed: Proposal, confirmed: Bool) async throws {
        try Task.checkCancellation()
        var proposal = reviewed
        if let options, options.selection != nil {
            guard confirmed else { throw Options.changed }
            proposal = try await reevaluate(options)
            self.options = nil
        } else if let reference, let step = pending.first {
            guard confirmed || handsFree && LiveVoice.ordinary(reviewed) else { throw Options.changed }
            let screen = try await check(reference, detail: step.command.detail)
            proposal = Proposal(reviewed.action, on: screen, needsReview: reviewed.needsReview, evidence: reviewed.evidence)
            self.reference = nil
        } else if let alias {
            let (live, app) = try await checkAlias(alias)
            guard confirmed, case .launch(let destination) = reviewed.action,
                  destination.matches(app), live.matchesWindow(of: reviewed.screen) else {
                throw Guidance("The app or window changed. Ask again in the intended window.")
            }
            proposal = Proposal(.launch(app), on: live, needsReview: true)
        }
        if let binding = pending.first?.binding {
            guard confirmed, let running, saved.routines.contains(running), binding.matches(proposal.app) else {
                throw Routine.unavailable
            }
            try await preflight(running.steps, name: running.name, saving: false)
        }
        let permit = try Safety.authorize(proposal, allowed: grants(for: proposal), confirmed: confirmed, requestID: requestID,
                                          next: pending.dropFirst().first?.command)
        phase = .acting(proposal)
        try Task.checkCancellation()
        let result = try await planner.workspace.perform(permit, speed: speed)
        try Task.checkCancellation()
        switch result {
        case .unverified(let reason): throw Guidance(reason)
        case .verified:
            expectedApp = proposal.app
            expectedWindow = nil
        case .verifiedIn(let app, let windowID), .atScrollEdge(let app, let windowID):
            guard proposal.app.matches(app) else { throw Guidance("The active app changed.") }
            expectedApp = app
            expectedWindow = windowID
        case .navigated(let page):
            guard proposal.app.matches(page.app) else { throw Guidance("The active app changed.") }
            expectedApp = page.app
            expectedWindow = page.id
        }
        if pending.count == 2, pending[0].command.movesView, case .ask = pending[1].command {
            let view: WindowProof?
            switch (proposal.action, result) {
            case (.scroll, _): view = WindowProof(proposal.screen)
            case (.key, .navigated(let destination)): view = destination
            default: view = nil
            }
            guard let view, view.id == expectedWindow, view.id == proposal.screen.windowID,
                  !view.app.isBrowser || view.document != nil else {
                throw Guidance("I couldn’t verify the destination. Ask again on the page you want me to read.")
            }
            pending[1].replyTo = Outcome(window: view, expires: now() + .seconds(20), repeatable: nil)
        }
        if case .atScrollEdge = result, case .scroll(let direction, _) = proposal.action {
            let edge = switch direction {
            case .up, .pageUp, .top: "top"
            case .down, .pageDown, .bottom: "bottom"
            case .left, .right: direction.rawValue + " edge"
            }
            summary = "Already at the \(edge)."
            if pending.count > 1, direction != .top, direction != .bottom {
                throw Guidance(summary + " I didn’t run the next step.")
            }
        }
        if let step = pending.first, step.inferred || recording?.append(step.command, verified: proposal) != true {
            recording = nil
        }
        if proposal.isMessageDraft, case .type(let text, _, _) = proposal.action, let window = WindowProof(proposal.screen) {
            chatDraft = ChatDraft(window: window, text: text, expires: now() + .seconds(60))
        } else { chatDraft = nil }
        finishStep()
        if pending.isEmpty, origin != .liveMic || handsFree && Outcome.repeatable(proposal.action) != nil,
           let app = expectedApp, let window = expectedWindow {
            try await rememberOutcome(of: proposal, app: app, window: window)
        }
        if pending.isEmpty, completed == 1, let correction, case .launch(let app) = proposal.action,
           let candidate = try? SpokenName(correction.name, for: app),
           !saved.names.contains(where: { $0.key == candidate.key }),
           (try? await planner.resolve(candidate, fused: correction.fused)) != nil {
            try Task.checkCancellation()
            suggestion = candidate
        }
        try Task.checkCancellation()
        hasAnswer = false
        if case .atScrollEdge = result { return }
        if case .sendMessage = proposal.action { summary = proposal.action.receipt }
        else if proposal.isMessageDraft { summary = "Drafted in ChatGPT" }
        else { summary = completed == 1 ? proposal.action.receipt : "Finished \(completed) steps" }
    }

    private func reevaluate(_ choices: Options) async throws -> Proposal {
        guard choices.expires > now() else { throw Options.changed }
        let screen = try await planner.workspace.observe(choices.detail, expecting: choices.anchor.app)
        try Task.checkCancellation()
        return try choices.recheck(on: screen, now: now())
    }

    private func check(_ reference: Outcome, detail: ScreenDetail) async throws -> Screen {
        guard reference.expires > now() else { throw Options.changed }
        let screen = try await planner.workspace.observe(detail, expecting: reference.window.app)
        try Task.checkCancellation()
        guard reference.expires > now(), WindowProof(screen) == reference.window else { throw Options.changed }
        return screen
    }

    private func rememberOutcome(of proposal: Proposal, app: App, window: Int) async throws {
        let source = proposal.screen
        let expires = now() + .seconds(20)
        if completed == 1, let replay = Outcome.repeatable(proposal.action), let proof = WindowProof(source),
           proof.app == app, proof.id == window, !app.isBrowser || proof.document != nil {
            outcome = Outcome(window: proof, expires: expires, repeatable: replay)
            return
        }
        guard app.isBrowser else { return }
        let search = searchQuery
        searchQuery = nil
        let destination: URL?
        switch proposal.action {
        case .key(.enter) where search != nil: destination = nil
        case .click(let item, _) where source.resultLinks[item.id] != nil: destination = source.resultLinks[item.id]
        case .visit(let url, _): destination = url
        default: return
        }
        guard let page = try? await planner.workspace.observe(search != nil ? .results : .window, expecting: app) else { return }
        try Task.checkCancellation()
        guard let proof = WindowProof(page), proof.app == app, proof.id == window,
              let url = proof.document, url.canBookmark else { return }
        if let search {
            guard url.displaysSearch(search) else { return }
            options = Options(.search, on: page, expires: expires)
        } else if url != destination { return }
        outcome = Outcome(window: proof, expires: expires, repeatable: nil)
    }

    private func finishStep() {
        let command = pending.removeFirst().command
        if case .key(let key) = command, [.new, .find, .address].contains(key) { expectedField = key }
        else { expectedField = nil }
        completed += 1
    }

    package func proposeSave(revision: UInt64) {
        guard revision == self.revision, canSave else { return }
        submit("Save as a routine")
    }

    package func saveRoutine(_ name: String, revision: UInt64) async throws {
        guard revision == self.revision, case .saving(let draft) = phase else { return }
        let item = try Routine(name, steps: draft.steps)
        try await preflight(item.steps, name: item.name, saving: true)
        try Task.checkCancellation()
        guard revision == self.revision, case .saving = phase else { return }
        guard draft.expires > now() else { throw Routine.unsupported }
        try saved.add(item)
        clearContext()
        phase = .result("Saved “\(item.name)”")
    }

    private func preflight(_ steps: [RoutineStep], name: String, saving: Bool) async throws {
        try saved.checkCurrent()
        if saving, !name.isEmpty { try saved.checkSpace(for: Routine.key(name)) }
        let bindings = steps.map(\.app)
        let names = bindings.map(\.name) + (name.isEmpty ? [] : Array(Set([name, Routine.key(name)])))
        let apps = try await planner.workspace.resolveCurrent(names)
        try Task.checkCancellation()
        guard apps.count == names.count else { throw Routine.unavailable }
        if apps.dropFirst(bindings.count).contains(where: { $0 != nil }) { throw Routine.conflict }
        var checked = Set<String>()
        for (i, binding) in bindings.enumerated() {
            guard let app = apps[i], binding.matches(app) else { throw Routine.unavailable }
            try Safety.checkApp(app)
            if steps[i].operation != .open, checked.insert(app.bundle).inserted {
                try await planner.workspace.requireControl(of: app)
                try Task.checkCancellation()
            }
        }
        try saved.checkCurrent()
        if let running, !saved.routines.contains(running) { throw Routine.unavailable }
    }

    private func grants(for proposal: Proposal) -> Set<String> {
        if handsFree && LiveVoice.ordinary(proposal, after: expectedField) { return [proposal.app.bundle] }
        var scope = requestMode == .run && origin != .liveMic ? allowed : []
        if let approvedApp { scope.insert(approvedApp) }
        return scope
    }
}
