import AppKit
import SkydiveCore

enum BarContent {
    case typing(String, draft: String = "", correcting: Bool = false)
    case listening
    case transcribing
    case task(Phase)
    case control(App, asked: Bool)

    /// A noise burst may have no transcript. It can clear a receipt, not
    /// a choice, correction prompt or the only way to resume a paused task.
    static func onSpeechStart(_ phase: Phase) -> Self? {
        switch phase {
        case .idle, .result, .stopped: .listening
        default: nil
        }
    }
}

enum BarEvent {
    case screenHint(Bool)
    case hover(Bool), rememberName, proposeSave, saveRoutine(String)
    case type, edit, speak, send(String), toggleMode, stop, pause, resume, show, next, choose(Int), confirm(Bool), settings, permissions
    case askForControl, manageControl
}

@MainActor
struct BarState {
    var content: BarContent
    var mode: Mode = .guide
    var request: String = ""
    var plan: [String] = []
    var completed = 0
    var continuous = false
    var liveScreen = false
    var messagePrompt: String?
    var resume = false
    var answer = false
    var suggestion: SpokenName?
    var canSave = false
    var saved: SavedItems?
    var event: (BarEvent) -> Void = { _ in }

    // A stopped command is not a stopped microphone. Keep the live bar
    // (including its waveform and Stop button) under the explanation.
    var barContent: BarContent {
        if continuous, case .task(.stopped(let problem)) = content, problem.permission == nil { return .listening }
        return content
    }

    var targets: [Control] {
        switch content {
        case .task(.choosing(let options)): options.compactMap { $0.action.target }
        case .task(.reviewing(let p, _)), .task(.acting(let p)), .task(.guiding(let p)): p.action.targets
        default: []
        }
    }
    var sensitive: Bool {
        if case .control = content { return true }
        if case .task(.saving) = content { return true }
        if suggestion != nil { return true }
        if case .task(.reviewing(_, .once)) = content { return true }
        return false
    }
    var label: String {
        switch barContent {
        case .typing: messagePrompt ?? "Type a command"
        case .listening: messagePrompt ?? "Listening"
        case .transcribing: "Transcribing"
        case .control: "App Control"
        case .task(let phase):
            switch phase {
            case .idle: "Ready"
            case .awaitingMessage: "What should the message say?"
            case .clarifying(let question, _): question.prompt
            case .planning: continuous ? "Working" : request
            case .choosing(let options): "Choose a target · 1–\(options.count)"
            case .reviewing(let p, _):
                p.action.isMessageSubmission ? "Ready to send" :
                    continuous || request.isEmpty ? "Review in \(p.app.name)" : request
            case .saving: "Save routine"
            case .acting(let p): continuous ? "Working in \(p.app.name)" : p.action.description
            case .guiding(let p): p.action.description
            case .paused: "You’re in control."
            case .result(let result): answer ? "On this screen" : result.count > 65 ? "Result" : result
            case .stopped(let problem): problem.permission == nil ? "Stopped" : "Needs permission"
            }
        }
    }
    var announcement: String {
        if case .task(.stopped) = content, case .listening = barContent {
            return "Command stopped. Still listening."
        }
        if let suggestion { return "Remember “\(suggestion.spoken)” for \(suggestion.target.name) for voice?" }
        if case .control(let app, let asked) = content {
            return asked ? "Asked macOS about \(app.name)" : "Skydive can’t control \(app.name) yet"
        }
        if case .task(.reviewing(let proposal, _)) = content {
            if proposal.action.isMessageSubmission { return "Review your ChatGPT draft before sending." }
            return "Needs approval: " + proposal.action.description + " in " + proposal.app.name
        }
        return label
    }
    var indicatorColor: NSColor {
        switch content {
        case .listening, .control, .task(.stopped): .systemOrange
        case .task(.result) where !answer: .systemGreen
        default: .controlAccentColor
        }
    }
    var symbol: String? {
        switch barContent {
        case .typing: "keyboard"
        case .listening: "mic.fill"
        case .control: "lock"
        case .task(.idle): "keyboard"
        case .task(.awaitingMessage): "text.bubble"
        case .task(.clarifying): "questionmark.bubble"
        case .transcribing, .task(.planning): nil
        case .task(.reviewing(let p, _)): p.action.isMessageSubmission ? "paperplane.fill" : "eye"
        case .task(.choosing): "eye"
        case .task(.saving): "bookmark"
        case .task(.guiding): "hand.point.up.left"
        case .task(.acting): "cursorarrow"
        case .task(.paused): "pause.circle"
        case .task(.result): answer ? "text.bubble" : "checkmark"
        case .task(.stopped): "exclamationmark.triangle"
        }
    }
}

