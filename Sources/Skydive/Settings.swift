import AppKit
import Observation
import SkydiveCore
import SkydiveMac

@Observable @MainActor
final class Preferences {
    private let defaults: UserDefaults
    var trigger: Trigger { didSet { defaults.set(trigger.rawValue, forKey: "trigger"); changed() } }
    var mode: Mode { didSet { defaults.set(mode.rawValue, forKey: "mode"); changed() } }
    var speed: CursorSpeed { didSet { defaults.set(speed.rawValue, forKey: "speed"); changed() } }
    var menuIcon: Bool { didSet { defaults.set(menuIcon, forKey: "menuIcon"); changed() } }
    var tapForVoice: Bool { didSet { defaults.set(tapForVoice, forKey: "tapForVoice"); changed() } }
    var liveScreen: Bool { didSet { defaults.set(liveScreen, forKey: "liveScreen"); changed() } }
    var welcomed: Bool { didSet { defaults.set(welcomed, forKey: "welcomed") } }
    var page = 0
    var granted = Set<Access>()
    private(set) var controlTarget: App?
    var ready: Bool { granted.contains(.input) && (Access.perApp || granted.contains(.accessibility)) }
    enum ModelState: String {
        case onDemand = "On demand", ready = "Prepared", missing = "Not installed", noInput = "Check microphone"
        case preparing = "Preparing…", failed = "Preparation failed"
    }
    var speech = ModelState.onDemand
    var engine = ModelState.onDemand
    var preparing = false
    var response: String?
    @ObservationIgnored var changed: () -> Void = {}

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        trigger = Trigger(rawValue: defaults.string(forKey: "trigger") ?? "") ?? .command
        mode = Mode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .guide
        speed = CursorSpeed(rawValue: defaults.string(forKey: "speed") ?? "") ?? .smooth
        tapForVoice = defaults.object(forKey: "tapForVoice") as? Bool ?? true
        liveScreen = defaults.object(forKey: "liveScreen") as? Bool ?? true
        menuIcon = defaults.object(forKey: "menuIcon") as? Bool ?? true
        welcomed = defaults.bool(forKey: "welcomed")
        if Access.perApp, let data = defaults.data(forKey: "controlTarget"),
           let target = try? JSONDecoder().decode(AppBinding.self, from: data) {
            controlTarget = App(target.name, bundle: target.bundle)
        }
    }

    var needsMenu: Bool { trigger == .none || trigger == .instant || !granted.contains(.input) }
    var shortcutHelp: String {
        switch trigger {
        case .none: "Use the menu bar to start."
        case .instant: "Hold to speak instantly. Type from the menu bar."
        default: tapForVoice && granted.contains(.microphone) ?
            "Tap for Live Voice. Hold for one request. Esc to stop." : "Tap to type. Hold to speak. Esc to stop."
        }
    }

    // Remember only which app to check, never an authorization or process ID.
    func selectControlTarget(_ app: App) {
        guard controlTarget?.bundle != app.bundle else { return }
        controlTarget = App(app.name, bundle: app.bundle)
        defaults.set(try? JSONEncoder().encode(AppBinding(app)), forKey: "controlTarget")
        granted.remove(.accessibility)
    }

    @discardableResult func requestControl(of app: App) throws -> Bool {
        let allowed = try Access.askForControl(of: app)
        selectControlTarget(app)
        if allowed { granted.insert(.accessibility) }
        else { granted.remove(.accessibility) }
        return allowed
    }

    @discardableResult func refreshPermissions(
        check: (Access) -> Bool = { $0.granted },
        control: (App) -> Bool = { (try? Access.hasControl(of: $0)) == true }
    ) -> Bool {
        let current = Set(Access.allCases.filter { access in
            if access.scoped, let controlTarget { return control(controlTarget) }
            return check(access)
        })
        guard current != granted else { return false }
        granted = current
        return true
    }

    func syncPermissions() {
        if refreshPermissions() { changed() }
    }

    func refresh() {
        refreshPermissions()
        if !LocalIntelligence.installed { engine = .missing }
        else if engine == .missing { engine = .onDemand }
    }
}

