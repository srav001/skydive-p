import AppKit
import SkydiveCore

/// Exercise a real AppKit event loop. Events stay inside this test process.
/// It never registers an event tap, uses the pasteboard, or reads the screen.
@main @MainActor
enum PanelInteraction {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do { try await review(); print("PANEL approval checks passed"); exit(EXIT_SUCCESS) }
            catch { print("PANEL failed:", error.localizedDescription); exit(EXIT_FAILURE) }
        }
        app.run()
    }

    static func button(_ name: String, in root: NSView) -> NSButton? {
        if let b = root as? NSButton, b.identifier?.rawValue == name { return b }
        for view in root.subviews { if let b = button(name, in: view) { return b } }
        return nil
    }

    static func press(_ button: NSButton, clicks: Int = 1, age: Double = 0) async throws {
        guard let window = button.window else { throw Guidance("Detached button") }
        let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime - age, windowNumber: window.windowNumber, context: nil,
                eventNumber: 11, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0) else {
                throw Guidance("Couldn’t construct a panel event")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(65))
    }

    static func review() async throws {
        let panel = CommandPanel()
        defer { panel.hide() }
        let screen = Screen(app: App("Mail", bundle: "test.mail"))
        let item = Control(1, role: "AXButton", label: "Send")
        let send = Proposal(.click(item, .single), on: screen)
        var approvals = [Bool]()
        let receive: (BarEvent) -> Void = {
            if case .confirm(let allow) = $0 { approvals.append(allow) }
        }
        let checks: [Review] = [.app, .app, .once("Check before sending."), .once("Confirm the recipient."), .app]
        for (i, review) in checks.enumerated() {
            let live = i == checks.count - 1
            let proposal = review == .app ? Proposal(.key(.new), on: screen) : send
            panel.present(BarState(content: .task(.reviewing(proposal, review)), mode: .run, plan: ["First", "Second"],
                                   continuous: live, event: receive))
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .popUpMenu && $0 is NSPanel }),
                  !window.isKeyWindow, let view = window.contentView, let confirm = button("approve", in: view) else {
                throw Guidance("Missing review or wrong focus")
            }
            guard !confirm.isEnabled, confirm.keyEquivalent.isEmpty else { throw Guidance("Approval starts armed") }
            try await press(confirm)
            let trust = button("trust", in: view)
            guard (trust != nil) == (review == .app && !live), trust?.state != .on else { throw Guidance("Stale trust") }
            if i == 0, let trust { try await press(trust) }
            try await Task.sleep(for: .milliseconds(480))
            guard confirm.isEnabled else { throw Guidance("Disabled after arming") }
            try await press(confirm, clicks: 2)
            try await press(confirm, age: 1.5)
            guard approvals.count == i else { throw Guidance("Approved a queued click or a double-click") }
            try await press(confirm)
            print("PANEL review", i, "approvals:", approvals, "size:", window.frame.size)
            guard approvals.count == i + 1, approvals.last == (i == 0) else { throw Guidance("Review control did not respond") }
        }
        var requests = 0
        panel.present(BarState(content: .control(screen.app, asked: false)) { event in
            if case .askForControl = event { requests += 1 }
        })
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .popUpMenu && $0 is NSPanel }),
              let view = window.contentView, let ask = button("request-control", in: view), !ask.isEnabled,
              ask.keyEquivalent.isEmpty else { throw Guidance("Missing or prematurely enabled access request") }
        try await press(ask)
        try await Task.sleep(for: .milliseconds(480))
        try await press(ask, clicks: 2)
        try await press(ask, age: 1.5)
        guard requests == 0 else { throw Guidance("Triggered a stale access request") }
        try await press(ask)
        panel.present(BarState(content: .control(screen.app, asked: true)))
        guard requests == 1, let replaced = window.contentView, button("request-control", in: replaced) == nil
        else { throw Guidance("The access request is not single-use") }
        print("PANEL single mocked access request; no permission calls")
    }
}