@MainActor let landingMark: NSImage = {
    let image = NSImage(size: NSSize(width: 19, height: 19), flipped: true) { _ in
        NSColor.black.set()
        let ring = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 9, width: 16, height: 8.7))
        ring.lineWidth = 1.6
        ring.stroke()
        NSBezierPath(ovalIn: NSRect(x: 7.7, y: 11.4, width: 3.6, height: 3.6)).fill()
        for (x, y) in [(8.5, 0.5), (5.0, 3.5), (12.0, 3.5)] {
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 2, height: 7.5 - y), xRadius: 1, yRadius: 1).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}()


/// New controls for every presentation. An approval cannot carry its armed
/// state or the session checkbox across two adjacent decisions.
@MainActor
final class CommandSurface: NSGlassEffectContainerView, NSTextFieldDelegate {
    private let state: BarState
    private let width: CGFloat = 364
    private weak var approval: Button?
    private weak var nameField: NSTextField?
    private weak var notice: NSTextField?
    private(set) weak var waveform: Waveform?

    init(state: BarState) {
        self.state = state
        super.init(frame: .zero)
        let pill = bar()
        let card = details().map { glass($0, radius: 28, dx: 20, dy: 18) }
        let content = Column(max(pill.frame.width, card?.frame.width ?? 0) + 16)
        if let card, !state.continuous { content.put(card, gap: 8, centered: true) }
        content.put(pill, gap: card == nil || state.continuous ? 8 : 10, centered: true)
        if let card, state.continuous { content.put(card, gap: 10, centered: true) }
        content.frame.size.height += 8
        frame = content.bounds
        contentView = content
        let menu = NSMenu()
        menu.addItem(withTitle: "Skydive Settings…", action: #selector(settings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Stop", action: #selector(stop), keyEquivalent: "").target = self
        pill.menu = menu
        if case .task(.result) = state.content, !state.answer, state.suggestion == nil {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
    }

    required init?(coder: NSCoder) { nil }
    @objc private func settings() { state.event(.settings) }
    @objc private func stop() { state.event(.stop) }
    override func mouseEntered(with event: NSEvent) { state.event(.hover(true)) }
    override func mouseExited(with event: NSEvent) { state.event(.hover(false)) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let approval else { return }
        approval.arm(after: state.sensitive ? 0.4 : 0.12)
    }

    private func button(_ title: String, _ action: BarEvent) -> Button {
        Button(title) { [event = state.event] in event(action) }
    }

    private func icon(_ name: String, _ title: String, _ action: BarEvent, help: String? = nil) -> Button {
        Button.icon(name, label: title, help: help) { [event = state.event] in event(action) }
    }

    private func indicator() -> NSView {
        if let symbol = state.symbol {
            return disc(symbol, active: true, diameter: state.continuous ? 30 : 36, tint: state.indicatorColor)
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return disc("hourglass") }
        let spinner = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 36, height: 24))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        return spinner
    }

