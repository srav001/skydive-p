import AppKit
import SkydiveCore
import SkydiveMac
import SkydiveSpeech

/// Only a shared tap/hold key needs a decision deadline. A dedicated
/// voice chord must still be held when its main-thread event arrives.
@MainActor
enum VoiceShortcut {
    static func begin(_ trigger: Trigger, held: @escaping () -> Bool,
                      start: @escaping () -> Void) -> DelayedAction? {
        switch trigger {
        case .none: return nil
        case .instant:
            if held() { start() }
            return nil
        case .command, .control:
            return DelayedAction(after: .milliseconds(190)) { if held() { start() } }
        }
    }
}

/// Selector notifications run on the posting thread, including the system
/// thermal queue. Only the main actor can update speech, models and panels.
final class SystemNotifications: NSObject, Sendable {
    private let fence: InputFence
    private let powerChanged: @MainActor @Sendable () -> Void
    private let stop: @MainActor @Sendable () -> Void

    init(process: NotificationCenter, workspace: NotificationCenter, fence: InputFence,
         powerChanged: @escaping @MainActor @Sendable () -> Void,
         stop: @escaping @MainActor @Sendable () -> Void) {
        self.fence = fence
        self.powerChanged = powerChanged
        self.stop = stop
        super.init()
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            process.addObserver(self, selector: #selector(power(_:)), name: name, object: nil)
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(suspend(_:)), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(suspend(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func power(_ note: Notification) {
        DispatchQueue.main.async { [powerChanged] in powerChanged() }
    }

    @objc private func suspend(_ note: Notification) {
        if Thread.isMainThread { MainActor.assumeIsolated { stop() } }
        else { fence.interrupt(andNotify: stop) }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = Preferences()
    private let settings = SettingsWindow()
    let speech = SpeechInput()
    let brain: LocalIntelligence
    private let fence = InputFence()
    private lazy var desktop = Desktop(intelligence: brain, fence: fence)
    private let saved: SavedItems
    private lazy var session = Session(workspace: desktop, reasoning: brain, saved: saved)
    private var configuredTrigger: Trigger?
    private lazy var monitor = ShortcutMonitor(fence: fence) { [weak self] in self?.gesture($0) }
    private var overlay: CommandPanel?
    private var status: NSStatusItem?
    private var lastApplication: NSRunningApplication?
    private enum Press {
        case waiting(DelayedAction, endOnChord: Bool)
        case speaking
    }
    private var press: Press?
    private var hide: DelayedAction?
    private var voiceIdle: DelayedAction?
    private var windowStream: Task<Void, Never>?
    private var memoryConstrained = false
    private var pendingDisplay: DelayedAction?
    private var pendingWarmup: DelayedAction?
    private var warmup: Task<Void, Never>?
    private var predictedDraft = false
    private var saving: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var pressure: DispatchSourceMemoryPressure?
    private var notifications: SystemNotifications?
    private var continuous = false
    private var micAuthorized = false
    private var awaitingText = false
    private var began: ContinuousClock.Instant?
    private var previous = ""
    private var viewID: UInt64 = 0

    init(brain: LocalIntelligence = LocalIntelligence(), saved: SavedItems = SavedItems()) {
        self.brain = brain
        self.saved = saved
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        prefs.changed = { [weak self] in self?.applyPreferences() }
        settings.recheckPermissions = { [weak prefs] in prefs?.syncPermissions() }
        settings.didClose = { [weak self] in
            self?.lastApplication = nil
            self?.refresh()
        }
        session.onChange = { [weak self] in self?.update($0) }
        speech.onLevel = { [weak self] in self?.overlay?.updateLevel($0) }
        speech.onUncertainMovement = { [weak self] in self?.session.clarifyMovement($0) }
        // Early text can warm local vision, never submit or approve a command.
        speech.onTentativeTranscript = { [weak self] text in
            guard let self, continuous else { return }
            if case .awaitingMessage = session.phase { return }
            anticipate(ScreenDemand.likely(text), submitted: true)
        }
        speech.onTranscript = { [weak self] text in
            guard let self else { return }
            renewVoiceTimeout()
            awaitingText = false
            submit(text, origin: continuous ? .liveMic : .speech)
        }
        speech.onError = { [weak self] error in self?.problem(error.localizedDescription) }
        speech.onSpeechStart = { [weak self] onset in
            guard let self, continuous else { return }
            renewVoiceTimeout()
            updateWindowStream()
            fence.interrupt()
            _ = session.speechBegan(at: onset)
            if let content = BarContent.onSpeechStart(session.phase) { show(content) }
        }
        speech.onStatusChange = { [weak self] new in
            guard let self else { return }
            switch new {
            case .recording:
                renewVoiceTimeout()
                updateWindowStream()
                if prefs.speech == .noInput { prefs.speech = .ready }
                show(.listening)
            case .transcribing:
                began = .now
                awaitingText = true
                show(.transcribing)
            case .idle:
                if awaitingText { problem("Didn’t catch that. Try again.") }
                awaitingText = false
            }
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.memoryConstrained = self.pressure?.data.contains(.normal) != true
                self.powerChanged()
            }
        }
        pressure.activate()
        self.pressure = pressure
        notifications = SystemNotifications(process: .default, workspace: NSWorkspace.shared.notificationCenter,
            fence: fence, powerChanged: { [weak self] in self?.powerChanged() }) { [weak self] in
                guard let self else { return }
                // Dispatch uptime pauses during sleep. End all active deadlines
                // and retire idle models before leaving the console.
                end()
                speech.releaseIfIdle()
                Task { [brain] in await brain.releaseIfIdle() }
            }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeWindowChanged),
                                                              name: name, object: nil)
        }
        powerChanged()
        installMenu()
        refresh()
        if !prefs.welcomed || !prefs.ready { showSettings() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { refresh() }

    private func powerChanged() {
        let budget: SpeechInput.Budget
        if memoryConstrained { budget = .memoryPressure }
        else if LocalIntelligence.overheated { budget = .thermalLimit }
        else { budget = ProcessInfo.processInfo.isLowPowerModeEnabled ? .lowPower : .normal }
        guard budget != speech.budget else { return }
        speech.budget = budget
        stopWindowStream() // apply the new frame interval without restarting the microphone
        updateWindowStream()
        if budget != .normal { anticipate(false) }
        Task { [brain] in
            await brain.setMemoryPressure(budget == .memoryPressure)
            if budget == .lowPower || budget == .thermalLimit { await brain.releaseIfIdle() }
        }
    }

    private func anticipate(_ visual: Bool, submitted: Bool = false) {
        guard visual, speech.budget == .normal else {
            pendingWarmup = nil
            predictedDraft = false
            warmup?.cancel()
            warmup = nil
            return
        }
        guard warmup == nil, submitted || !predictedDraft else { return }
        if submitted {
            pendingWarmup = nil
            warmScreen(typing: false)
        } else if pendingWarmup == nil {
            pendingWarmup = DelayedAction(after: .milliseconds(160)) { [weak self] in
                guard let self else { return }
                pendingWarmup = nil
                predictedDraft = true
                warmScreen(typing: true)
            }
        }
    }

    private func warmScreen(typing: Bool) {
        warmup = Task { [weak self, brain] in
            await brain.anticipateScreen(whileTyping: typing)
            // Replacing the task always cancels it first. A completed lease
            // mustn't suppress a later submission or evict a newer warmup.
            if !Task.isCancelled { self?.warmup = nil }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        end()
        Task {
            await desktop.clear()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func installMenu() {
        let bar = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Skydive Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Skydive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let root = NSMenuItem()
        root.submenu = appMenu
        bar.addItem(root)
        let edit = NSMenu(title: "Edit")
        for (title, selector, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                       ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        bar.addItem(editItem)
        NSApp.mainMenu = bar
    }

    private func refresh() {
        prefs.refresh()
        if !speech.installed { prefs.speech = .missing }
        else if prefs.speech == .missing { prefs.speech = .onDemand }
        applyPreferences()
    }

    private func applyPreferences() {
        if let configuredTrigger, configuredTrigger != prefs.trigger { end() }
        configuredTrigger = prefs.trigger
        monitor.start()
        let allowed = prefs.granted.contains(.microphone)
        if allowed != micAuthorized {
            micAuthorized = allowed
            if !allowed, speech.status != .idle { end() }
            if allowed, prefs.speech == .ready || prefs.speech == .noInput { prepareMicrophone() }
        }
        session.mode = prefs.mode
        session.speed = prefs.speed
        updateWindowStream()
        updateMonitor()
        let needsMenu = prefs.menuIcon || prefs.needsMenu
        if !needsMenu, let status {
            NSStatusBar.system.removeStatusItem(status)
            self.status = nil
        } else if needsMenu && status == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = landingMark
            item.button?.toolTip = "Skydive"
            let menu = NSMenu()
            for (title, action) in [("Type a command", #selector(typeCommand)), ("Start Live Voice", #selector(speak)),
                                    ("Stop", #selector(end)), ("Settings…", #selector(showSettings))] {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit Skydive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            menu.delegate = self
            item.menu = menu
            status = item
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.first { $0.action == #selector(speak) }?.title = continuous ? "End Live Voice" : "Start Live Voice"
        if let previous = menu.items.first(where: { $0.submenu != nil }) { menu.removeItem(previous) }
        guard !saved.routines.isEmpty, saved.issue == nil else { return }
        let routines = NSMenu(title: "Routines")
        for routine in saved.routines {
            let choice = routines.addItem(withTitle: routine.name, action: #selector(runRoutine(_:)), keyEquivalent: "")
            choice.representedObject = routine
            choice.target = self
        }
        let item = NSMenuItem(title: routines.title, action: nil, keyEquivalent: "")
        item.submenu = routines
        menu.insertItem(item, at: 2)
    }

    @objc private func runRoutine(_ item: NSMenuItem) {
        guard let routine = item.representedObject as? Routine, saved.routines.contains(routine) else { return }
        returnToApp()
        cancelVoice()
        submit("Run my “\(routine.name)”")
    }

    @objc private func showSettings() { presentSettings(permissions: false) }

    private func presentSettings(permissions: Bool) {
        end()
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            lastApplication = front
        }
        prefs.refresh()
        let library = SavedLibrary(session: session) { [desktop] in await desktop.applicationChoices() }
        settings.show(settings: prefs, permissions: permissions, library: library) { [weak self] action in
            guard let self else { return }
            switch action {
            case .type: typeCommand()
            case .speak: speak()
            case .prepare: prepareModels()
            case .clear: end(); prefs.response = nil
            case .quit: NSApp.terminate(nil)
            }
        }
    }

    private func prepareModels() {
        guard !prefs.preparing else { return }
        prefs.preparing = true
        Task {
            defer { prefs.preparing = false }
            do {
                prefs.speech = .preparing
                try await speech.prepareSpeechModel()
                prefs.speech = .ready
                if micAuthorized { prepareMicrophone() }
            } catch SpeechError.modelUnavailable { prefs.speech = .missing }
            catch { prefs.speech = .failed }
            guard LocalIntelligence.installed else { prefs.engine = .missing; return }
            prefs.engine = .preparing
            do {
                try await brain.prepare()
                prefs.engine = .ready
            } catch { prefs.engine = .failed }
        }
    }

    private func prepareMicrophone() {
        guard speech.status == .idle else { return }
        do { try speech.prepare(); prefs.speech = .ready }
        catch { prefs.speech = .noInput }
    }

    private func returnToApp() {
        guard settings.visible else { return }
        // A shortcut can come from another app while Settings is in the
        // background. Never reactivate the app that originally opened it.
        let restore = NSApp.isActive
        let previous = lastApplication
        settings.close()
        guard restore else { return }
        if let previous, !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            _ = previous.activate()
        } else { NSApp.hide(nil) }
    }

    private func updateMonitor() {
        let working: Bool
        switch (session.phase, press) {
        case (.planning, _), (.acting, _): working = true
        // Arm takeover before key-up. The tap ignores pointer motion while
        // held, then protects the entire release-to-transcript interval.
        case (_, .speaking) where speech.status == .recording: working = true
        default: working = awaitingText
        }
        monitor.configure(trigger: prefs.trigger, open: overlay != nil, working: working,
                          watchingChat: continuous && (session.messageTimeRemaining ?? .zero) > .zero)
    }

    private func gesture(_ event: Gesture) {
        switch event {
        case .down:
            let interruptedVoice = speech.status != .idle
            if interruptedVoice {
                pendingDisplay = nil
                began = nil
                cancelVoice()
            }
            session.interrupt()
            if let delay = VoiceShortcut.begin(prefs.trigger, held: { [weak self] in self?.monitor.holding == true },
                                               start: { [weak self] in
                self?.press = .speaking
                self?.startVoice(live: false)
            }) {
                press = .waiting(delay, endOnChord: interruptedVoice)
            }
        case .up:
            guard let press else { return }
            self.press = nil
            if case .speaking = press { speech.finish() }
            else if case .waiting(_, true) = press { end() }
            else if overlay?.typing == true { end() }
            else if prefs.tapForVoice && micAuthorized { startVoice(live: true) }
            else { typeCommand() }
        case .chord:
            if case .waiting(_, false) = press { press = nil }
            else if press != nil { end() }
        case .takeover:
            if awaitingText || continuous && session.messageTimeRemaining != nil { end() }
            else { session.interrupt() }
        case .escape: end()
        }
    }

    @objc private func typeCommand() {
        returnToApp()
        session.interrupt()
        cancelVoice()
        show(.typing(previous))
    }

    @objc private func speak() {
        if speech.status == .recording && !continuous { speech.finish() }
        else if continuous { end() }
        else { startVoice(live: true) }
    }

    private func startVoice(live: Bool) {
        anticipate(false)
        returnToApp()
        session.interrupt()
        overlay?.resignText()
        cancelVoice()
        guard Access.microphone.granted else {
            problem("Allow microphone access to speak commands, or use the keyboard instead.", permission: Access.microphone.name)
            return
        }
        continuous = live
        session.setLiveVoice(live)
        speech.start(continuous: live)
    }

    private func cancelVoice() {
        voiceIdle = nil
        stopWindowStream()
        session.setLiveVoice(false)
        continuous = false
        awaitingText = false
        speech.cancel()
    }

    @objc private func activeWindowChanged() {
        guard continuous else { return }
        stopWindowStream()
        updateWindowStream()
    }

    private func stopWindowStream() {
        windowStream?.cancel()
        windowStream = nil
    }

    private var liveScreenEnabled: Bool {
        continuous && prefs.liveScreen && prefs.granted.contains(.screen)
            && speech.budget.allowsLiveWork
    }

    private func updateWindowStream() {
        guard liveScreenEnabled, speech.status == .recording else { stopWindowStream(); return }
        guard windowStream == nil else {
            Task { [desktop] in await desktop.recheckWindow() }
            return
        }
        windowStream = Task { [weak self, desktop] in
            await desktop.watchWindow()
            if !Task.isCancelled { self?.windowStream = nil }
        }
    }

    // Independent of transient receipts, hover and approval cards. A live
    // microphone must never outlast the visible session or sit open forever.
    private func renewVoiceTimeout() {
        guard continuous else { return }
        voiceIdle = DelayedAction(after: .seconds(300)) { [weak self] in self?.end() }
    }

    private func submit(_ text: String, origin: Session.Origin = .typed, correcting: Bool = false) {
        overlay?.resignText()
        if session.endsSession(text, origin: origin) { end(); return }
        guard enableInput() else { return }
        if !prefs.welcomed { prefs.welcomed = true }
        cleanup?.cancel()
        began = began ?? .now
        if case .awaitingMessage = session.phase { anticipate(false) }
        else { anticipate(ScreenDemand.likely(text), submitted: true) }
        let revision = session.revision
        session.submit(text, origin: origin, correcting: correcting)
        if revision == session.revision {
            // An ignored reply must not start a new action or timing interval.
            fence.interrupt()
            began = nil
        }
        previous = session.request
    }

    private func enableInput() -> Bool {
        guard Access.input.granted else {
            problem("Skydive needs this so Escape or moving the mouse can stop an action.", permission: Access.input.name)
            return false
        }
        guard monitor.running else {
            problem("The stop shortcut isn’t running. Quit and reopen Skydive before trying again.")
            return false
        }
        guard fence.arm() else { end(); return false }
        return true
    }

    private func update(_ phase: Phase) {
        switch phase {
        case .idle: return
        case .planning: break
        default:
            anticipate(false)
            if case .acting = phase {} else { fence.interrupt() }
            if let began {
                let time = began.duration(to: .now).components
                prefs.response = "\(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000) ms"
                self.began = nil
            }
        }
        switch phase {
        case .result: clearObservation(keepingWindow: session.hasFollowUp, keepingDraft: session.keepsChatDraft)
        case .clarifying: clearObservation(keepingWindow: session.hasFollowUp)
        case .awaitingMessage(_, .some): clearObservation(keepingWindow: true)
        case .stopped: clearObservation()
        case .paused where !session.canResume: clearObservation()
        default: break
        }
        if case .stopped(let issue) = phase, issue.permission != nil {
            cancelVoice()
            if let app = issue.controlTarget {
                show(.control(app, asked: false))
                return
            }
        }
        if case .awaitingMessage = phase {
            show(continuous ? .listening : .typing(""))
            return
        }
        if case .clarifying(_, let deadline) = phase {
            show(.listening)
            dismissAfter(ContinuousClock.now.duration(to: deadline), keepListening: true)
            return
        }
        show(.task(phase))
        if case .result(let text) = phase, !session.hasAnswer, session.suggestion == nil, text.count <= 65 {
            dismissAfter(continuous ? .milliseconds(1100) : .seconds(session.hasFollowUp || session.canSave ? 8 : 3),
                         keepListening: continuous)
        }
    }

    private func problem(_ message: String, permission: String? = nil) {
        anticipate(false)
        fence.interrupt()
        began = nil
        cancelVoice()
        session.close()
        clearObservation()
        show(.task(.stopped(Guidance(message, permission: permission))))
    }

    private func show(_ content: BarContent) {
        saving?.cancel()
        saving = nil
        hide = nil
        pendingDisplay = nil
        viewID &+= 1
        let id = viewID, revision = session.revision
        if overlay == nil { overlay = CommandPanel() }
        updateMonitor()
        // A warm transcription or a direct lookup often finishes within one
        // frame. Invalidate old controls now, but don't lay out a flash of UI
        // on the audio critical path. The Stop button always remains live.
        let delay: Int
        switch content {
        case .transcribing: delay = 48
        case .task(.planning): delay = 65
        case .task(.acting(let p)) where p.action.target == nil || session.speed == .instant: delay = 45
        case .listening, .task(.acting), .typing: delay = 0
        default:
            // The live microphone already has its own five-minute idle
            // deadline. A two-minute card timeout must not silently end it.
            if let remaining = session.sendTimeRemaining {
                hide = DelayedAction(after: remaining) { [weak self] in self?.session.expireSend(revision: revision) }
            } else if !continuous { dismissAfter(.seconds(120)) }
            delay = 0
        }
        if let remaining = session.messageTimeRemaining, remaining > .zero {
            dismissAfter(remaining, keepListening: continuous)
        }
        if delay == 0 { display(content, id: id, revision: revision) }
        else {
            pendingDisplay = DelayedAction(after: .milliseconds(delay)) { [weak self] in
                self?.display(content, id: id, revision: revision)
            }
        }
    }

    private func display(_ content: BarContent, id: UInt64, revision: UInt64) {
        let mode: Mode
        if case .typing = content { mode = session.mode } else { mode = session.requestMode }
        let suggestion: SpokenName?
        if case .task(.result) = content { suggestion = session.suggestion } else { suggestion = nil }
        let prompt: String?
        if case .awaitingMessage(let send, _) = session.phase, session.messageTimeRemaining != .zero {
            prompt = send ? "What should I send to ChatGPT?" : "What should I draft in ChatGPT?"
        } else if case .clarifying(let question, let deadline) = session.phase, .now < deadline {
            prompt = question.prompt
        } else if case .typing(_, _, true) = content, case .reviewing(let proposal, _) = session.phase,
                  proposal.action.isMessageSubmission {
            prompt = "Edit your ChatGPT draft"
        } else { prompt = nil }
        overlay?.present(BarState(
            content: content, mode: mode, request: session.request, plan: session.plan,
            completed: session.completed, continuous: continuous, liveScreen: liveScreenEnabled, messagePrompt: prompt,
            resume: session.canResume, answer: session.hasAnswer,
            suggestion: suggestion, canSave: session.canSave, saved: saved,
            event: { [weak self] action in
                guard let self else { return }
                if case .stop = action { end(); return }
                guard viewID == id else { return }
                switch action {
                case .hover(let inside):
                    guard case .task(.result(let text)) = content, text.count <= 65 else { return }
                    dismissAfter(.seconds(inside ? 120 : 8), keepListening: continuous)
                case .proposeSave: session.proposeSave(revision: revision)
                case .saveRoutine(let name): save(name, revision: revision, id: id)
                case .rememberName: save(nil, revision: revision, id: id)
                case .screenHint(let visual): anticipate(visual)
                case .send(let text):
                    if case .typing(_, _, let correcting) = content { submit(text, correcting: correcting) }
                case .speak: speak()
                case .type: typeCommand()
                case .edit:
                    cancelVoice()
                    if case .task(.reviewing(let proposal, _)) = content,
                       case .sendMessage(let text, _, _) = proposal.action {
                        show(.typing("", draft: text, correcting: true))
                    } else { show(.typing(previous, draft: previous, correcting: true)) }
                case .choose(let index): session.choose(index, revision: revision)
                case .stop: break
                case .settings: showSettings()
                case .permissions: presentSettings(permissions: true)
                case .askForControl:
                    guard case .control(let app, false) = content, session.revision == revision else { return }
                    do {
                        try prefs.requestControl(of: app)
                        show(.control(app, asked: true))
                    } catch { problem(error.localizedDescription) }
                case .manageControl:
                    guard case .control(let app, _) = content, Access.perApp else { return }
                    prefs.selectControlTarget(app)
                    Access.accessibility.openSettings()
                case .toggleMode:
                    guard case .typing(_, _, let correcting) = content else { return }
                    prefs.mode = prefs.mode == .guide ? .run : .guide
                    show(.typing(previous, draft: overlay?.draft ?? "", correcting: correcting))
                case .pause: session.interrupt()
                case .resume: if enableInput() { session.resume() }
                case .show: session.showMe(revision: revision)
                case .next: session.nextGuide(revision: revision)
                case .confirm(let allow): if enableInput() { session.confirm(revision: revision, allowApp: allow) }
                }
            }
        ))
    }

    private func save(_ name: String?, revision: UInt64, id: UInt64) {
        guard saving == nil else { return }
        saving = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                if let name { try await session.saveRoutine(name, revision: revision) }
                else { try await session.rememberName(revision: revision) }
            } catch {
                guard id == viewID, !Task.isCancelled else { return }
                saving = nil
                overlay?.saveFailed(error.localizedDescription)
            }
        }
    }

    private func dismissAfter(_ duration: Duration, keepListening: Bool = false) {
        hide = DelayedAction(after: duration) { [weak self] in
            guard let self else { return }
            // A press already in progress owns the next presentation. If it
            // becomes an ordinary shortcut instead, dismiss the expired one.
            if case .waiting(let deadline, _) = press {
                press = .waiting(deadline, endOnChord: true)
                return
            }
            if continuous && keepListening { show(.listening) } else { end() }
        }
    }

    private func clearObservation(keepingWindow: Bool = false, keepingDraft: Bool = false) {
        cleanup?.cancel()
        cleanup = Task { [desktop, brain] in
            await desktop.clear(keepingWindow: keepingWindow, keepingDraft: keepingDraft)
            if !Task.isCancelled { await brain.forgetScreen() }
        }
    }

    @objc private func end() {
        anticipate(false)
        saving?.cancel()
        saving = nil
        viewID &+= 1
        fence.interrupt()
        press = nil
        hide = nil
        pendingDisplay = nil
        began = nil
        cancelVoice()
        session.close()
        overlay?.hide()
        overlay = nil
        previous = ""
        updateMonitor()
        clearObservation()
    }
}
