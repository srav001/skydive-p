import AppKit
import SkydiveCore

@MainActor
struct SavedLibrary {
    let session: Session
    let choices: () async -> [App]
}

/// This page only loads an app catalogue when opened. Discard the form and
/// cancel an unfinished lookup when the user leaves the page.
@MainActor
final class SavedPage: NSView, NSTextFieldDelegate {
    private let session: Session
    private var saved: SavedItems { session.saved }
    private let list: NSScrollView
    private let field = NSTextField(string: "")
    private let picker = NSPopUpButton()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let add = Button("Add") {}
    private var apps: [App]?
    private var operation: Task<Void, Never>?

    init(width: CGFloat, session: Session, choices: @escaping () async -> [App]) {
        self.session = session
        let inner = width - 36
        list = NSScrollView(frame: CGRect(x: 0, y: 0, width: inner, height: 194))
        super.init(frame: .zero)
        let body = Column(width)
        list.drawsBackground = false
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.setAccessibilityLabel("Saved on this Mac")
        body.put(glass(list, radius: 26, dx: 18, dy: 16))
        let form = Column(inner)
        form.put(row([glyph("waveform", size: 15), label("Add a spoken app name", 14, .semibold)], gap: 5))
        picker.addItem(withTitle: "Looking up apps…")
        picker.target = self
        picker.action = #selector(changed)
        picker.isEnabled = false
        picker.setAccessibilityLabel("App to open")
        picker.frame.size = NSSize(width: 162, height: 26)
        field.placeholderString = "What Skydive heard"
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.identifier = .init("spoken-name")
        field.setAccessibilityLabel("Spoken app name")
        field.delegate = self
        field.frame.size = NSSize(width: inner - picker.frame.width - add.frame.width - 16, height: 24)
        add.identifier = .init("add-name")
        add.setAccessibilityLabel("Add spoken name")
        _ = add.onPress { [weak self] in self?.teach() }
        form.put(row([field, picker, add]), gap: 7)
        notice.font = .systemFont(ofSize: 12)
        notice.frame.size = NSSize(width: inner, height: 31)
        form.put(notice, gap: 5)
        body.put(glass(form, radius: 26, dx: 18, dy: 13), gap: 10)
        frame.size = body.frame.size
        addSubview(body)
        refresh()
        operation = Task { [weak self] in
            let apps = await choices()
            guard let self, !Task.isCancelled else { return }
            self.apps = apps
            operation = nil
            picker.removeAllItems()
            picker.addItem(withTitle: apps.isEmpty ? "No available apps" : "Choose an app…")
            picker.addItems(withTitles: apps.map(\.name))
            picker.isEnabled = !apps.isEmpty && saved.issue == nil
            refresh()
        }
    }
    required init?(coder: NSCoder) { nil }
    deinit { operation?.cancel() }