    private func bar() -> NSView {
        let diameter: CGFloat = state.continuous ? 44 : 52
        var items: [NSView] = [indicator()]
        var controls = [NSView]()
        func circle(_ name: String, _ title: String, _ action: BarEvent) {
            let key = Button.icon(name, label: title, size: 17) { [event = state.event] in event(action) }
            key.frame.size = NSSize(width: diameter, height: diameter)
            controls.append(glass(key, radius: diameter / 2))
        }
        switch state.barContent {
        case .typing(let previous, let draft, _):
            items.append(CommandField(previous: previous, draft: draft, prompt: state.messagePrompt, event: state.event))
            if state.messagePrompt == nil {
                let mode = button(state.mode.rawValue, .toggleMode)
                mode.toolTip = "Change mode · " + state.mode.rawValue
                items.append(mode)
            }
            circle("mic.fill", "Start Live Voice", .speak)
            items.append(icon("xmark", "Close", .stop))
        case .listening:
            let waveform = Waveform(frame: CGRect(x: 0, y: 0, width: state.continuous ? 62 : 118, height: 28))
            self.waveform = waveform
            items.append(waveform)
            if state.continuous { items.append(label(state.label, 13, .medium)) }
            if case .task(.stopped) = state.content { items.append(icon("pencil", "Edit last command", .edit)) }
            else { items.append(icon("keyboard", "Type instead", .type)) }
            if state.continuous { circle("stop.fill", "Stop listening", .stop) }
            else { circle("arrow.up", "Finish", .speak) }
        default:
            let text = label(state.label, 14, .medium, limit: 246)
            text.frame.size.width = max(112, text.frame.width)
            text.toolTip = state.label
            items.append(text)
            if state.continuous {
                let mic = glyph("mic.fill", size: 13, color: .systemOrange)
                mic.toolTip = "Microphone on"
                mic.setAccessibilityElement(true)
                mic.setAccessibilityLabel("Microphone on")
                items.append(mic)
            }
            switch state.content {
            case .task(.saving), .transcribing: break
            case .task(.paused) where state.resume: items.append(button("Continue", .resume))
            case .task(.guiding):
                if !state.plan.isEmpty {
                    text.frame.size.width = min(227, text.frame.width)
                    items.append(label("\(state.completed + 1) of \(state.completed + state.plan.count)", 11, color: .secondaryLabelColor))
                }
                items.append(button(state.plan.count > 1 ? "Next" : "Done", .next))
            case .task(.reviewing(let proposal, _)) where proposal.action.isMessageSubmission:
                // The draft card already owns Edit and Send.
                break
            case .task(.reviewing), .task(.choosing):
                items.append(icon("pencil", "Edit", .edit))
                if !state.continuous { circle("mic.fill", "Voice input", .speak) }
            case .task(.acting), .task(.planning): items.append(icon("pause.fill", "Pause", .pause))
            default:
                if case .task(.result) = state.content, state.canSave {
                    items.append(icon("bookmark", "Save as routine…", .proposeSave))
                }
                items.append(icon("keyboard", "Type a new command", .type))
                if !state.continuous { circle("mic.fill", "Voice input", .speak) }
            }
            switch state.content {
            case .task(.acting), .task(.planning), .transcribing: circle("stop.fill", "Stop", .stop)
            default:
                if state.continuous { circle("stop.fill", "End Live Voice", .stop) }
                else { items.append(icon("xmark", "Close and forget approvals", .stop)) }
            }
        }
        if state.liveScreen {
            let window = glyph("macwindow", size: 14, color: .secondaryLabelColor)
            window.toolTip = "Follow the active window is on"
            window.setAccessibilityElement(true)
            window.setAccessibilityLabel("Follow the active window is on")
            items.insert(window, at: 1)
        }
        let main = glass(row(items, height: diameter, gap: 9), radius: diameter / 2, dx: 9)
        return row([main] + controls, gap: 9)
    }

