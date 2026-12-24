import AppKit
import QuartzCore
import SkydiveCore

@MainActor
final class CommandField: NSTextField, NSTextFieldDelegate {
    private let previous: String
    private let event: (BarEvent) -> Void

    init(previous: String, draft: String, prompt: String? = nil, event: @escaping (BarEvent) -> Void) {
        self.previous = previous
        self.event = event
        super.init(frame: CGRect(x: 0, y: 0, width: 234, height: 22))
        stringValue = draft
        isBezeled = false
        drawsBackground = false
        font = .systemFont(ofSize: 15)
        focusRingType = .none
        placeholderString = prompt ?? "Ask Skydive…"
        setAccessibilityLabel(prompt ?? "Command")
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingHead
        cell?.isScrollable = true
        delegate = self
        isAutomaticTextCompletionEnabled = false
    }

    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ notification: Notification) {
        guard (currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        event(.screenHint(ScreenDemand.likely(stringValue)))
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if !textView.string.trimmed.isEmpty { event(.send(textView.string)) }
        case #selector(NSResponder.cancelOperation(_:)): event(.stop)
        case #selector(NSResponder.moveUp(_:)) where !previous.isEmpty:
            textView.string = previous
            textView.setSelectedRange(NSRange(location: previous.utf16.count, length: 0))
            event(.screenHint(ScreenDemand.likely(previous)))
        default: return false
        }
        return true
    }
}

struct WaveformTrace {
    static let count = 42
    private var heights = [CGFloat](repeating: 0, count: count)
    private var cursor = 0
    private var quiet = count

    var silent: Bool { quiet == Self.count }
    subscript(index: Int) -> CGFloat { heights[(cursor + index) % Self.count] }

    mutating func append(_ level: Float) -> Bool {
        let sample = min(1, CGFloat(log1p(max(0, level - 0.003) * 65)) / 2.4)
        if sample < 0.01 && silent { return false }
        quiet = sample < 0.01 ? quiet + 1 : 0
        heights[cursor] = sample
        cursor = (cursor + 1) % heights.count
        return true
    }
}

@MainActor final class Waveform: NSView {
    private var trace = WaveformTrace()

    func append(_ level: Float) {
        if trace.append(level) { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath()
        let scale = window?.backingScaleFactor ?? 2
        let step = bounds.width / CGFloat(WaveformTrace.count)
        for i in 0..<WaveformTrace.count {
            let x = ((CGFloat(i) + 0.5) * step * scale).rounded() / scale
            let height = max(0.15, (bounds.height - 3) * trace[i] * 0.5)
            path.move(to: NSPoint(x: x, y: bounds.midY - height))
            path.line(to: NSPoint(x: x, y: bounds.midY + height))
        }
        NSColor.labelColor.withAlphaComponent(trace.silent ? 0.36 : 0.82).setStroke()
        path.lineWidth = scale > 1 ? 1.5 : 1
        path.lineCapStyle = .round
        path.stroke()
    }
}

@MainActor
final class FloatingPanel: NSPanel {
    var acceptsTyping = false
    override var canBecomeKey: Bool { acceptsTyping }
    override var canBecomeMain: Bool { false }

    // Like TinyMic, keep the native glass lit without activating the panel.
    // This undocumented AppKit appearance hook affects only our overlay;
    // if ignored by a future OS, glass simply follows window activation.
    @objc(_hasActiveAppearance) private func showsActiveGlass() -> Bool { true }

    init(interactive: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        allowsToolTipsWhenApplicationIsInactive = true
        backgroundColor = .clear
        level = interactive ? .popUpMenu : .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        if !interactive { ignoresMouseEvents = true }
        animationBehavior = .none
    }
}

@MainActor
final class CommandPanel {
    private let panel = FloatingPanel(interactive: true)
    private var marks = [FloatingPanel]()
    private var screen: NSScreen?
    private var atTop = false

