import AppKit
import SkydiveCore

/// Mac controls, with targets that live exactly as long as the controls.
@MainActor
final class Button: NSButton {
    private var handler: () -> Void = {}
    private var earliestClick: TimeInterval?
    private var arming = false
    var permitted = true { didSet { isEnabled = permitted && !arming } }

    func arm(after delay: TimeInterval) {
        arming = true
        isEnabled = false
        earliestClick = ProcessInfo.processInfo.systemUptime + delay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, window?.isVisible == true else { return }
            arming = false
            isEnabled = permitted
        }
    }

    override func mouseDown(with event: NSEvent) {
        // A queued click or the second half of a double-click must not
        // approve a new step, even if rendering delayed the event loop.
        if let earliestClick, event.timestamp < earliestClick || event.clickCount > 1 { return }
        super.mouseDown(with: event)
    }

    static func icon(_ name: String, label: String, help: String? = nil, size: CGFloat = 14,
                     action: @escaping () -> Void) -> Button {
        let b = Button(image: symbol(name, size: size), target: nil, action: nil)
        b.setAccessibilityLabel(label)
        b.toolTip = help ?? label
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.contentTintColor = .labelColor
        b.setFrameSize(NSSize(width: 32, height: 32))
        return b.onPress(action)
    }

    func onPress(_ action: @escaping () -> Void) -> Self {
        handler = action
        target = self
        self.action = #selector(pressed)
        return self
    }

    @objc private func pressed() { if isEnabled { handler() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
func stepList(_ steps: [RoutineStep], width: CGFloat, maxHeight: CGFloat = 180) -> NSView {
    let lines = steps.enumerated().map { "\($0.offset + 1).   \($0.element.description)" }.joined(separator: "\n")
    return paragraph(lines, width: width, maxHeight: maxHeight)
}

// A control on glass uses a standard system bezel. A control sitting
// independently over the background uses its own AppKit glass bezel.
extension Button {
    convenience init(_ title: String, primary: Bool = false, floating: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        bezelStyle = floating ? .glass : .push
        borderShape = .capsule
        controlSize = .large
        tintProminence = primary ? .primary : .none
        if primary { bezelColor = .controlAccentColor }
        sizeToFit()
        _ = onPress(action)
    }
}

// Share configured SF Symbols, never windows, callbacks or user content.
// AppKit applies appearance and tint on each individual view.
@MainActor private let symbols = NSCache<NSString, NSImage>()
@MainActor func symbol(_ name: String, size: CGFloat) -> NSImage {
    let key = "\(size):\(name)" as NSString
    if let image = symbols.object(forKey: key) { return image }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium)) ?? NSImage()
    symbols.setObject(image, forKey: key)
    return image
}

@MainActor
func glyph(_ name: String, size: CGFloat = 15, color: NSColor = .labelColor) -> NSImageView {
    let view = NSImageView(image: symbol(name, size: size))
    view.setFrameSize(NSSize(width: size + 7, height: size + 7))
    view.contentTintColor = color
    view.setAccessibilityElement(false)
    return view
}

/// A state indicator *inside* a glass group. Plain system fill, no second
/// lens, painted highlight or separate accessibility stop.
@MainActor
func disc(_ name: String, active: Bool = false, diameter: CGFloat = 36, tint: NSColor = .controlAccentColor) -> NSView {
    let plate = NSBox(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
    plate.boxType = .custom
    plate.titlePosition = .noTitle
    plate.contentViewMargins = .zero
    plate.borderWidth = 0
    plate.cornerRadius = diameter / 2
    plate.fillColor = active ? .white : .quaternaryLabelColor
    let icon = glyph(name, size: floor(diameter * 0.47), color: active ? tint : .labelColor)
    icon.frame = plate.bounds
    plate.contentView = icon
    plate.setAccessibilityElement(false)
    return plate
}

@MainActor
func label(_ title: String, _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor, limit: CGFloat? = nil) -> NSTextField {
    let text = NSTextField(labelWithString: title)
    text.font = .systemFont(ofSize: size, weight: weight)
    text.textColor = color
    text.lineBreakMode = .byTruncatingMiddle
    text.usesSingleLineMode = true
    text.sizeToFit()
    if let limit { text.frame.size.width = min(limit, text.frame.width) }
    return text
}

@MainActor
func paragraph(_ title: String, width: CGFloat, size: CGFloat = 13, weight: NSFont.Weight = .regular,
               color: NSColor = .labelColor, maxHeight: CGFloat = 210, selectable: Bool = false) -> NSView {
    let text = NSTextField(wrappingLabelWithString: title)
    text.font = .systemFont(ofSize: size, weight: weight)
    text.textColor = color
    text.isSelectable = selectable
    text.preferredMaxLayoutWidth = width
    text.frame.size = NSSize(width: width, height: ceil(text.intrinsicContentSize.height))
    guard text.frame.height > maxHeight else { return text }
    let line = ceil(NSLayoutManager().defaultLineHeight(for: text.font!))
    let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: width, height: max(line, floor(maxHeight / line) * line)))
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    text.preferredMaxLayoutWidth = scroll.contentSize.width
    text.frame.size = NSSize(width: scroll.contentSize.width, height: ceil(text.intrinsicContentSize.height))
    scroll.documentView = text
    return scroll
}

/// Content is static for one presentation. Lay it out once at native control
/// sizes, without keeping a constraint solver or per-frame update loop alive.
@MainActor
func row(_ leading: [NSView], trailing: [NSView] = [], width: CGFloat = 0, height: CGFloat = 0, gap: CGFloat = 8) -> NSView {
    func span(_ items: [NSView]) -> CGFloat {
        items.reduce(0) { $0 + $1.frame.width } + CGFloat(max(0, items.count - 1)) * gap
    }
    let items = leading + trailing
    let size = CGSize(width: max(width, span(items)), height: max(height, items.map(\.frame.height).max() ?? 0))
    let box = NSView(frame: CGRect(origin: .zero, size: size))
    var x: CGFloat = 0
    for (i, item) in items.enumerated() {
        if i == leading.count { x = size.width - span(trailing) }
        item.setFrameOrigin(CGPoint(x: x, y: floor((size.height - item.frame.height) / 2)))
        box.addSubview(item)
        x += item.frame.width + gap
    }
    return box
}

@MainActor final class Column: NSView {
    override var isFlipped: Bool { true }
    init(_ width: CGFloat) { super.init(frame: CGRect(x: 0, y: 0, width: width, height: 0)) }
    required init?(coder: NSCoder) { nil }

    func put(_ view: NSView, gap: CGFloat = 0, inset: CGFloat = 0, centered: Bool = false) {
        let x = centered ? floor((frame.width - view.frame.width) / 2) : inset
        view.setFrameOrigin(CGPoint(x: x, y: frame.height + gap))
        addSubview(view)
        frame.size.height = view.frame.maxY
    }
}

@MainActor
func glass(_ body: NSView, radius: CGFloat, dx: CGFloat = 0, dy: CGFloat = 0, interactive: Bool = true) -> NSGlassEffectView {
    let box = NSView(frame: CGRect(x: 0, y: 0, width: body.frame.width + 2 * dx, height: body.frame.height + 2 * dy))
    let glass = NSGlassEffectView(frame: box.bounds)
    glass.style = .regular
    glass.effectIsInteractive = interactive
    glass.cornerRadius = radius
    body.setFrameOrigin(CGPoint(x: dx, y: dy))
    box.addSubview(body)
    glass.contentView = box
    return glass
}
