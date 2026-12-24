import AppKit
import Testing
@testable import SkydiveCore
@testable import Skydive

private let enabled = ProcessInfo.processInfo.environment["SKYDIVE_OFFSCREEN"] == "1"
private let notes = App("Notes", bundle: "com.apple.Notes")

/// The Saved pane can only talk to this two-app catalogue. The fixture has
/// no access to the desktop, devices, real settings or production saved file.
private struct Catalogue: Workspace, Reasoning {
    let apps = [notes, App("Ardia", bundle: "com.ardia.browser")]
    func resolve(_ name: String) -> App? { apps.first { App.nameKey($0.name) == App.lookupKey(name) } }
    func observe(_ detail: ScreenDetail, expecting: App?) throws -> Screen { throw Guidance("No desktop") }
    func perform(_ permit: Permit, speed: CursorSpeed) throws -> ResultState { throw Guidance("No dispatch") }
    func visualTarget(named: String, on: Screen) -> Control? { nil }
    func answer(_ question: String, on: Screen) throws -> String { throw Guidance("No model") }
    func select(_ task: String, in app: String, among: [Control]) -> Selection { Selection(index: nil, confidence: 0) }
    func classify(_ task: String, in app: String) -> Workflow? { nil }
}

@MainActor private func descendants(_ root: NSView) -> [NSView] {
    [root] + root.subviews.flatMap(descendants)
}

@MainActor private func until(_ ready: () -> Bool) async throws {
    // Other AppKit tests can occupy this actor for a complete render pass.
    // Use the test's cancellation deadline, not an unrelated render's time.
    while !ready() {
        try Task.checkCancellation()
        await Task.yield()
    }
}

@MainActor private func checked(_ view: NSView, in panel: NSPanel, as name: String) throws {
    panel.setContentSize(view.bounds.size)
    panel.contentView = view
    view.layoutSubtreeIfNeeded()
    #expect(!panel.isVisible && !panel.isKeyWindow)
    for button in descendants(view).compactMap({ $0 as? Button }) where button.isEnabled {
        let box = button.convert(button.bounds, to: view)
        #expect(!box.isEmpty && view.bounds.contains(box))
    }
    if let output = ProcessInfo.processInfo.environment["SKYDIVE_PANEL_PREVIEWS"] {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: output).appending(path: name + ".png"))
    }
}

@MainActor @Test(.enabled(if: enabled), .timeLimit(.minutes(1)))
func savingAndTeachingAreNativeClickOnlyDecisions() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let catalogue = Catalogue()
    let session = Session(workspace: catalogue, reasoning: catalogue)
    let store = session.saved
    let binding = try AppBinding(notes)
    let steps = [RoutineStep(app: binding, operation: .open), RoutineStep(app: binding, operation: .document),
                 RoutineStep(app: binding, operation: .write("Weekly review · budget"))]
    let routine = try Routine("Morning setup", steps: steps)
    try store.add(routine)
    let name = try SpokenName("Noots", for: notes)
    let draft = RoutineDraft(name: "Weekly review", steps: steps, expires: .now + .seconds(120))
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.backgroundColor = .clear
    panel.isOpaque = false
    defer { panel.close() }
    for style in [NSAppearance.Name.aqua, .darkAqua] {
        panel.appearance = NSAppearance(named: style)
        let suffix = style == .aqua ? "light" : "dark"
        var actions: [BarEvent] = []
        let saving = BarState(content: .task(.saving(draft)), saved: store) { actions.append($0) }
        let teaching = BarState(content: .task(.result("Opened Notes")), suggestion: name) { actions.append($0) }
        #expect(saving.sensitive && teaching.sensitive)
        #expect(teaching.announcement.contains(name.spoken))
        for (state, id) in [(saving, "save-routine"), (teaching, "remember-name")] {
            let surface = CommandSurface(state: state)
            try checked(surface, in: panel, as: "\(id)-\(suffix)")
            let views = descendants(surface)
            let button = try #require(views.first { $0.identifier?.rawValue == id } as? Button)
            #expect(!button.isEnabled && button.keyEquivalent.isEmpty)
            if id == "save-routine" {
                let field = try #require(views.first { $0.identifier?.rawValue == "routine-name" } as? NSTextField)
                #expect(field.stringValue == draft.name && field.isEditable && field.delegate === surface)
                #expect(views.contains { ($0 as? NSTextField)?.stringValue.contains("Weekly review · budget") == true })
                for (title, permitted) in [("", false), (routine.name, false), ("Click Save", false), ("Focus block", true)] {
                    field.stringValue = title
                    surface.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
                    #expect(button.permitted == permitted)
                    #expect(!button.isEnabled) // editing never bypasses the arm delay
                }
                #expect(surface.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
                surface.saveFailed("A different app now uses this name.")
                #expect(field.stringValue == "Focus block" && field.isEditable && !button.isEnabled)
            }
            panel.contentView = nil
        }
        #expect(actions.isEmpty && store.names.isEmpty && store.routines == [routine])
        let receipt = CommandSurface(state: BarState(content: .task(.result("Finished 3 steps")), canSave: true) { actions.append($0) })
        try checked(receipt, in: panel, as: "receipt-\(suffix)")
        let save = try #require(descendants(receipt).compactMap { $0 as? Button }.first { $0.accessibilityLabel() == "Save as routine…" })
        save.performClick(nil)
        guard case .proposeSave = actions.first, actions.count == 1 else { throw Guidance("A bookmark must open review only.") }
    }

    let suite = "skydive.test.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.welcomed = true
    let library = SavedLibrary(session: session) { catalogue.apps }
    let settings = SettingsView(settings: prefs, library: library) { _ in Issue.record("Unexpected action") }
    prefs.page = 3
    try await until {
        guard let form = descendants(settings).first(where: { $0 is SavedPage }) else { return false }
        return descendants(form).contains { ($0 as? NSPopUpButton)?.numberOfItems == 3 }
    }
    let views = descendants(settings)
    let field = try #require(views.first { $0.identifier?.rawValue == "spoken-name" } as? NSTextField)
    let add = try #require(views.first { $0.identifier?.rawValue == "add-name" } as? Button)
    let popup = try #require(views.compactMap { $0 as? NSPopUpButton }.first)
    #expect(!add.isEnabled && popup.isEnabled)
    popup.selectItem(at: 1)
    let page = try #require(field.delegate as? SavedPage)
    for (text, valid) in [("password", false), ("open", false), (name.spoken, true)] {
        field.stringValue = text
        page.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(add.isEnabled == valid)
    }
    add.performClick(nil)
    try await until { session.saved.names == [name] }
    try await until { descendants(settings).contains { ($0 as? Button)?.accessibilityLabel() == "Delete spoken name “Noots”" } }
    for style in [NSAppearance.Name.aqua, .darkAqua] {
        panel.appearance = NSAppearance(named: style)
        try checked(settings, in: panel, as: style == .aqua ? "saved-light" : "saved-dark")
    }
    let rows = descendants(settings).compactMap { $0 as? Button }
    #expect(rows.contains { $0.accessibilityLabel() == "Show steps for routine “Morning setup”" })
    #expect(rows.contains { $0.accessibilityLabel() == "Delete routine “Morning setup”" })
    #expect(rows.allSatisfy { $0.keyEquivalent.isEmpty })
    #expect(!panel.isVisible && store.names == [name] && store.routines == [routine])
}