/// The first request on macOS 27.3 may only register Skydive in the + menu.
/// Select a real app before asking; never request an all-apps override.
@MainActor final class AppControlSheet: NSObject {
    let alert = NSAlert()
    let picker = NSPopUpButton()
    private let apps: [App]
    private let request: NSButton

    init(apps: [App]) {
        self.apps = apps
        alert.alertStyle = .informational
        alert.messageText = "Set Up App Control"
        alert.informativeText = """
            Choose one app for Skydive to read and control.

            If macOS opens System Settings, click + and select Skydive under Recently Requested. Then select Choose Apps and use Ask First for that app.
            """
        request = alert.addButton(withTitle: "Request Access")
        request.isEnabled = false
        request.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open System Settings")
        super.init()
        picker.addItem(withTitle: apps.isEmpty ? "No available apps" : "Choose an app…")
        picker.addItems(withTitles: apps.map(\.name))
        picker.setAccessibilityLabel("App to control")
        picker.frame.size = NSSize(width: 280, height: 28)
        picker.isEnabled = !apps.isEmpty
        picker.target = self
        picker.action = #selector(selected)
        alert.accessoryView = picker
    }

    var target: App? {
        let index = picker.indexOfSelectedItem - 1
        return apps.indices.contains(index) ? apps[index] : nil
    }

    @objc private func selected() {
        request.isEnabled = target != nil
        picker.toolTip = target?.bundle
    }

    func present(in window: NSWindow, prefs: Preferences) {
        alert.beginSheetModal(for: window) { [self, weak window] response in
            guard let window, window.isVisible else { return }
            if response == .alertThirdButtonReturn {
                if let target { prefs.selectControlTarget(target) }
                Access.accessibility.openSettings()
                return
            }
            guard response == .alertFirstButtonReturn, let target else { return }
            do {
                let allowed = try prefs.requestControl(of: target)
                if !allowed { Access.accessibility.openSettings() }
            } catch {
                let problem = NSAlert()
                problem.messageText = "Couldn’t request access"
                problem.informativeText = error.localizedDescription
                problem.beginSheetModal(for: window)
            }
        }
    }
}

enum SettingEvent {
    case type, speak, prepare, clear, quit
}

extension Access {
    var scoped: Bool { self == .accessibility && Self.perApp }
    var symbol: String {
        switch self {
        case .accessibility: "cursorarrow.click.2"
        case .microphone: "mic.fill"
        case .screen: "rectangle.inset.filled.on.rectangle"
        case .input: "keyboard.fill"
        }
    }
    var purpose: String {
        switch self {
        case .accessibility:
            if scoped { "Choose apps to control." }
            else { "Interact with app controls." }
        case .microphone: "Optional. Give voice commands."
        case .screen: "Optional. Read visual details."
        case .input: "Use shortcuts and Esc to stop."
        }
    }
}

/// Onboarding and settings share the same native permission controls.
@MainActor
final class SettingsView: NSView, NSToolbarDelegate {
    let groups = NSGlassEffectContainerView()
    private let prefs: Preferences
    private let library: SavedLibrary?
    private let event: (SettingEvent) -> Void
    private let width: CGFloat = 476
    var showsPermissions: Bool { !prefs.welcomed || prefs.page == 1 }
    private var setupHint: String {
        Access.perApp ? "Allow Input Monitoring to start. Choose apps as needed." :
            "Allow Accessibility and Input Monitoring to start."
    }
    private let pages: [(title: String, symbol: String)] = [
        ("General", "slider.horizontal.3"), ("Permissions", "hand.raised"),
        ("On This Mac", "desktopcomputer"), ("Saved", "bookmark")
    ]
    private var pageIDs: [NSToolbarItem.Identifier] { pages.map { .init($0.title) } }

    init(settings: Preferences, permissions: Bool = false, library: SavedLibrary? = nil, event: @escaping (SettingEvent) -> Void) {
        self.prefs = settings
        self.library = library
        self.event = event
        settings.page = permissions ? 1 : 0
        super.init(frame: .zero)
        // One window material below the controls. The individual lenses
        // are siblings, never glass buttons nested in a glass background.
        groups.autoresizingMask = [.width, .height]
        addSubview(groups)
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureToolbar()
    }

