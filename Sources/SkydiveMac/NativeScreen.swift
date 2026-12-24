import AppKit
import ApplicationServices
import SkydiveCore

/// Native references stay on the desktop executor. Public observations contain
/// only value types and a monotonically increasing revision.
final class NativeScreen {
    let app: App
    let root: AXUIElement
    let window: AXUIElement?
    let focus: AXUIElement?
    let title: String
    let caret: CFRange?
    let pasteRevision: Int?
    let bounds: CGRect
    let revision: Int
    // List views can reuse the very same AX button for a different row.
    // Keep its named owners as native identities, not just prompt strings.
    private indirect enum Owners {
        case root
        case group(AXUIElement, AX.Node, Owners)

        var path: [Control.Owner] {
            var owners: [Control.Owner] = []
            var current = self
            while case let .group(_, node, parent) = current {
                if node.role != "AXScrollArea", !node.label.isEmpty { owners.append(.init(node.role, node.label)) }
                current = parent
            }
            return owners
        }

        var selectedRow: Bool? {
            guard case let .group(_, node, parent) = self else { return nil }
            return node.role == "AXRow" ? node.selectedRow : parent.selectedRow
        }

        func validate(child: AXUIElement) throws {
            guard case let .group(element, original, parent) = self else { return }
            guard AX.matches(child, orAncestor: element), let now = AX.Node(element),
                  now.role == original.role, now.identifier == original.identifier, now.label == original.label,
                  now.selectedRow == original.selectedRow, !now.hidden, !now.protectedInput,
                  now.role != "AXScrollArea" || now.frame == original.frame else { throw NativeScreen.changed }
            try parent.validate(child: element)
        }
    }
    private struct Handle {
        let ref: AXUIElement
        let identifier: String?
        var owners: Owners
    }
    private var handles = [Handle]()
    private(set) var controls = [Control]()
    private var disabledSettings = [Control]()
    var reviewedInput: EditAnchor?
    var reviewedFile: FinderSelection?
    private let windowDocument: URL?
    private var webArea: AXUIElement?
    private var webDocument: URL?
    private var mirrorsPageTitle = false
    private var resultLinks: [Int: URL] = [:]
    var documentURL: URL? { webDocument ?? windowDocument }
    private(set) var scanComplete = true
    private var menusComplete = false
    private(set) var hasSecrets = false
    var hasWebArea: Bool { webArea != nil }
    private(set) var missingWebHost: WebBridge.Host?
    private(set) var secure = false
    private(set) var detail: ScreenDetail
    private static let timeout: Void = { _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.22) }()
    // AppKit can expose a button's view as AXUnknown with the same label
    // and frame as its AXButton cell. Traverse wrappers, don't target them.
    private static let skippedRoles: Set<String> = [
        "AXUnknown", "AXWindow", "AXApplication", "AXScrollArea", "AXScrollBar", "AXSplitGroup", "AXSplitter",
        "AXTable", "AXToolbar", "AXList", "AXWebArea", "AXOutline", "AXLayoutArea",
        "AXMenuBar", "AXMenu", "AXMenuBarItem"
    ]
    private static let leafRoles: Set<String> = [
        "AXStaticText", "AXTextField", "AXSearchField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXButton", "AXImage", "AXSwitch", "AXSlider", "AXScrollBar", "AXSplitter"
    ]

    init(app: App, revision: Int, detail: ScreenDetail) throws {
        _ = Self.timeout
        self.app = app
        self.revision = revision
        self.detail = detail
        pasteRevision = detail == .paste ? NSPasteboard.general.changeCount : nil
        root = AXUIElementCreateApplication(app.pid)
        // An application-only snapshot carries a process identity, never
        // window, document or control data. Do not send any AX messages.
        window = detail == .application ? nil : try AX.focusedWindow(root, in: app)
        windowDocument = window.flatMap(Self.document)
        let focused = detail == .application ? nil : try AX.focus(root, in: app)
        focus = focused?.element
        title = window.flatMap { AX.attribute($0, kAXTitleAttribute) as? String } ?? ""
        bounds = window.map(AX.frame) ?? .zero
        let focusedNode = focused?.node
        if let focus, let node = focusedNode, !node.protectedInput, node.control(0).editable {
            caret = Insertion.selection(focus)
        } else { caret = nil }
        if let focus, let node = focusedNode {
            secure = node.protectedInput
            if !secure && node.enabled {
                handles.append(Handle(ref: focus, identifier: node.identifier, owners: .root))
                controls.append(node.control(0, isFocus: true))
            }
        }
        if Safety.permissionSettings(app, title) { secure = true }
        guard !secure else { throw Guidance("Finish the secure input or permission request yourself.") }
        // Some browsers publish the URL only on the web area. Resolve
        // the outer page on the focus path, without scanning the page,
        // requesting a web tree or delaying a scroll to open a browser.
        if detail == .navigation, app.isBrowser, windowDocument == nil, let window, let focus {
            webArea = Self.focusedPage(focus, in: window)
            webDocument = webArea.flatMap { Self.address(AX.attribute($0, kAXURLAttribute)) }
        }
        // Explicit menu requests need only the focused app and its menu bar.
        // Never trigger an Electron page walk just to find File → Print.
        if detail == .window || detail == .results, let window {
            scanComplete = try walk(window, menus: false)
            if detail == .results, scanComplete, app.isBrowser, let webArea, !hasSecrets {
                let deadline = ContinuousClock.now + .milliseconds(160)
                for item in controls where item.role == "AXLink" && item.source == .accessibility {
                    try Task.checkCancellation()
                    if let destination = ResultHeadings.destination(of: handles[item.id].ref, in: webArea) {
                        resultLinks[item.id] = destination
                    }
                    // A partial set would silently renumber the results.
                    if ContinuousClock.now >= deadline {
                        resultLinks.removeAll()
                        scanComplete = false
                        break
                    }
                }
            }
            // Chromium can publish only the toolbar while the page tree is
            // still being built. That isn't a complete check for private fields.
            if !hasWebArea {
                missingWebHost = WebBridge.Host(app, electron: WebBridge.isElectron(app))
                if missingWebHost != nil { scanComplete = false }
            }
        } else { scanComplete = false }
        if detail == .menus { try addMenus() }
    }

    static func document(_ window: AXUIElement) -> URL? {
        address(AX.attribute(window, kAXDocumentAttribute))
    }

    private static func focusedPage(_ focus: AXUIElement, in window: AXUIElement) -> AXUIElement? {
        var item = focus, page: AXUIElement?
        let end = ContinuousClock.now + .milliseconds(24)
        for _ in 0..<32 where !Task.isCancelled && ContinuousClock.now < end {
            if CFEqual(item, window) { return page }
            if AX.attribute(item, kAXRoleAttribute) as? String == "AXWebArea" { page = item }
            guard let parent = AX.element(item, kAXParentAttribute) else { return nil }
            item = parent
        }
        return nil
    }

    private static func address(_ value: CFTypeRef?) -> URL? {
        if let url = value as? URL { return url }
        if let text = value as? String { return URL(string: text) }
        return nil
    }

    func addMenus() throws {
        detail = .menus
        if let bar = AX.element(root, kAXMenuBarAttribute) { menusComplete = try walk(bar, menus: true) }
    }

    private func walk(_ start: AXUIElement, menus: Bool) throws -> Bool {
        var complete = true
        // AppKit materializes menu branches lazily. A first traversal can
        // spend over 100 ms on that work alone. Budget for one cold AX
        // round trip plus the actual walk, without slowing live window scans.
        let end = ContinuousClock.now.advanced(by: .milliseconds(menus ? 300 : 160))
        let limit = menus ? 700 : 1800
        var queue = [(start, Owners.root, bounds.isEmpty ? CGRect.infinite : bounds)]
        var cursor = 0
        var seen = Set<AXUIElement>()
        while cursor < queue.count, cursor < limit, ContinuousClock.now < end {
            try Task.checkCancellation()
            let (item, parent, clip) = queue[cursor]
            cursor += 1
            guard seen.insert(item).inserted else { continue }
            guard let node = AX.Node(item) else {
                complete = false
                continue
            }
            if node.hidden { continue }
            if node.secure { hasSecrets = true; continue }
            if !menus, Safety.sensitiveLabel(node.label) { hasSecrets = true }
            if node.role == "AXWebArea", !hasWebArea {
                webArea = item
                webDocument = Self.address(AX.attribute(item, kAXURLAttribute))
                mirrorsPageTitle = !title.isEmpty && title == node.label
            }
            let visible = !node.frame.isEmpty && !clip.intersection(node.frame).isEmpty
            let menuCommand = menus && (node.role == "AXMenuItem" || node.role == "AXMenuBarItem")
            let eligible = menus ? menuCommand : visible && !Self.skippedRoles.contains(node.role)
            if let focused = handles.first, CFEqual(item, focused.ref), controls.first?.focused == true {
                handles[0].owners = parent
                controls[0] = node.control(0, owners: parent.path, inSelectedRow: parent.selectedRow, isFocus: true)
            } else if eligible, !node.enabled, Control.toggleRole(node.role) {
                disabledSettings.append(node.control(-1))
            } else if eligible, node.enabled, !node.label.isEmpty || node.selectedRow || Control.toggleRole(node.role)
                        || app.isChatGPT && ["AXTextArea", "AXEditableText", "AXTextField"].contains(node.role) {
                let control = node.control(handles.count, source: menus ? .menu : .accessibility,
                                           owners: parent.path, inSelectedRow: parent.selectedRow)
                handles.append(Handle(ref: item, identifier: node.identifier, owners: parent))
                controls.append(control)
            }
            if !Self.leafRoles.contains(node.role) && queue.count < limit {
                // A scrolled-out row can overlap a toolbar in window coordinates.
                // Clip targets to every enclosing viewport, but still scan its
                // entire subtree for private fields and incomplete observations.
                let viewport = !menus && node.role == "AXScrollArea"
                let childClip = viewport ? clip.intersection(node.frame) : clip
                let context = viewport || ["AXMenuBarItem", "AXMenuItem", "AXRow", "AXGroup", "AXCell", "AXTabGroup"].contains(node.role)
                    && (node.role == "AXRow" || !node.label.isEmpty || node.identifier != nil) ? Owners.group(item, node, parent) : parent
                let capacity = min(menus ? 80 : 180, limit - queue.count)
                guard let children = AX.children(item, limit: capacity + 1) else {
                    complete = false
                    continue
                }
                if children.count > capacity { complete = false }
                for child in children.prefix(capacity) { queue.append((child, context, childClip)) }
            }
        }
        return complete && cursor == queue.count && queue.count < limit
    }

    func value(windowID: Int?) -> Screen {
        Screen(app: app, window: title, bounds: bounds, revision: revision, windowID: windowID, controls: controls,
               secure: secure, containsSecrets: hasSecrets, scanComplete: scanComplete, disabledSettings: disabledSettings,
               documentURL: documentURL, resultLinks: resultLinks, menusComplete: menusComplete,
               fullScreen: detail == .windowState ? window.flatMap { AX.attribute($0, "AXFullScreen") as? Bool } : nil)
    }

    /// No coordinate-only fallback for a stale native reference.
    func validate(_ control: Control) throws -> AXUIElement {
        guard handles.indices.contains(control.id), controls[control.id] == control else { throw Self.changed }
        let handle = handles[control.id], ref = handle.ref
        if let url = resultLinks[control.id] {
            guard let webArea, ResultHeadings.destination(of: ref, in: webArea) == url else { throw Self.changed }
        }
        guard let current = AX.Node(ref), current.enabled, !current.protectedInput, current.role == control.role,
              current.identifier == handle.identifier,
              current.label == control.label, current.isOn == control.isOn, current.selectedRow == control.selectedRow,
              control.source == .menu || current.frame == control.rect else { throw Self.changed }
        if control.source != .menu, let window, !Self.same(window, AX.element(ref, kAXWindowAttribute)) {
            throw Self.changed
        }
        try handle.owners.validate(child: ref)
        return ref
    }

    static let changed = Guidance("The target changed. Check the window and try again.")

    /// The toolbar button can be unchanged while its selected subject changes.
    /// Check actual AX instances, including newly added selections, not row numbers.
    func validateSelection(message: Proposal? = nil) throws {
        guard detail == .window || scanComplete else { return }
        let current = try NativeScreen(app: app, revision: revision, detail: .window)
        let original = controls.filter(\.selectedRow)
        let selected = current.controls.filter(\.selectedRow)
        guard Self.same(window, current.window), current.title == title, current.documentURL == documentURL,
              original.count == selected.count, !scanComplete || current.scanComplete else { throw Self.changed }
        for (before, after) in zip(original, selected) {
            guard before.label == after.label, before.context == after.context,
                  Self.same(try validate(before), try current.validate(after)) else { throw Self.changed }
        }
        // A new attachment, composer or second Send button can appear while
        // the original controls are still alive. Recheck the whole selection.
        if let message {
            let live = current.value(windowID: message.screen.windowID)
            switch message.action {
            case .type(_, let field?, let replace):
                let composer = try ChatComposer.field(on: live, afterInsertion: replace, byPlaceholder: message.byPlaceholder)
                guard Self.same(try validate(field), try current.validate(composer)) else { throw Self.changed }
            case .sendMessage(let text, let field, let button):
                guard case .sendMessage(_, let composer, let send) = try ChatComposer.send(text, on: live),
                      Self.same(try validate(field), try current.validate(composer)),
                      Self.same(try validate(button), try current.validate(send)) else { throw Self.changed }
            default: throw Self.changed
            }
        }
    }

    func sameDocument(_ live: AXUIElement?) -> Bool {
        Self.same(window, live) &&
            live.flatMap(Self.document) == windowDocument &&
            webArea.flatMap { Self.address(AX.attribute($0, kAXURLAttribute)) } == webDocument
    }

    /// A detached WebKit object isn't a destination. Read the window and
    /// the *new* web area together rather than accepting the first changed
    /// attribute from an in-flight navigation.
    func destination(in live: AXUIElement, focus: AXUIElement?) -> PageTransition.Page? {
        guard let name = AX.attribute(live, kAXTitleAttribute) as? String, !name.isEmpty else { return nil }
        let url = Self.document(live)
        let page = focus.flatMap { Self.focusedPage($0, in: live) }
        if let page, AX.attribute(page, "AXLoaded") as? Bool == false { return nil }
        let next = page.flatMap { Self.address(AX.attribute($0, kAXURLAttribute)) }
        guard !Self.same(window, live) || name != title || url != nil && url != windowDocument ||
              webDocument != nil && next != nil && next != webDocument else { return nil }
        // WebKit can already report the *new* URL and AXLoaded while
        // the containing window still has the previous page's title.
        // Use the relationship we observed, not a browser-specific suffix.
        let heading = mirrorsPageTitle ? page.flatMap { AX.Node($0)?.label } : nil
        return .init(title: name, windowURL: url, pageURL: next, mirroredTitle: heading)
    }

    func validateWindow(requireFocus: Bool = false, continuingGesture: Bool = false) throws {
        try DesktopSafety.checkSession()
        _ = try DesktopSafety.frontApp(expecting: app, inspect: detail != .application)
        if detail == .application { return }
        let fresh = try AX.focusedWindow(root, in: app)
        guard sameDocument(fresh), fresh.map(AX.frame) ?? .zero == bounds,
              (continuingGesture && app.bundle != "com.apple.systempreferences") ||
              (fresh.flatMap { AX.attribute($0, kAXTitleAttribute) as? String } ?? "") == title else { throw Self.changed }
        let current = try AX.focus(root, in: app)
        guard current?.node.protectedInput != true else { throw Self.changed }
        let focused = current?.element
        guard !requireFocus || Self.same(focus, focused) else { throw Self.changed }
        if requireFocus, let caret, let focused {
            guard let after = Insertion.selection(focused), after.location == caret.location, after.length == caret.length
            else { throw Self.changed }
        }
    }

    var captureReady: Bool { window != nil && scanComplete && !hasSecrets && !secure }

    /// A page can reveal an inline private field without changing the title,
    /// focused control, or window. An earlier observation is not permission to
    /// capture the page now.
    func checkedForCapture() throws -> Screen {
        try validateWindow()
        let live = try NativeScreen(app: app, revision: revision, detail: .window)
        guard sameWindow(as: live), captureReady, live.captureReady else {
            throw Guidance("I can’t safely read this window. Try naming a visible control.")
        }
        return live.value(windowID: 0)
    }

    func sameWindow(as other: NativeScreen) -> Bool {
        app == other.app && window != nil && Self.same(window, other.window) &&
            bounds == other.bounds && title == other.title && documentURL == other.documentURL
    }

    static func same(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
        if let a, let b { return CFEqual(a, b) }
        return a == nil && b == nil
    }
}