    private func details() -> NSView? {
        let body = Column(width)
        switch state.content {
        case .task(.saving(let draft)):
            saveCard(draft, in: body)
        case .task(.result) where state.suggestion != nil:
            guard let name = state.suggestion else { return nil }
            body.put(label("Remember for voice?", 15, .semibold))
            body.put(paragraph("“\(name.spoken)”  →  \(name.target.name)", width: width, size: 15), gap: 7)
            saveActions(in: body, teaching: true)
            notify("Only for spoken app launches. Typing won’t change.")
        case .task(.choosing(let options)):
            body.put(label("Which one?", 15, .semibold))
            body.put(label(state.continuous ? "Choose here or say a number. You’ll review it next." :
                "Choose one. You’ll review it next.", 12, color: .secondaryLabelColor), gap: 4)
            for (index, option) in options.enumerated() {
                guard let item = option.action.target else { continue }
                body.put(choice(item, at: index), gap: index == 0 ? 10 : 2)
            }
        case .task(.reviewing(let proposal, let review)):
            decision(proposal, review, in: body)
        case .task(.result(let answer)) where state.answer || answer.count > 65:
            let title = state.request.isEmpty ? "On this screen" : state.request
            body.put(label(title, 13, .semibold, limit: width))
            body.put(paragraph(answer, width: width, size: 14, selectable: true), gap: 8)
        case .control(let app, let asked):
            let title = paragraph(state.announcement, width: width, size: 15, weight: .semibold)
            title.toolTip = app.bundle
            body.put(title)
            let help = asked ? "No prompt? In Settings, click + and look for Skydive under Recently Requested. Choose Apps → \(app.name) → Ask First." :
                "Ask macOS for access to this app only."
            body.put(paragraph(help, width: width), gap: 7)
            let progress = state.completed == 0 ? "" : state.completed == 1 ? "1 step finished. " : "\(state.completed) steps finished. "
            body.put(paragraph(progress + "Check the window, then give a new command. Skydive won’t retry.",
                               width: width, size: 12, color: .secondaryLabelColor), gap: 7)
            let settings = button("Settings…", .manageControl)
            settings.setAccessibilityLabel("Choose apps in System Settings")
            if asked {
                body.put(settings, gap: 13)
            } else {
                let ask = Button("Ask macOS…", primary: true) { [event = state.event] in event(.askForControl) }
                ask.identifier = .init("request-control")
                ask.isEnabled = false
                ask.setAccessibilityLabel("Ask macOS for access to " + app.name)
                approval = ask
                body.put(row([settings], trailing: [ask], width: width), gap: 13)
            }
        case .task(.stopped(let problem)):
            let title = problem.permission.map { $0 + " access needed" } ?? (state.continuous ? "Command stopped" : "Couldn’t do that")
            body.put(label(title, 15, .semibold, limit: width))
            body.put(paragraph(problem.message, width: width), gap: 7)
            if case .listening = state.barContent { break }
            let settings = problem.permission != nil
            let fix = Button(settings ? "Open Settings…" : "Edit command", primary: true) { [event = state.event] in
                event(settings ? .permissions : .edit)
            }
            body.put(row([], trailing: [fix], width: width), gap: 13)
        case .task(.paused(let detail, _)) where detail != state.label:
            body.put(paragraph(detail, width: width))
        default: return nil
        }
        return body
    }

    // AppKit's accessory button cell draws only one line, even when wrapping
    // is enabled. Keep the row's owner visible, and the entire row one target.
    private final class ChoiceLabel: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private func choice(_ item: Control, at index: Int) -> Button {
        let control = button("", .choose(index))
        control.bezelStyle = .accessoryBar
        control.showsBorderOnlyWhileMouseInside = true
        control.frame.size = CGSize(width: width, height: 40)
        let caption = ChoiceLabel(frame: control.bounds)
        let lines = Column(width - 56)
        lines.put(label(item.title, 13, .medium, limit: lines.frame.width))
        if !item.context.isEmpty && item.context != item.title {
            lines.put(label(item.context, 12, color: .secondaryLabelColor, limit: lines.frame.width), gap: 1)
        }
        let contents = row([glyph("\(index + 1).circle.fill", size: 21), lines], height: 40)
        contents.frame.origin.x = 8
        caption.addSubview(contents)
        control.addSubview(caption)
        control.setAccessibilityChildren([])
        control.toolTip = item.locatedTitle
        control.setAccessibilityLabel("\(index + 1). \(item.locatedTitle)")
        return control
    }

