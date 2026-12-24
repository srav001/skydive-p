// A disposable, offline target for scripts/test-desktop.sh. No files, pasteboard,
// accounts, network, permission prompts, or interaction with other processes.
import AppKit

@MainActor private final class Placard: NSView {
    var text = "Project code: ORCHID" { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        (text as NSString).draw(in: bounds, withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 30, weight: .medium), .foregroundColor: NSColor.labelColor
        ])
    }
}

@main @MainActor
final class Fixture: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 680, height: 450),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let title = NSTextField()
    let body = NSTextField()
    let search = NSSearchField()
    let row = NSView()
    let secure = NSSecureTextField()
    let cover = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
    var count = 0
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let fixture = Fixture()
        app.delegate = fixture
        withExtendedLifetime(fixture) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseUp]) { event in
            let point = event.locationInWindow
            let hit = event.window?.contentView?.hitTest(point)
            let kind = hit.map { String(describing: type(of: $0)) } ?? "-"
            FileHandle.standardError.write(Data("FIXTURE \(event.type) target=\(kind) at=\(point) window=\(event.windowNumber)\n".utf8))
            return event
        }
        window.title = "Sandbox"
        window.isRestorable = false
        window.center()
        guard let content = window.contentView else { fatalError() }
        func mount(_ view: NSView, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            view.frame = CGRect(x: x, y: y, width: w, height: h)
            content.addSubview(view)
        }
        title.placeholderString = "Subject"
        title.setAccessibilityLabel("Subject")
        body.placeholderString = "Message"
        body.setAccessibilityLabel("Message")
        secure.placeholderString = "Restricted"
        secure.isHidden = true
        mount(title, 22, 386, 636, 28)
        mount(body, 22, 340, 636, 28)
        mount(secure, 22, 18, 242, 28)
        search.setAccessibilityLabel("Search")
        search.stringValue = "old query"
        mount(search, 278, 18, 198, 28)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel("First draft")
        mount(row, 493, 15, 165, 34)
        let item = NSButton(title: "Read draft", target: self, action: #selector(advance))
        item.frame = row.bounds
        row.addSubview(item)
        row.setAccessibilityChildren([item])
        title.nextKeyView = body
        body.nextKeyView = title
        let list = NSScrollView()
        list.hasVerticalScroller = true
        list.autohidesScrollers = false
        let rows = NSView(frame: CGRect(x: 0, y: 0, width: 590, height: 3000))
        for index in 0..<60 {
            let row = NSTextField(labelWithString: "Observation \(index + 1)")
            row.frame = CGRect(x: 12, y: 2960 - index * 50, width: 420, height: 22)
            rows.addSubview(row)
        }
        list.documentView = rows
        list.contentView.scroll(to: .init(x: 0, y: 3000))
        mount(list, 22, 114, 636, 195)
        list.contentView.scroll(to: .init(x: 0, y: 2805))
        // Render the answer only in pixels, never as a control name.
        let placard = Placard()
        placard.isHidden = true
        mount(placard, 112, 139, 552, 144)
        mount(NSButton(checkboxWithTitle: "Pin draft", target: nil, action: nil), 22, 67, 127, 32)
        for (index, pair) in [("Advance", #selector(advance)), ("No effect", #selector(noEffect)),
                              ("Show secure", #selector(showSecure))].enumerated() {
            mount(NSButton(title: pair.0, target: self, action: pair.1), 158 + index * 168, 67, 152, 32)
        }
        let main = NSMenu()
        let root = NSMenuItem()
        let menu = NSMenu(title: "Fixture")
        root.submenu = menu
        menu.addItem(withTitle: "Advance counter", action: #selector(advance), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        main.addItem(root)
        NSApp.mainMenu = main
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(title)
        NSApp.activate()
        FileHandle.standardInput.readabilityHandler = { input in
            let command = String(decoding: input.availableData, as: UTF8.self)
            DispatchQueue.main.async {
                switch command.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "mutate": self.advance()
                case "focus": self.window.makeFirstResponder(self.body)
                case "original": self.window.makeFirstResponder(self.title)
                case "selection": self.title.currentEditor()?.selectedRange = NSRange(location: 1, length: 2)
                case "replace":
                    if let editor = self.title.currentEditor() {
                        let selection = editor.selectedRange
                        editor.string = "Edited draft"
                        editor.selectedRange = selection
                    }
                case "query":
                    self.window.makeFirstResponder(self.search)
                    self.search.currentEditor()?.selectedRange = NSRange(location: 3, length: 0)
                case "reuse": self.row.setAccessibilityLabel("Second draft")
                case "reveal": self.secure.isHidden = false
                case "conceal": self.secure.isHidden = true
                case "placard":
                    list.isHidden = true
                    placard.isHidden = false
                case "change": placard.text = "Project code: MAPLE"
                case "departures": placard.text = "Oslo      On time\nLima      Delayed\nTokyo     Boarding"
                case "reschedule": placard.text = "Oslo      Delayed\nLima      On time\nTokyo     Boarding"
                case "bus": placard.text = "City bus departs at 4 PM"
                case "later": placard.text = "City bus departs at 7 PM"
                case "cover":
                    self.cover.title = "Shield"
                    self.cover.level = .floating
                    self.cover.setFrame(self.window.frame, display: true)
                    self.cover.orderFront(nil)
                case "uncover": self.cover.orderOut(nil)
                default: NSApp.terminate(nil)
                }
            }
        }
    }
    @objc func advance() { count += 1; window.title = "Sandbox \(count)" }
    @objc func noEffect() {}
    @objc func showSecure() { secure.isHidden = false; window.makeFirstResponder(secure) }
}