    private func configureToolbar() {
        guard let window, window.styleMask.contains(.titled), prefs.welcomed else { return }
        if window.toolbar == nil {
            let bar = NSToolbar(identifier: "Settings")
            bar.delegate = self
            bar.displayMode = .iconAndLabel
            bar.allowsDisplayModeCustomization = false
            window.toolbarStyle = .preference
            window.toolbar = bar
        }
        window.toolbar?.selectedItemIdentifier = pageIDs[prefs.page]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { pageIDs }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { pageIDs }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { pageIDs }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let index = pageIDs.firstIndex(of: id) else { return nil }
        let page = pages[index]
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = page.title
        item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.title)
        item.target = self
        item.action = #selector(changePage)
        return item
    }

    private func refresh() {
        withObservationTracking {
            let body = Column(width)
            if prefs.welcomed {
                configureToolbar()
                switch prefs.page {
                case 1: permissions(body)
                case 2: models(body)
                case 3:
                    if let library {
                        body.put(SavedPage(width: width, session: library.session, choices: library.choices))
                    }
                default: general(body)
                }
            } else { welcome(body) }
            let footer = actions()
            let content = Column(width + 40)
            let top: CGFloat = 18
            let bottom = footer.frame.height + 36
            let wanted = max(prefs.welcomed ? 455 : 0, body.frame.height + top + bottom)
            let chrome = window.map { $0.frame.height - $0.contentLayoutRect.height } ?? (prefs.welcomed ? 100 : 32)
            let height = min(wanted, ((window?.screen ?? NSScreen.main)?.visibleFrame.height ?? wanted + chrome + 20) - chrome - 20)
            let viewport = height - top - bottom
            if body.frame.height <= viewport {
                content.put(body, gap: top, centered: true)
            } else {
                let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: width + 16, height: viewport))
                scroll.hasVerticalScroller = true
                scroll.drawsBackground = false
                scroll.documentView = body
                content.put(scroll, gap: top, inset: 20)
            }
            content.put(footer, gap: height - footer.frame.height - 18 - content.frame.height, centered: true)
            content.frame.size.height = height
            if let window, window.contentView === self, frame.size != content.frame.size {
                let old = window.frame
                var next = window.frameRect(forContentRect: content.bounds)
                next.origin = CGPoint(x: old.minX, y: old.maxY - next.height)
                window.setFrame(window.constrainFrameRect(next, to: window.screen), display: false)
            } else { frame.size = content.frame.size }
            groups.frame = bounds
            groups.contentView = content
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func actions() -> NSView {
        let quit = Button(title: "Quit Skydive", target: nil, action: nil).onPress { [event] in event(.quit) }
        quit.bezelStyle = .accessoryBarAction
        quit.isBordered = false
        quit.sizeToFit()
        var actions = [NSView]()
        if !prefs.welcomed {
            actions.append(Button("Settings", floating: true) { [prefs] in prefs.welcomed = true })
        }
        let voice = prefs.granted.contains(.microphone)
        let start = Button("Type a command", primary: !voice, floating: true) { [prefs, event] in
            prefs.welcomed = true
            event(.type)
        }
        start.isEnabled = prefs.ready
        if !voice && prefs.page != 3 { start.keyEquivalent = "\r" }
        start.toolTip = prefs.ready ? "Open the command bar" : setupHint
        actions.append(start)
        if voice {
            let speak = Button("Start Live Voice", primary: true, floating: true) { [prefs, event] in
                prefs.welcomed = true
                event(.speak)
            }
            speak.isEnabled = prefs.ready
            speak.toolTip = prefs.ready ? "Listen until you press Esc or go quiet for five minutes" : setupHint
            actions.append(speak)
        }
        return row([quit], trailing: actions, width: width)
    }

    private func tile(_ symbol: String, _ title: String, detail: String? = nil, active: Bool = true,
                      control: NSView? = nil) -> NSView {
        let icon = disc(symbol, active: active, diameter: 38)
        let name = Column(width - 76 - (control.map { $0.frame.width + 12 } ?? 0))
        name.put(label(title, 14, .semibold, limit: name.frame.width))
        if let detail {
            name.put(paragraph(detail, width: name.frame.width, size: 12, color: .secondaryLabelColor), gap: 1)
        }
        let body = row([icon, name], trailing: control.map { [$0] } ?? [],
                       width: width - 26, height: max(60, name.frame.height + 20), gap: 12)
        return glass(body, radius: body.frame.height / 2, dx: 13, interactive: control != nil)
    }

    private func welcome(_ body: Column) {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame.size = CGSize(width: 66, height: 66)
        icon.setAccessibilityElement(false)
        let intro = Column(width - 94)
        intro.put(label("Skydive", 25, .semibold))
        intro.put(label("Control your Mac by voice or text. Everything runs locally.", 13,
                        color: .secondaryLabelColor), gap: 3)
        body.put(row([icon, intro], gap: 12), centered: true)
        let trigger: String = switch prefs.trigger {
        case .command: "command"
        case .control: "control"
        case .instant: "keyboard"
        case .none: "menubar.rectangle"
        }
        body.put(tile(trigger, prefs.trigger == .none ? "Menu bar" : prefs.trigger.rawValue,
                      detail: prefs.shortcutHelp), gap: 18)
        let caption = prefs.ready ? "Ready to try a command" : setupHint
        body.put(label(caption, 12, .medium, color: .secondaryLabelColor, limit: width - 26), gap: 18, inset: 13)
        accessRows(body)
    }

    private func accessRows(_ body: Column) {
        let gap: CGFloat = 10
        let inner = (width - gap) / 2 - 32
        func tile(_ access: Access) -> NSView {
            let allowed = prefs.granted.contains(access)
            var accessories = [NSView]()
            if allowed {
                let check = glyph("checkmark", size: 14, color: .systemGreen)
                let status = label("Allowed", 12, .medium)
                status.setAccessibilityLabel(access.name + " allowed")
                accessories = [check, status]
            }
            if access.scoped {
                let setup = { [weak self] in
                    guard let self, let library else { return }
                    Task { [weak self] in
                        let apps = await library.choices()
                        guard let self, let window, window.isVisible, window.attachedSheet == nil,
                              showsPermissions else { return }
                        AppControlSheet(apps: apps).present(in: window, prefs: prefs)
                    }
                }
                if allowed {
                    accessories.append(Button.icon("ellipsis.circle", label: "Manage App Control", action: setup))
                } else {
                    let button = Button("Set Up…", action: setup)
                    button.setAccessibilityLabel("Set up App Control")
                    button.toolTip = "Request access to one app"
                    accessories.append(button)
                }
            } else if !allowed {
                let button = Button("Allow") { [prefs] in
                    Task { await access.request(); prefs.syncPermissions() }
                }
                button.setAccessibilityLabel(button.title + " " + access.name)
                accessories.append(button)
            } else if access == .accessibility {
                accessories.append(Button.icon("ellipsis.circle", label: "Manage Accessibility") { access.openSettings() })
            }
            let box = Column(inner)
            box.put(row([disc(access.symbol, active: allowed, diameter: 36)], trailing: accessories, width: inner, gap: 3))
            box.put(label(access.name, 14, .semibold), gap: 9)
            let detail = access.scoped ? prefs.controlTarget.map {
                (allowed ? "Allowed for " : "Needs access to ") + $0.name
            } : nil
            box.put(label(detail ?? (access.scoped && allowed ? "App access enabled." : access.purpose),
                          12, color: .secondaryLabelColor, limit: inner), gap: 2)
            return glass(box, radius: 28, dx: 16, dy: 14, interactive: !allowed || access == .accessibility)
        }
        body.put(row([tile(.input), tile(.accessibility)], gap: gap), gap: 12)
        body.put(row([tile(.microphone), tile(.screen)], gap: gap), gap: gap)
        if let app = prefs.controlTarget, !prefs.granted.contains(.accessibility) {
            let help = "In System & App Protection Override, click + → Skydive → Choose Apps → \(app.name) → Ask First. If Skydive isn’t listed, locate this copy in Finder."
            body.put(paragraph(help, width: width - 24, size: 12, color: .secondaryLabelColor), gap: 14, inset: 12)
            let locate = Button("Show in Finder", floating: true) {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            let settings = Button("Open System Settings", floating: true) { Access.accessibility.openSettings() }
            body.put(row([locate, settings]), gap: 10, centered: true)
        }
    }

    private func general(_ body: Column) {
        let trigger = NSPopUpButton()
        trigger.addItems(withTitles: Trigger.allCases.map(\.rawValue))
        trigger.selectItem(withTitle: prefs.trigger.rawValue)
        trigger.target = self
        trigger.action = #selector(changeTrigger)
        trigger.sizeToFit()
        let mode = NSSegmentedControl(labels: Mode.allCases.map(\.rawValue), trackingMode: .selectOne,
                                      target: self, action: #selector(changeDefaultMode))
        mode.segmentStyle = .capsule
        mode.selectedSegment = Mode.allCases.firstIndex(of: prefs.mode)!
        mode.sizeToFit()
        let speed = NSPopUpButton()
        speed.addItems(withTitles: CursorSpeed.allCases.map(\.rawValue))
        speed.selectItem(withTitle: prefs.speed.rawValue)
        speed.target = self
        speed.action = #selector(changeSpeed)
        speed.sizeToFit()
        let menu = NSSwitch()
        menu.isEnabled = !prefs.needsMenu
        menu.state = !menu.isEnabled || prefs.menuIcon ? .on : .off
        menu.target = self
        menu.action = #selector(toggleMenu)
        menu.sizeToFit()
        let live = NSSwitch()
        live.state = prefs.tapForVoice ? .on : .off
        live.isEnabled = prefs.trigger == .command || prefs.trigger == .control
        live.target = self
        live.action = #selector(toggleLive)
        live.sizeToFit()
        let window = NSSwitch()
        window.state = prefs.liveScreen ? .on : .off
        window.target = self
        window.action = #selector(toggleLiveScreen)
        window.sizeToFit()

        func setting(_ symbol: String, _ name: String, _ control: NSControl, detail: String? = nil,
                     active: Bool = true, gap: CGFloat = 9) {
            control.setAccessibilityLabel(name)
            body.put(tile(symbol, name, detail: detail, active: active, control: control), gap: gap)
        }
        setting("keyboard", "Shortcut", trigger, detail: prefs.shortcutHelp, active: prefs.trigger != .none, gap: 0)
        setting("eye", "Typing and push-to-talk", mode, detail: prefs.mode == .guide ?
            "Review each plan before it runs." : "Reuse approvals. Sensitive actions still ask.")
        setting("cursorarrow.motionlines", "Action speed", speed)
        setting("menubar.rectangle", "Show in menu bar", menu, active: menu.state == .on)
        setting("mic.fill", "Tap for Live Voice", live,
                detail: "Navigation runs immediately. Tap again, press Esc or stay quiet for 5 minutes to stop.",
                active: live.state == .on)
        setting("macwindow", "Follow the active window", window,
                detail: "During Live Voice, use Screen Recording to read the front window locally. No video is saved.",
                active: window.state == .on)
    }

    private func permissions(_ body: Column) {
        body.put(label("App access", 18, .semibold), inset: 12)
        body.put(label("Voice and screen access are optional.", 13, color: .secondaryLabelColor), gap: 3, inset: 12)
        accessRows(body)
        body.put(paragraph("Audio and window images stay on this Mac. Live Voice can send a reviewed ChatGPT draft when you say “Send it”.",
                           width: width - 24, size: 12, color: .secondaryLabelColor), gap: 14, inset: 12)
    }

    private func models(_ body: Column) {
        body.put(label("Local models", 18, .semibold), inset: 12)
        body.put(paragraph("Prepare ahead for a faster first command. This can take a few minutes. Idle models unload to free memory.",
                           width: width - 24, size: 13, color: .secondaryLabelColor), gap: 4, inset: 12)
        func status(_ icon: String, _ title: String, _ model: String, _ state: Preferences.ModelState) {
            let caption = label(state.rawValue, 13, .medium, color: .secondaryLabelColor)
            body.put(tile(icon, title, detail: model, active: state == .ready, control: caption), gap: 10)
        }
        status("waveform", "Speech", "Cohere Nano", prefs.speech)
        status("macwindow", "Screen", "Gemma 4 E2B", prefs.engine)
        if let response = prefs.response {
            body.put(tile("timer", "Last proposal", control: label(response, 13, .medium)), gap: 10)
        }
        let missing = [(prefs.speech, "scripts/setup-speech.sh"), (prefs.engine, "scripts/setup-gemma.sh")]
            .compactMap { $0.0 == .missing ? $0.1 : nil }
        if !missing.isEmpty {
            body.put(paragraph("In the project folder, run " + missing.joined(separator: " and ") +
                               " to download the missing models, then choose Prepare models.",
                               width: width, size: 12, selectable: true), gap: 10)
        } else if prefs.speech == .failed || prefs.engine == .failed {
            body.put(paragraph("Run scripts/verify-offline.sh in the project folder to identify what failed. This won’t use your microphone or screen.",
                               width: width, size: 12, selectable: true), gap: 10)
        }
        let prepare = Button(prefs.preparing ? "Preparing…" : "Prepare models", floating: true) { [event] in event(.prepare) }
        prepare.isEnabled = !prefs.preparing
        body.put(row([prepare], trailing: [Button("Clear session", floating: true) { [event] in event(.clear) }], width: width), gap: 16)
    }

    @objc private func changePage(_ sender: NSToolbarItem) {
        guard let page = pageIDs.firstIndex(of: sender.itemIdentifier) else { return }
        if page == 1 { prefs.syncPermissions() }
        prefs.page = page
    }
    @objc private func changeTrigger(_ sender: NSPopUpButton) { prefs.trigger = Trigger.allCases[sender.indexOfSelectedItem] }
    @objc private func changeDefaultMode(_ sender: NSSegmentedControl) { prefs.mode = Mode.allCases[sender.selectedSegment] }
    @objc private func changeSpeed(_ sender: NSPopUpButton) { prefs.speed = CursorSpeed.allCases[sender.indexOfSelectedItem] }
    @objc private func toggleMenu(_ sender: NSSwitch) { prefs.menuIcon = sender.state == .on }
    @objc private func toggleLive(_ sender: NSSwitch) { prefs.tapForVoice = sender.state == .on }
    @objc private func toggleLiveScreen(_ sender: NSSwitch) { prefs.liveScreen = sender.state == .on }
}

@MainActor final class SettingsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var permissionCheck: DelayedAction?
    var didClose: (() -> Void)?
    var recheckPermissions: (() -> Void)?
    var visible: Bool { window?.isVisible == true }

    func show(settings: Preferences, permissions: Bool = false, library: SavedLibrary? = nil, event: @escaping (SettingEvent) -> Void) {
        if permissions && settings.welcomed { settings.page = 1 }
        if window == nil {
            let view = SettingsView(settings: settings, permissions: permissions, library: library, event: event)
            let panel = NSWindow(contentRect: view.bounds, styleMask: [.titled, .closable, .miniaturizable],
                                 backing: .buffered, defer: false)
            panel.title = "Skydive"
            panel.contentView = view
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }
    private var showsPermissions: Bool { (window?.contentView as? SettingsView)?.showsPermissions == true }

    func windowDidBecomeKey(_ notification: Notification) {
        permissionCheck = nil
        if showsPermissions { recheckPermissions?() }
    }

    // A visible window behind System Settings can stay inactive throughout a
    // grant or revocation. Don't poll once hidden, closed or back in Skydive.
    func windowDidResignKey(_ notification: Notification) { watchSettings() }
    func windowDidChangeOcclusionState(_ notification: Notification) { watchSettings() }
    private func watchSettings() {
        permissionCheck = nil
        guard let window, showsPermissions, !window.isKeyWindow, window.occlusionState.contains(.visible),
              recheckPermissions != nil else { return }
        permissionCheck = DelayedAction(after: .seconds(1)) { [weak self] in
            guard let self, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" else { return }
            recheckPermissions?()
            watchSettings()
        }
    }

    func windowWillClose(_ notification: Notification) {
        permissionCheck = nil
        window = nil
        didClose?()
    }
}