    private func saveCard(_ draft: RoutineDraft, in body: Column) {
        body.put(label("Routine name", 15, .semibold))
        let field = NSTextField(string: draft.name)
        field.placeholderString = "Morning setup"
        field.identifier = .init("routine-name")
        field.setAccessibilityLabel("Routine name")
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.frame.size = NSSize(width: width, height: 25)
        field.delegate = self
        nameField = field
        body.put(field, gap: 9)
        let steps = stepList(draft.steps, width: width)
        body.put(steps, gap: 13)
        if steps is NSScrollView { body.put(label("Scroll to review all steps", 11, color: .secondaryLabelColor), gap: 4) }
        saveActions(in: body, teaching: false)
        validate()
    }

    private func saveActions(in body: Column, teaching: Bool) {
        let message = NSTextField(wrappingLabelWithString: "")
        message.font = .systemFont(ofSize: 12)
        message.frame.size = NSSize(width: width, height: 32)
        notice = message
        body.put(message, gap: 10)
        let action = Button(teaching ? "Remember" : "Save", primary: true) { [weak self] in
            guard let self else { return }
            approval?.permitted = false
            nameField?.isEditable = false
            state.event(nameField.map { .saveRoutine($0.stringValue) } ?? .rememberName)
        }
        action.identifier = .init(teaching ? "remember-name" : "save-routine")
        action.isEnabled = false
        approval = action
        body.put(row([], trailing: [button(teaching ? "Not now" : "Cancel", .stop), action], width: width), gap: 9)
    }

    private func notify(_ message: String, error: Bool = false) {
        notice?.stringValue = message
        notice?.textColor = error ? .systemRed : .secondaryLabelColor
        notice?.toolTip = message
    }