    static func cocoaRect(_ rect: CGRect, top: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    /// A union of two distant labels covers the gap between them. Test the
    /// actual highlights, keeping both ends of a drag (or all choices) visible.
    static func position(size: CGSize, available: CGRect, avoiding targets: [CGRect], preferTop: Bool = false) -> CGRect {
        let bottom = available.minY + 8, top = available.maxY - size.height - 8
        let center = (available.midX - size.width / 2).rounded()
        let left = available.minX + 8, right = available.maxX - size.width - 8
        let avoid = targets.filter { !$0.isEmpty }.map { $0.insetBy(dx: -14, dy: -14) }
        var best = CGRect(origin: CGPoint(x: center, y: bottom), size: size)
        var least = CGFloat.infinity
        for x in [center, left, right] where x == center || left <= right {
            for y in preferTop ? [top, bottom] : [bottom, top] {
                let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
                let covered = avoid.reduce(CGFloat.zero) { sum, target in
                    let overlap = rect.intersection(target)
                    return sum + overlap.width * overlap.height / (target.width * target.height)
                }
                if covered == 0 { return rect }
                if covered < least { best = rect; least = covered }
            }
        }
        return best
    }

    var visible: Bool { panel.isVisible }
    var typing: Bool { panel.isKeyWindow && panel.acceptsTyping }
    var draft: String? { panel.contentView.flatMap(Self.input)?.stringValue }

    func updateLevel(_ value: Float) {
        (panel.contentView as? CommandSurface)?.waveform?.append(value)
    }

    func saveFailed(_ message: String) {
        (panel.contentView as? CommandSurface)?.saveFailed(message)
    }

    func present(_ state: BarState) {
        let textMode: Bool
        switch state.content {
        case .typing, .task(.saving): textMode = true
        default: textMode = false
        }
        if !textMode { resignText() }
        let screens = NSScreen.screens
        let targets = state.targets.map { Self.cocoaRect($0.rect, top: screens.first?.frame.maxY ?? 0) }
        let target = targets.first { !$0.isEmpty }
        if let target {
            screen = screens.first { $0.frame.contains(CGPoint(x: target.midX, y: target.midY)) }
        }
        if screen == nil || !screens.contains(where: { $0 === screen }) {
            screen = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        }
        guard let screen else { return }
        let host = CommandSurface(state: state)
        let size = host.frame.size
        panel.contentView = host
        if state.continuous { atTop = true }
        else if textMode { atTop = false }
        let frame = Self.position(size: size, available: screen.visibleFrame, avoiding: targets, preferTop: atTop)
        atTop = frame.midY > screen.visibleFrame.midY
        let animate = !visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.acceptsTyping = textMode
        panel.setFrame(frame, display: false)
        host.layoutSubtreeIfNeeded()
        if textMode {
            panel.makeKeyAndOrderFront(nil)
            if let field = Self.input(in: host) { panel.makeFirstResponder(field) }
        } else if !visible { panel.orderFrontRegardless() }
        if animate {
            let appear = CABasicAnimation(keyPath: "transform.scale")
            appear.fromValue = 0.96
            appear.toValue = 1
            appear.duration = 0.16
            host.layer?.add(appear, forKey: "appear")
        }
        while marks.count > targets.count { marks.removeLast().orderOut(nil) }
        for (i, rect) in targets.enumerated() {
            if i == marks.count { marks.append(FloatingPanel(interactive: false)) }
            if rect.isEmpty { marks[i].orderOut(nil) }
            else { highlight(rect, in: marks[i], sensitive: state.sensitive, number: targets.count > 1 ? i + 1 : nil) }
        }
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: panel, notification: .announcementRequested,
                userInfo: [.announcement: state.announcement, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private static func input(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for child in view.subviews {
            if let field = input(in: child) { return field }
        }
        return nil
    }

    func resignText() {
        if panel.isKeyWindow {
            panel.makeFirstResponder(nil)
            panel.resignKey()
        }
        panel.acceptsTyping = false
    }

    func hide() {
        resignText()
        for mark in marks { mark.orderOut(nil) }
        marks.removeAll()
        panel.orderOut(nil)
        panel.contentView = nil
        screen = nil
        atTop = false
    }

    private func highlight(_ target: CGRect, in mark: NSPanel, sensitive: Bool, number: Int?) {
        let extra: CGFloat = number == nil ? 10 : 19
        let rect = target.insetBy(dx: -extra, dy: -extra).integral
        let view = NSView(frame: CGRect(origin: .zero, size: rect.size))
        view.wantsLayer = true
        let ring = CAShapeLayer()
        ring.frame = view.bounds
        ring.contentsScale = screen?.backingScaleFactor ?? 2
        ring.path = CGPath(roundedRect: view.bounds.insetBy(dx: extra - 4, dy: extra - 4), cornerWidth: 7, cornerHeight: 7, transform: nil)
        ring.fillColor = NSColor.clear.cgColor
        ring.strokeColor = (sensitive ? NSColor.systemOrange : NSColor.white).cgColor
        ring.lineWidth = 2
        ring.shadowRadius = 2
        ring.shadowOffset = .zero
        ring.shadowColor = NSColor.black.cgColor
        ring.shadowOpacity = 0.9
        let outline = CAShapeLayer()
        outline.frame = ring.frame
        outline.path = ring.path
        outline.fillColor = nil
        outline.lineWidth = 3.5
        outline.strokeColor = NSColor.black.withAlphaComponent(0.68).cgColor
        view.layer?.addSublayer(outline)
        view.layer?.addSublayer(ring)
        if let number {
            let label = NSTextField(labelWithString: String(number))
            label.frame = CGRect(x: 4, y: rect.height - 24, width: 20, height: 20)
            label.alignment = .center
            label.font = .systemFont(ofSize: 13, weight: .bold)
            label.textColor = .white
            label.wantsLayer = true
            label.layer?.cornerRadius = 10
            label.layer?.borderWidth = 1.5
            label.layer?.borderColor = NSColor.white.cgColor
            label.layer?.backgroundColor = NSColor.black.cgColor
            view.addSubview(label)
        }
        mark.contentView = view
        mark.setFrame(rect, display: true)
        mark.orderFrontRegardless()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let animation = CABasicAnimation(keyPath: "transform.scale")
            animation.fromValue = 1 + min(0.4, 10 / max(target.width, target.height))
            animation.toValue = 1
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animation.duration = 0.22
            ring.add(animation, forKey: "land")
            outline.add(animation, forKey: "land")
        }
    }
}