    private func refresh() {
        let width = list.frame.width - 16
        let items = Column(width)
        let installed = Dictionary(grouping: apps ?? [], by: \.bundle)
        func missing(_ binding: AppBinding) -> Bool {
            apps != nil && installed[binding.bundle]?.contains(where: binding.matches) != true
        }
        func section(_ title: String, _ symbol: String, empty: Bool, hint: String) {
            items.put(row([glyph(symbol, size: 15), label(title, 15, .semibold)], gap: 6),
                      gap: items.frame.height == 0 ? 0 : 18)
            if empty { items.put(paragraph(hint, width: width, size: 12, color: .secondaryLabelColor), gap: 6) }
        }
        func remove(_ title: String, _ action: @escaping () throws -> Void) -> Button {
            Button.icon("trash", label: "Delete " + title) { [weak self] in
                guard let self, let window else { return }
                let prompt = NSAlert()
                prompt.messageText = "Delete \(title)?"
                prompt.informativeText = "This removes it from Skydive on this Mac."
                prompt.addButton(withTitle: "Cancel")
                prompt.addButton(withTitle: "Delete").hasDestructiveAction = true
                prompt.beginSheetModal(for: window) { [weak self] response in
                    guard let self, response == .alertSecondButtonReturn else { return }
                    do { try action(); refresh() }
                    catch { message(error.localizedDescription, error: true) }
                }
            }
        }

        section("Routines", "bookmark", empty: saved.routines.isEmpty, hint: "After a plan finishes, choose the bookmark to save its steps.")
        for routine in saved.routines {
            let title = "routine “\(routine.name)”"
            let show = Button.icon("list.number", label: "Show steps for " + title) { [weak self] in
                guard let window = self?.window else { return }
                let info = NSAlert()
                info.messageText = routine.name
                info.informativeText = "Say or type “Run my \(routine.name)”. You’ll approve each step."
                info.accessoryView = stepList(routine.steps, width: 340, maxHeight: 240)
                info.alertStyle = .informational
                info.addButton(withTitle: "Done")
                info.beginSheetModal(for: window)
            }
            let bindings = routine.apps
            let info = Column(width - 90)
            info.put(label(routine.name, 13, .medium, limit: info.frame.width))
            let count = routine.steps.count
            let targets = bindings.contains(where: missing) ? "App unavailable" : bindings.map(\.name).joined(separator: ", ")
            let detail = label("\(count) \(count == 1 ? "step" : "steps")  ·  \(targets)", 11, color: .secondaryLabelColor, limit: info.frame.width)
            detail.toolTip = targets
            info.put(detail, gap: 2)
            let trash = remove(title) { [saved] in try saved.remove(routine) }
            items.put(row([info], trailing: [show, trash], width: width), gap: 7)
        }

        section("Spoken names", "waveform", empty: saved.names.isEmpty, hint: "Teach Skydive a name it mishears when you open an app.")
        for name in saved.names {
            let unavailable = missing(name.target)
            let title = "“\(name.spoken)”  →  \(name.target.name)"
            let text = label(title + (unavailable ? " · Unavailable" : ""), color: unavailable ? .secondaryLabelColor : .labelColor,
                             limit: width - 42)
            text.toolTip = title + "\n" + name.target.bundle
            let trash = remove("spoken name “\(name.spoken)”") { [saved] in try saved.remove(name) }
            items.put(row([text], trailing: [trash], width: width), gap: 3)
        }
        list.documentView = items
        field.isEnabled = saved.issue == nil
        changed()
    }

    private func message(_ text: String, error: Bool = false) {
        notice.stringValue = text
        notice.toolTip = text
        notice.textColor = error ? .systemRed : .labelColor
        notice.alphaValue = error ? 1 : 0.8
    }

    private func candidate() throws -> SpokenName? {
        let index = picker.indexOfSelectedItem - 1
        guard let apps, apps.indices.contains(index), !field.stringValue.trimmed.isEmpty else { return nil }
        return try SpokenName(field.stringValue.trimmed, for: apps[index])
    }

    func controlTextDidChange(_ notification: Notification) { changed() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            window?.selectNextKeyView(nil)
            return true
        }
        return false
    }

    @objc private func changed() {
        add.isEnabled = false
        if let issue = saved.issue { message(issue, error: true); return }
        do {
            if try candidate() != nil { add.isEnabled = operation == nil }
            message("Only for spoken app launches. Typed commands won’t change.")
        } catch { message(error.localizedDescription, error: true) }
    }

    private func teach() {
        guard operation == nil, let item = try? candidate() else { return }
        add.isEnabled = false
        field.isEnabled = false
        picker.isEnabled = false
        operation = Task { [weak self, session] in
            do {
                try await session.addName(item)
                guard let self, !Task.isCancelled else { return }
                operation = nil
                picker.isEnabled = true
                picker.selectItem(at: 0)
                field.stringValue = ""
                refresh()
                message("Saved “\(item.spoken)” for \(item.target.name).")
            } catch {
                guard let self, !Task.isCancelled else { return }
                operation = nil
                picker.isEnabled = saved.issue == nil
                field.isEnabled = saved.issue == nil
                message(error.localizedDescription, error: true)
            }
        }
    }
}
