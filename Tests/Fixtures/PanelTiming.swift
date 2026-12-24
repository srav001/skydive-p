import AppKit
import SkydiveCore

/// Measures the real panel content tree including allocation, AppKit layout
/// and teardown; no visible window, user input, capture or system permission.
@main @MainActor
enum PanelTiming {
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let panel = FloatingPanel(interactive: true)
        defer { panel.close() }
        let screen = Screen(app: App("Notes", bundle: "test.notes"))
        let plan = ["New note", "Type “A test title”", "Type “Body”"]
        let example = Proposal(.key(.new), on: screen)
        let cases: [(String, BarState)] = [
            ("type", BarState(content: .typing(""))),
            ("listening", BarState(content: .listening)),
            ("review", BarState(content: .task(.reviewing(example, .app)), mode: .run, plan: plan)),
            ("receipt", BarState(content: .task(.result("Opened Notes"))))
        ]
        var times = Array(repeating: [Double](), count: cases.count)
        for i in -5..<80 {
            for (j, item) in cases.enumerated() {
                let start = ContinuousClock.now
                autoreleasepool {
                    let surface = CommandSurface(state: item.1)
                    panel.setContentSize(surface.frame.size)
                    panel.contentView = surface
                    surface.layoutSubtreeIfNeeded()
                    panel.contentView = nil
                }
                let elapsed = start.duration(to: .now) / .milliseconds(1)
                if i == -5 { print("FIRST \(item.0) \(elapsed) ms") }
                if i >= 0 { times[j].append(elapsed) }
            }
        }
        for (i, item) in cases.enumerated() {
            let sorted = times[i].sorted()
            print(String(format: "PANEL %@ n=%d p50=%.2f ms p95=%.2f ms", item.0, sorted.count, sorted[40], sorted[75]))
        }
        checkContent(in: panel)
        precondition(!panel.isVisible && !panel.isKeyWindow && !panel.canBecomeKey && !panel.canBecomeMain)
    }

    /// Exercise the most demanding content without ordering a window on
    /// screen or posting an event. Check interactive controls, not AppKit's
    /// decorative subviews, which can legitimately extend outside the glass.
    static func checkContent(in panel: NSPanel) {
        let long = String(repeating: "Système 家庭 🌱 — ", count: 14)
        let proposals = (0..<6).map { index in
            let field = Control(index, role: "AXTextField", label: "Title", context: "\(index) " + long)
            return Proposal(.click(field, .single), on: Screen(app: App(long, bundle: "test"), window: long))
        }
        let note = Proposal(.type(String(repeating: long + "\n", count: 12), proposals[0].action.target), on: proposals[0].screen)
        let plan = Array(repeating: long, count: 20)
        let states = [
            BarState(content: .typing("", draft: long)),
            BarState(content: .task(.choosing(proposals)), continuous: true),
            BarState(content: .task(.reviewing(proposals[0], .app)), mode: .run, request: long, plan: plan),
            BarState(content: .task(.reviewing(proposals[1], .app)), mode: .run, continuous: true),
            BarState(content: .task(.reviewing(note, .once("Check the text and destination."))), mode: .run, plan: plan),
            BarState(content: .task(.result(long + long)), request: long, answer: true),
            BarState(content: .task(.stopped(Guidance(long, permission: "Accessibility")))),
            BarState(content: .control(proposals[0].app, asked: false), completed: 2),
            BarState(content: .control(proposals[0].app, asked: true))
        ]
        func buttons(_ view: NSView) -> [Button] {
            if let button = view as? Button { return [button] }
            return view.subviews.flatMap { buttons($0) }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            for (index, state) in states.enumerated() {
                let surface = CommandSurface(state: state)
                panel.setContentSize(surface.frame.size)
                panel.contentView = surface
                surface.layoutSubtreeIfNeeded()
                let controls = buttons(surface)
                precondition(!controls.isEmpty && surface.bounds.width < 540 && surface.bounds.height < 610)
                for button in controls {
                    let rect = button.convert(button.bounds, to: surface)
                    precondition(!rect.isEmpty && surface.bounds.contains(rect), "Clipped control at \(index): \(rect)")
                }
                let trust = controls.first { $0.identifier?.rawValue == "trust" }
                let approval = controls.first { $0.identifier?.rawValue == "approve" }
                precondition((trust != nil) == (index == 2) && trust?.state != .on)
                precondition((approval != nil) == (2...4).contains(index))
                precondition(approval?.isEnabled != true && approval?.keyEquivalent.isEmpty != false)
                panel.contentView = nil
            }
        }
        print("PANEL content checks passed: \(states.count * 2) light/dark layouts")
    }
}
