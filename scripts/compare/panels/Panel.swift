import AppKit

@MainActor
private func makeSwiftContent() -> NSView {
    let container = NSGlassEffectContainerView(frame: NSRect(x: 0, y: 0, width: 410, height: 62))
    container.spacing = 6
    let content = NSView(frame: container.bounds)
    let glass = NSGlassEffectView(frame: NSRect(x: 8, y: 8, width: 394, height: 46))
    glass.style = .regular
    glass.cornerRadius = 23
    glass.effectIsInteractive = true
    let row = NSView(frame: glass.bounds)
    let label = NSTextField(labelWithString: "Open a new note in Notes")
    label.font = .systemFont(ofSize: 14, weight: .medium)
    label.frame = NSRect(x: 18, y: 12, width: 268, height: 22)
    row.addSubview(label)
    for (i, icon) in ["keyboard", "mic", "stop.fill"].enumerated() {
        let image = NSImage(systemSymbolName: icon, accessibilityDescription: icon)!
        let button = NSButton(image: image, target: nil, action: nil)
        button.isBordered = false
        button.frame = NSRect(x: 286 + i * 32, y: 8, width: 30, height: 30)
        row.addSubview(button)
    }
    glass.contentView = row
    content.addSubview(glass)
    container.contentView = content
    return container
}

@main @MainActor
private enum Compare {
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 62),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        func measure(swift: Bool) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            autoreleasepool {
                let content = swift ? makeSwiftContent() : NewObjCPanelContent()
                panel.contentView = content
                content.layoutSubtreeIfNeeded()
                precondition(content.frame.size == NSSize(width: 410, height: 62))
                panel.contentView = nil
            }
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        // Balance first-vs-second within each pair to control for system load.
        var swift = [Double](), objc = [Double]()
        for i in -24..<300 {
            let first = i.isMultiple(of: 2)
            let a = measure(swift: first)
            let b = measure(swift: !first)
            if i < 0 { continue }
            swift.append(first ? a : b)
            objc.append(first ? b : a)
        }
        for (name, times) in [("Swift", swift.sorted()), ("Objective-C", objc.sorted())] {
            print(String(format:"%@ n=%d p50=%.4f ms p95=%.4f ms", name, times.count, times[times.count/2], times[284]))
        }
        precondition(!panel.isVisible)
    }
}