    func saveFailed(_ reason: String) {
        notify(reason, error: true)
        nameField?.isEditable = true
        approval?.permitted = nameField == nil
        if let nameField { window?.makeFirstResponder(nameField) }
        NSAccessibility.post(element: self, notification: .announcementRequested,
            userInfo: [.announcement: reason, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private func validate() {
        guard let field = nameField else { return }
        let name = field.stringValue
        do {
            if !name.trimmed.isEmpty {
                if let saved = state.saved { try saved.checkRoutineName(name) }
                else { _ = try Routine.validateName(name) }
            }
            notify("Only on this Mac. You’ll approve each step when you run it.")
            approval?.permitted = !name.trimmed.isEmpty
        } catch {
            notify(error.localizedDescription, error: true)
            approval?.permitted = false
        }
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { stop(); return true }
        // Return in the name field never approves persistence.
        if selector == #selector(NSResponder.insertNewline(_:)) {
            window?.selectNextKeyView(nil)
            return true
        }
        return false
    }

    private func decision(_ proposal: Proposal, _ review: Review?, in body: Column) {
        let count = state.plan.count
        let counter = label("\(state.completed + 1) of \(state.completed + count)", 11, color: .secondaryLabelColor)
        let hasWindow = proposal.action.destination == nil && !proposal.screen.window.isEmpty
        let title = proposal.app.name + (hasWindow ? "  ·  " + proposal.screen.window : "")
        let app = label(title, 13, .semibold, limit: width - counter.frame.width - 56)
        app.toolTip = title
        let image = disc(state.sensitive ? "hand.raised.fill" : "app", active: true, diameter: 28,
                         tint: state.sensitive ? .systemOrange : .controlAccentColor)
        body.put(row([image, app], trailing: count > 0 ? [counter] : [], width: width, gap: 8))
        if case .sendMessage(let value, _, _) = proposal.action {
            let text = paragraph(value, width: width, size: 14, maxHeight: 76)
            body.put(text, gap: 8)
            if text is NSScrollView { body.put(label("Scroll to review the full message", 11, color: .secondaryLabelColor), gap: 4) }
            if state.continuous {
                body.put(label("Say “Send it”, “Change that to…” or “Cancel”.", 13, .medium), gap: 8)
            }
        } else if case let .type(value, field, replace) = proposal.action, value.count > 124 || value.contains("\n") {
            let whereTo = field.map { " in " + $0.locatedTitle } ?? ""
            let verb = replace ? "Replace text with" : "Type"
            body.put(paragraph("\(verb) \(value.count) characters\(whereTo)", width: width, size: 16,
                               weight: .medium, maxHeight: 88), gap: 8)
            let text = paragraph(value, width: width, maxHeight: 72)
            body.put(text, gap: 6)
            if text is NSScrollView { body.put(label("Scroll to review all the text", 11, color: .secondaryLabelColor), gap: 4) }
        } else {
            body.put(paragraph(proposal.action.description, width: width, size: 16, weight: .medium, maxHeight: 132), gap: 8)
        }
        if case .once(let why) = review, !state.continuous || !proposal.action.isMessageSubmission {
            body.put(paragraph(why, width: width, size: 12, color: .secondaryLabelColor), gap: 6)
        }
        if count > 1 {
            let steps = Column(width - 16)
            var visible: CGFloat = 0
            for (index, step) in state.plan.dropFirst().enumerated() {
                let line = label("•   " + step, 12, color: .secondaryLabelColor, limit: steps.frame.width)
                line.toolTip = step
                steps.put(line, gap: index == 0 ? 0 : 4)
                if index < 4 { visible = steps.frame.height }
            }
            if steps.frame.height > visible {
                body.put(label("Then  ·  Scroll for all \(count - 1) remaining steps", 11, .medium), gap: 11)
                let list = NSScrollView(frame: CGRect(x: 0, y: 0, width: width, height: visible))
                list.hasVerticalScroller = true
                list.drawsBackground = false
                list.documentView = steps
                body.put(list, gap: 6)
            } else { body.put(steps, gap: 9) }
        }

        let allow: NSButton?
        if state.mode == .run && review == .app && !state.continuous {
            let box = Button(checkboxWithTitle: "Skip ordinary approvals in \(proposal.app.name) this session", target: nil, action: nil)
            box.identifier = .init("trust")
            box.font = .systemFont(ofSize: 12)
            box.lineBreakMode = .byTruncatingTail
            box.sizeToFit()
            box.frame.size.width = min(box.frame.width, width)
            body.put(box, gap: 12)
            body.put(label("Sending, deleting and changing settings still ask.", 11, color: .secondaryLabelColor), gap: 2, inset: 21)
            allow = box
        } else { allow = nil }

        let cancel = button("Cancel", .stop)
        cancel.toolTip = "Cancel and forget approvals"
        let confirm = Button(confirmTitle(proposal.action), primary: true) { [event = state.event, weak allow] in
            event(.confirm(allow?.state == .on))
        }
        confirm.identifier = .init("approve")
        confirm.isEnabled = false
        confirm.setAccessibilityLabel("Approve: " + proposal.action.description)
        approval = confirm
        let leading = proposal.action.isMessageSubmission ? [button("Edit", .edit)] : [button("Show me", .show)]
        body.put(row(leading, trailing: [cancel, confirm], width: width), gap: 12)
    }
    private func confirmTitle(_ action: Action) -> String {
        if !state.sensitive { return state.plan.count > 1 ? "Run plan" : "Do it" }
        switch action {
        case .launch, .visit, .folder: return "Open"
        case .type: return "Type"
        case .sendMessage: return "Send"
        case .click(let item, let kind):
            if item.label.count < 18, ["send", "buy", "delete", "submit", "publish"].contains(item.label.words) {
                return item.label
            }
            return kind.rawValue
        case .key: return "Press key"
        case .scroll: return "Scroll"
        case .drag: return "Drag"
        }
    }
}