/// Chromium and Electron construct the web subtree on demand. Change only a
/// flag we found off, only for the active app, and restore it on session end.
final class WebBridge {
    private var changed = [(AXUIElement, String)]()

    enum Host {
        case browser, chromium, electron

        init?(_ app: App, electron: @autoclosure () -> Bool) {
            if app.isBrowser {
                let native = ["com.apple.safari", "org.mozilla.firefox", "app.zen-browser.zen"]
                self = native.contains(app.bundle.lowercased()) ? .browser : .chromium
            } else if electron() { self = .electron }
            else { return nil }
        }
    }

    static func isElectron(_ app: App) -> Bool {
        guard let url = NSRunningApplication(processIdentifier: app.pid)?.bundleURL else { return false }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }

    func requestWebTree(for screen: NativeScreen) throws -> Bool {
        let flag: String
        switch screen.missingWebHost {
        case .chromium: flag = "AXEnhancedUserInterface"
        case .electron: flag = "AXManualAccessibility"
        default: return false
        }
        guard !Task.isCancelled, NSRunningApplication(processIdentifier: screen.app.pid)?.isActive == true,
              !changed.contains(where: { CFEqual($0.0, screen.root) }),
              AX.attribute(screen.root, flag) as? Bool != true,
              try AX.set(screen.root, flag, kCFBooleanTrue, in: screen.app) == .success else { return false }
        changed.append((screen.root, flag))
        return true
    }

    func restore() {
        for (root, flag) in changed {
            AXUIElementSetAttributeValue(root, flag as CFString, kCFBooleanFalse)
        }
        changed.removeAll()
    }
}
