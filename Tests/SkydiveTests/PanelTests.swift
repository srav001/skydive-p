import AppKit
import ScreenCaptureKit
import SkydiveCore
import SkydiveMac
import Testing
@testable import Skydive

@MainActor
@Test(.timeLimit(.minutes(1))) func replacingDeadlinesDropsAlreadyScheduledActions() async throws {
    var fired = [Int]()
    let (events, sink) = AsyncStream<Int>.makeStream()
    var deadline: DelayedAction?
    for i in 0...100 {
        deadline = DelayedAction(after: .zero) { fired.append(i); sink.yield(i) }
    }
    // AppKit can be laying out every panel on this same actor. Test the
    // cancellation boundary, not how fast another test finishes.
    var iterator = events.makeAsyncIterator()
    let first = await iterator.next()
    #expect(first == 100)
    sink.finish()
    withExtendedLifetime(deadline) { #expect(fired == [100]) }
}

@MainActor
@Test func speechWithoutATranscriptKeepsTheCurrentPrompt() {
    let screen = Screen(app: App("Fixture", bundle: "local.test"), controls: [])
    let review = Proposal(.key(.enter), on: screen)
    for phase in [Phase.awaitingMessage(send: true), .paused("Check it"), .reviewing(review, .app),
                  .choosing([review]), .guiding(review), .clarifying(.scroll, until: .now + .seconds(20))] {
        #expect(BarContent.onSpeechStart(phase) == nil)
    }
    for phase in [Phase.idle, .result("Finished"), .stopped(Guidance("Unclear"))] {
        guard case .listening = BarContent.onSpeechStart(phase) else {
            Issue.record("Old status still covers the next command"); return
        }
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"))
func keyboardDeliversTheWholeCommandOnlyOnReturn() {
    let phrase = "To send a message in ChatGPT app."
    var submitted = [String]()
    var stopped = 0
    let field = CommandField(previous: phrase, draft: "") { event in
        switch event {
        case .send(let value): submitted.append(value)
        case .stop: stopped += 1
        default: break
        }
    }
    let editor = NSTextView()
    func key(_ command: Selector) {
        #expect(field.control(field, textView: editor, doCommandBy: command))
    }
    editor.string = "  "
    key(#selector(NSResponder.insertNewline(_:)))
    key(#selector(NSResponder.moveUp(_:)))
    #expect(editor.string == phrase && submitted.isEmpty)
    key(#selector(NSResponder.insertNewline(_:)))
    editor.string = "Cancel this command"
    key(#selector(NSResponder.cancelOperation(_:)))
    #expect(submitted == [phrase] && stopped == 1)
}

@MainActor
@Test func placeBarClearOfTarget() {
    let bounds = CGRect(x: -1512, y: 20, width: 1512, height: 820)
    let size = CGSize(width: 480, height: 62)
    let topTarget = CommandPanel.cocoaRect(CGRect(x: -850, y: 100, width: 200, height: 46), top: 900)
    let bottom = CommandPanel.position(size: size, available: bounds, avoiding: [topTarget])
    #expect(bottom.minY == bounds.minY + 8)
    #expect(bottom.midX == bounds.midX)
    let above = CommandPanel.position(size: size, available: bounds, avoiding: [bottom])
    #expect(above.maxY == bounds.maxY - 8)
    #expect(bounds.contains(above))
}

@MainActor
@Test func reviewShowsBothDragEndpointsAndFitsBetweenDistinctTargets() {
    let bounds = CGRect(x: -1500, y: 25, width: 1500, height: 950)
    let size = CGSize(width: 416, height: 280)
    let bottom = CGRect(x: -790, y: 35, width: 90, height: 30)
    let top = CGRect(x: -790, y: 900, width: 90, height: 30)
    let a = Control(0, role: "AXRow", label: "Photo", rect: bottom)
    let b = Control(1, role: "AXRow", label: "Album", rect: top)
    let drag = Proposal(.drag(a, b), on: Screen(app: App("Photos", bundle: "test")))
    let state = BarState(content: .task(.reviewing(drag, .once("Check both items."))))
    #expect(state.targets == [a, b])
    let frame = CommandPanel.position(size: size, available: bounds, avoiding: [bottom, top])
    #expect(bounds.contains(frame))
    #expect(!frame.intersects(bottom) && !frame.intersects(top))
    let sides = [bottom.offsetBy(dx: -600, dy: 0), bottom.offsetBy(dx: 600, dy: 0)]
    let gap = CommandPanel.position(size: size, available: bounds, avoiding: sides)
    #expect(gap.midX == bounds.midX && gap.minY == bounds.minY + 8)
}

private let renderEnabled = ProcessInfo.processInfo.environment["SKYDIVE_RENDER"] == "1"

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"))
func overlayAppearanceDoesNotTakeFocus() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let panel = FloatingPanel(interactive: true)
    defer { panel.close() }
    #expect(panel.styleMask.contains(.nonactivatingPanel))
    #expect(!panel.canBecomeMain && !panel.canBecomeKey)
    #expect(!panel.isOpaque && !panel.hasShadow && panel.backgroundColor == .clear)
    panel.contentView = CommandSurface(state: BarState(content: .listening))
    #expect(!panel.isVisible && !panel.isKeyWindow && !panel.canBecomeKey)
    panel.acceptsTyping = true
    #expect(panel.canBecomeKey && !panel.canBecomeMain)
    panel.acceptsTyping = false
    #expect(!panel.canBecomeKey)
}

@MainActor
private func checkGlassGroups(_ container: NSGlassEffectContainerView, minimum: Int) {
    func groups(in root: NSView) -> [NSGlassEffectView] {
        if let group = root as? NSGlassEffectView { return [group] }
        // AppKit owns the internal implementation of its native controls.
        if root is NSControl { return [] }
        return root.subviews.flatMap(groups)
    }
    let peers = groups(in: container)
    #expect(peers.count >= minimum)
    var frames = [NSRect]()
    for peer in peers {
        let frame = peer.convert(peer.bounds, to: container)
        #expect(!frame.isEmpty && !frames.contains(where: { $0.intersects(frame) }))
        frames.append(frame)
        if let content = peer.contentView { #expect(groups(in: content).isEmpty) }
        else { Issue.record("Missing native glass content") }
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"))
func liveVoiceGlassAndSendReview() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let suite = "test.skydive.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    #expect(prefs.tapForVoice && prefs.trigger == .command && prefs.liveScreen)
    prefs.liveScreen = false
    prefs.tapForVoice = false
    let saved = Preferences(defaults: defaults)
    #expect(!saved.liveScreen && !saved.tapForVoice)
    let app = App("ChatGPT", bundle: "com.openai.chat", pid: 14)
    let field = Control(1, role: "AXTextArea", label: "Ask anything")
    let button = Control(2, role: "AXButton", label: "Send")
    let screen = Screen(app: app, window: "New chat", windowID: 1, controls: [field, button])
    let text = "What’s the best route to the airport?"
    let send = Proposal(.sendMessage(text, field: field, button: button), on: screen)
    let card = BarContent.task(.reviewing(send, .once("Check this draft")))
    let stopped = BarContent.task(.stopped(Guidance("Name the next control or app.")))
    #expect(BarState(content: stopped).label == "Stopped")
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    for style in [NSAppearance.Name.aqua, .darkAqua] {
        for (name, content) in [("listening", BarContent.listening), ("send", card), ("retry", stopped),
                                ("clarify", .listening)] {
            var actions = [BarEvent]()
            let prompt = name == "clarify" ? LiveVoice.Question.scroll.prompt : nil
            let state = BarState(content: content, mode: .run, continuous: true, liveScreen: true,
                                 messagePrompt: prompt) { actions.append($0) }
            let surface = CommandSurface(state: state)
            let window = NSWindow(contentRect: surface.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: style)
            window.contentView = surface
            defer { window.close() }
            surface.layoutSubtreeIfNeeded()
            let sending = name == "send"
            checkGlassGroups(surface, minimum: sending ? 3 : 2)
            let views = all(surface)
            let buttons = views.compactMap { $0 as? NSButton }
            #expect(!window.isVisible && actions.isEmpty)
            #expect(buttons.allSatisfy { $0.keyEquivalent != "\r" && $0.keyEquivalent != " " })
            #expect(views.contains { $0.toolTip == "Follow the active window is on" })
            #expect(buttons.contains { $0.accessibilityLabel()?.hasPrefix(sending ? "End Live Voice" : "Stop listening") == true })
            if sending {
                #expect(state.label == "Ready to send")
                #expect(views.compactMap { $0 as? NSTextField }.contains { $0.stringValue == text })
                #expect(buttons.contains { $0.title == "Send" && !$0.isEnabled })
                #expect(buttons.contains { $0.title == "Edit" })
            } else {
                #expect(state.label == prompt ?? "Listening")
                #expect(surface.waveform != nil && state.symbol == "mic.fill")
                if let prompt {
                    #expect(views.compactMap { $0 as? NSTextField }.contains { $0.stringValue == prompt })
                    #expect(!buttons.contains { ["Preview", "Do it", "Edit command"].contains($0.title) })
                }
                if name == "retry" {
                    #expect(views.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Name the next control or app." })
                    #expect(!buttons.contains { $0.title == "Edit command" })
                    #expect(buttons.contains { $0.accessibilityLabel() == "Edit last command" })
                    #expect(state.announcement.contains("listening"))
                }
            }
            if let path = ProcessInfo.processInfo.environment["SKYDIVE_PANEL_PREVIEWS"] {
                let bitmap = try #require(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(filePath: path).appending(path: name + (style == .aqua ? "-light.png" : "-dark.png")))
            }
        }
    }
}

@Test func waveformStopsRedrawingAfterSilence() {
    var trace = WaveformTrace()
    #expect(trace.silent)
    #expect(trace.append(0) == false)
    #expect(trace.append(0.08) == true)
    #expect(!trace.silent)
    #expect(trace[WaveformTrace.count - 1] > 0)
    for _ in 0..<WaveformTrace.count { #expect(trace.append(0) == true) }
    #expect(trace.silent)
    #expect(trace.append(0.001) == false)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"))
func repeatedTargetsKeepTheirContextAndOneHitArea() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let screen = Screen(app: App("Mail", bundle: "test.mail"))
    let groups = ["Atlas", "Coast", "Cove", "Beach", "Cedar", "Rock"]
    let options = groups.enumerated().map { i, group in
        Proposal(.click(Control(i, role: "AXButton", label: "Open", context: group), .single), on: screen, needsReview: true)
    }
    var selected = [Int]()
    let surface = CommandSurface(state: BarState(content: .task(.choosing(options))) { event in
        if case .choose(let index) = event { selected.append(index) } else { Issue.record("Unexpected action") }
    })
    let window = NSWindow(contentRect: surface.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = surface
    defer { window.close() }
    surface.layoutSubtreeIfNeeded()
    checkGlassGroups(surface, minimum: 3)
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
    let controls = all(surface).compactMap { $0 as? Button }
    for (i, group) in groups.enumerated() {
        let name = "\(i + 1). Open (\(group))"
        let choice = try #require(controls.first { $0.accessibilityLabel() == name })
        let context = try #require(all(choice).compactMap { $0 as? NSTextField }.first { $0.stringValue == group })
        let rect = context.convert(context.bounds, to: choice)
        #expect(!rect.isEmpty && choice.bounds.contains(rect) && choice.keyEquivalent.isEmpty)
        for point in [CGPoint(x: 18, y: 20), CGPoint(x: rect.midX, y: rect.midY), CGPoint(x: choice.bounds.maxX - 15, y: 20)] {
            #expect(surface.hitTest(choice.convert(point, to: surface.superview)) === choice)
        }
        choice.performClick(nil)
    }
    #expect(selected == Array(groups.indices))
    #expect(!window.isVisible)
}

@MainActor
@Test(.enabled(if: Access.perApp))
func appControlRechecksOnlyTheSelectedAppAcrossLaunches() throws {
    let suite = "test.skydive.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    let notes = App("Notes", bundle: "com.apple.Notes", pid: 147)
    let editor = App("TextEdit", bundle: "com.apple.TextEdit")
    // System Settings can authorize Skydive before the picker is ever used.
    #expect(prefs.refreshPermissions(check: { $0 == .accessibility }, control: { _ in
        Issue.record("No target selected"); return false
    }))
    #expect(prefs.granted == [.accessibility])
    prefs.selectControlTarget(notes)
    #expect(prefs.granted.isEmpty)
    // Trust for other apps isn't permission to control Notes.
    prefs.refreshPermissions(check: { _ in true }, control: { $0 == editor })
    #expect(prefs.granted == [.microphone, .input, .screen])
    prefs.selectControlTarget(editor)
    #expect(prefs.refreshPermissions(check: { _ in false }, control: { $0 == editor }))
    #expect(prefs.granted == [.accessibility])
    #expect(!prefs.refreshPermissions(check: { _ in false }, control: { $0 == editor }))
    prefs.selectControlTarget(notes)
    prefs.refreshPermissions(check: { _ in false }, control: { $0.bundle == notes.bundle })
    #expect(prefs.granted == [.accessibility])
    let nextLaunch = Preferences(defaults: defaults)
    #expect(nextLaunch.controlTarget == App(notes.name, bundle: notes.bundle))
    #expect(nextLaunch.granted.isEmpty)
    nextLaunch.refreshPermissions(check: { _ in false }, control: { $0.bundle == notes.bundle })
    #expect(nextLaunch.granted == [.accessibility])
    nextLaunch.refreshPermissions(check: { _ in false }, control: { _ in false })
    #expect(nextLaunch.granted.isEmpty)
}

/// Exercise material grouping and resizing without activation or window capture.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"), .timeLimit(.minutes(1)))
func settingsLayouts() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    func children<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        if let item = view as? T { return [item] }
        return view.subviews.flatMap { children($0, type) }
    }
    func checkPermissions(_ view: NSView, granted: Set<Access>) {
        let marks = children(view, NSImageView.self).filter { $0.contentTintColor == .systemGreen }
        #expect(marks.count == granted.count)
        for mark in marks {
            #expect(mark.image === symbol("checkmark", size: 14))
            #expect(!mark.isHiddenOrHasHiddenAncestor && !mark.frame.isEmpty)
        }
        let labels = children(view, NSTextField.self).filter { $0.stringValue == "Allowed" }
        #expect(labels.count == granted.count)
        for access in granted {
            let status = labels.first { $0.accessibilityLabel() == access.name + " allowed" }
            #expect(status != nil && marks.contains { $0.superview === status?.superview })
        }
        let controls = children(view, Button.self)
        if Access.perApp {
            let allowed = granted.contains(.accessibility)
            let label = allowed ? "Manage App Control" : "Set up App Control"
            #expect(controls.contains { $0.accessibilityLabel() == label && $0.keyEquivalent.isEmpty && $0.isEnabled })
            #expect(controls.contains { $0.title == "Set Up…" } == !allowed)
        }
        for access in Access.allCases where !access.scoped {
            #expect(controls.contains { $0.accessibilityLabel() == "Allow " + access.name } == !granted.contains(access))
        }
    }
    for style in [NSAppearance.Name.aqua, .darkAqua] {
        let name = "test.skydive.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = Preferences(defaults: defaults)
        prefs.granted = [.input]
        #expect(prefs.ready == Access.perApp)
        prefs.granted = []
        let view = SettingsView(settings: prefs) { _ in Issue.record("Unexpected settings action") }
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: style)
        window.contentView = view
        defer { window.close() }
        let glass = view.groups
        func update(_ change: () -> Void) async throws {
            let previous = glass.contentView
            change()
            while previous === glass.contentView {
                try Task.checkCancellation()
                await Task.yield()
            }
            view.layoutSubtreeIfNeeded()
        }
        for page in -1...2 {
            if page >= 0 {
                try await update {
                    if page == 0 {
                        prefs.welcomed = true
                    } else { prefs.page = page }
                }
            } else { view.layoutSubtreeIfNeeded() }
            #expect(!window.isVisible)
            #expect(view.showsPermissions == (page == -1 || page == 1))
            #expect(glass.frame == view.bounds)
            #expect(window.contentLayoutRect.size == view.bounds.size)
            if page == -1 { #expect(window.toolbar == nil) }
            else {
                let bar = try #require(window.toolbar)
                #expect(window.toolbarStyle == .preference)
                #expect(bar.items.count == 4)
                #expect(bar.selectedItemIdentifier == bar.items[page].itemIdentifier)
                #expect(bar.items.allSatisfy { $0.image != nil })
            }
            checkGlassGroups(glass, minimum: page == 2 ? 2 : 4)
            let controls = children(view, Button.self)
            let type = try #require(controls.first { $0.title == "Type a command" })
            #expect(type.isEnabled == prefs.ready)
            if page == -1 || page == 1 { checkPermissions(view, granted: prefs.granted) }
            for control in controls where control.isEnabled {
                let box = control.convert(control.bounds, to: view)
                #expect(!box.isEmpty && view.bounds.contains(box))
                let middle = view.convert(CGPoint(x: box.midX, y: box.midY), to: view.superview)
                let hit = view.hitTest(middle)
                #expect(hit === control || hit?.isDescendant(of: control) == true)
            }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let output = ProcessInfo.processInfo.environment["SKYDIVE_PANEL_PREVIEWS"] {
                let name = ["welcome", "general", "permissions", "models"][page + 1]
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(filePath: output).appending(path: name + (style == .aqua ? "-light.png" : "-dark.png")))
            }
            if page == -1 {
                try await update { prefs.refreshPermissions(check: { _ in true }) }
                checkPermissions(view, granted: Set(Access.allCases))
            }
            if page == 1 && Access.perApp {
                // Returning from Settings can change any subset of permissions.
                // App Control must never hide another service's request button.
                for mask in 0..<(1 << Access.allCases.count) {
                    let grants = Set(Access.allCases.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil })
                    let allowed = grants.contains(.accessibility)
                    try await update {
                        prefs.selectControlTarget(App("TextEdit", bundle: "com.apple.TextEdit"))
                        prefs.refreshPermissions(check: grants.contains, control: { _ in allowed })
                    }
                    checkPermissions(view, granted: grants)
                    let actions = children(view, Button.self).filter(\.isEnabled)
                    #expect(actions.contains { $0.title == "Type a command" } == grants.contains(.input))
                    #expect(actions.contains { $0.title == "Show in Finder" } == !allowed)
                    #expect(actions.contains { $0.title == "Open System Settings" } == !allowed)
                    #expect(!window.isVisible)
                }
            }
        }
        let app = App("Mail", bundle: "test.mail")
        for asked in [false, true] {
            var events = [BarEvent]()
            let state = BarState(content: .control(app, asked: asked), completed: 2) { events.append($0) }
            let surface = CommandSurface(state: state)
            checkGlassGroups(surface, minimum: 3)
            let controls = children(surface, Button.self)
            #expect(state.announcement.contains(app.name) && state.targets.isEmpty)
            let ask = controls.first { $0.identifier?.rawValue == "request-control" }
            #expect((ask == nil) == asked)
            #expect(ask?.isEnabled != true && ask?.keyEquivalent.isEmpty != false)
            #expect(events.isEmpty)
            let manage = try #require(controls.first { $0.title == "Settings…" })
            manage.performClick(nil)
            guard events.count == 1, case .manageControl = events.first else {
                Issue.record("Settings must not trigger Ask or replay the task.")
                continue
            }
        }
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1" && Access.perApp))
func appControlRequiresAnExplicitTarget() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let apps = [App("Notes", bundle: "com.apple.Notes"), App("TextEdit", bundle: "com.apple.TextEdit")]
    let empty = AppControlSheet(apps: [])
    #expect(empty.target == nil && !empty.picker.isEnabled)
    let sheet = AppControlSheet(apps: apps)
    let request = try #require(sheet.alert.buttons.first)
    #expect(sheet.alert.accessoryView === sheet.picker)
    #expect(sheet.alert.informativeText.contains("Recently Requested"))
    #expect(sheet.alert.informativeText.contains("Ask First"))
    #expect(!request.isEnabled && request.keyEquivalent.isEmpty && sheet.target == nil)
    let action = try #require(sheet.picker.action)
    for index in [2, 1, 0] {
        sheet.picker.selectItem(at: index)
        #expect(sheet.picker.sendAction(action, to: sheet.picker.target))
        #expect(request.isEnabled == (index != 0))
        #expect(sheet.target == (index == 0 ? nil : apps[index - 1]))
    }
}

/// Opt in only on an unlocked Mac. Captures our synthetic windows only, never the display.
@MainActor
@Test(.enabled(if: renderEnabled))
func renderSurfaces() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let output = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: ".build/preview")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let back = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    back.level = .modalPanel
    back.ignoresMouseEvents = true
    back.isReleasedWhenClosed = false
    defer { back.close() }
    let panel = CommandPanel()
    let setup = SettingsWindow()
    defer { panel.hide(); setup.close() }
    let application = App("Mail", bundle: "test.mail")
    let screen = Screen(app: application)
    let target = Control(1, role: "AXButton", label: "Send", rect: CGRect(x: 460, y: 380, width: 92, height: 32))
    let send = Proposal(.click(target, .single), on: screen)
    let options = ["Work", "Home", "Archive"].enumerated().map { i, group in
        let control = Control(i, role: "AXButton", label: "Open", rect: CGRect(x: 450, y: 210 + i * 50, width: 82, height: 30), context: group)
        return Proposal(.click(control, .single), on: screen, needsReview: true)
    }
    let plan = ["Click New Message", "Type “Sunrise” in Subject", "Type “See you at eight” in Message"]
    let start = Proposal(.key(.new), on: screen)
    let cases: [(String, BarState)] = [
        ("type", BarState(content: .typing(""))),
        ("draft", BarState(content: .typing("Open Notes", draft: "Type a title"), mode: .run)),
        ("listen", BarState(content: .listening, continuous: true)),
        ("review", BarState(content: .task(.reviewing(start, .app)), mode: .run, plan: plan)),
        ("confirm", BarState(content: .task(.reviewing(send, .once("This can send a message. Check the recipient and content."))), plan: ["Click Send"], completed: 3)),
        ("choices", BarState(content: .task(.choosing(options)))),
        ("guidance", BarState(content: .task(.guiding(send)), plan: ["Click Send"], completed: 2)),
        ("paused", BarState(content: .task(.paused("You’re in control.")), resume: true)),
        ("blocked", BarState(content: .control(application, asked: false))),
        ("asked", BarState(content: .control(application, asked: true), completed: 2)),
        ("error", BarState(content: .task(.stopped(Guidance("Skydive needs this so Escape or moving the mouse can stop an action.", permission: "Input Monitoring"))))),
        ("answer", BarState(content: .task(.result("The next event is a design review with Dana at 3:00 PM. It’s scheduled for 30 minutes.")), request: "What’s my next meeting?", answer: true)),
        ("long", BarState(content: .task(.reviewing(Proposal(.type(String(repeating: "A very long note. ", count: 90), nil), on: screen), .once("Check the text."))), plan: plan + plan + plan))
    ]
    for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        app.appearance = NSAppearance(named: appearance)
        for (label, state) in cases {
            if label == "draft" { panel.hide() }
            let start = ContinuousClock.now
            panel.present(state)
            if label == "listen" {
                for i in 0..<WaveformTrace.count { panel.updateLevel(0.005 + 0.06 * abs(sin(Float(i) * 0.46))) }
            }
            let window = try #require(app.windows.first { $0.isVisible && $0.level == .popUpMenu && $0 is NSPanel })
            back.setFrame(window.frame.insetBy(dx: -30, dy: -30), display: true)
            back.backgroundColor = appearance == .aqua ? .init(white: 0.8, alpha: 1) : .init(white: 0.18, alpha: 1)
            back.orderFrontRegardless()
            print("PANEL \(name) \(label) \(start.duration(to: .now)) \(window.frame)")
            #expect(window.frame.height >= 62 && window.frame.height < 655)
            #expect(window.frame.width > 150 && window.frame.width <= 540)
            try await Task.sleep(for: label == "listen" ? .seconds(1.5) : .milliseconds(740))
            if case .typing(_, let text, _) = state.content {
                #expect(panel.typing)
                #expect(window.firstResponder is NSTextView)
                #expect(panel.draft == text)
            } else {
                #expect(!panel.typing)
                #expect(!window.isKeyWindow)
            }
            let marks = app.windows.filter { $0.isVisible && $0.level == .floating && $0 is NSPanel }
            #expect(marks.count == state.targets.filter { !$0.rect.isEmpty }.count)
            if let mark = marks.first {
                #expect(mark.ignoresMouseEvents)
                try await snapshot(mark, to: output.appending(path: "\(name)-\(label)-mark.png"))
            }
            try await snapshot(window, to: output.appending(path: "\(name)-\(label).png"))
        }
        panel.hide()
        back.orderOut(nil)
        let suite = "test.skydive.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        let built = "build/Skydive.app/Contents/Resources/AppIcon.icns"
        if let icon = NSImage(contentsOfFile: built) ?? NSImage(contentsOfFile: "/Applications/Skydive.app/Contents/Resources/AppIcon.icns") {
            app.applicationIconImage = icon
        }
        setup.show(settings: prefs) { _ in }
        let window = try #require(app.windows.first { $0.title == "Skydive" })
        try await Task.sleep(for: .milliseconds(500))
        try await snapshot(window, to: output.appending(path: "\(name)-welcome.png"))
        prefs.granted = [.accessibility, .input, .microphone]
        prefs.welcomed = true
        try await Task.sleep(for: .milliseconds(500))
        try await snapshot(window, to: output.appending(path: "\(name)-preferences.png"))
        for (index, page) in [(1, "permissions"), (2, "models")] {
            prefs.page = index
            try await Task.sleep(for: .milliseconds(400))
            try await snapshot(window, to: output.appending(path: "\(name)-\(page).png"))
        }
        setup.close()
    }
}

@MainActor
private func snapshot(_ window: NSWindow, to url: URL) async throws {
    let ownWindows = try await SCShareableContent.currentProcess.windows
    let target = try #require(ownWindows.first { $0.windowID == window.windowNumber && $0.owningApplication?.processID == getpid() })
    let filter = SCContentFilter(desktopIndependentWindow: target)
    let config = SCStreamConfiguration()
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    config.width = Int(target.frame.width * 2)
    config.height = Int(target.frame.height * 2)
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    try png.write(to: url)
}
