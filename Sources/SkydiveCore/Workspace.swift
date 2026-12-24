import CoreGraphics
import Foundation

/// App identity is the bundle ID, not the name printed in the menu bar.
package struct App: Sendable, Equatable {
    package let name: String
    package let bundle: String
    package let pid: Int32

    package init(_ name: String, bundle: String, pid: Int32 = 0) {
        self.name = name
        self.bundle = bundle
        self.pid = pid
    }

    /// An app resolved before launch may not have a process yet.
    package func matches(_ live: App) -> Bool {
        bundle == live.bundle && (pid == 0 || pid == live.pid)
    }

    /// Only aliases supplied by the product are equivalent. In particular,
    /// never guess the intended application from a similar-sounding name.
    package static func nameKey(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    package static func lookupKey(_ requested: String) -> String {
        let name = nameKey(requested)
        return switch name {
        case "chrome", "google chrome", "browser", "web browser": "ardia"
        case "settings", "system preferences": "system settings"
        case "text edit": "textedit"
        case "chat gpt", "chat g p t", "chatgpt app", "chat gpt app", "chat g p t app": "chatgpt"
        case "apple maps": "maps"
        case "apple notes": "notes"
        case "apple mail": "mail"
        case "edge": "microsoft edge"
        case "brave": "brave browser"
        default: name
        }
    }

    // Command-N in a mail client usually focuses a recipient, not a body.
    // Recognize names when checking a plan; verify actual identity at runtime.
    private static let editors = [
        "notes": "com.apple.notes", "textedit": "com.apple.textedit", "pages": "com.apple.iwork.pages",
        "word": "com.microsoft.word", "microsoft word": "com.microsoft.word"
    ]
    static func editor(named name: String) -> Bool { editors[lookupKey(name)] != nil }
    var isEditor: Bool { Self.editors.values.contains(bundle.lowercased()) }
}

package struct Control: Equatable, Sendable, Identifiable {
    package enum Source: String, Sendable { case accessibility, menu, ocr, vision }
    package struct Owner: Hashable, Sendable {
        package let role: String
        package let label: String
        package init(_ role: String, _ label: String) { self.role = role; self.label = label }
    }
    package let id: Int
    package let role: String
    package let label: String
    package let identifier: String?
    package let rect: CGRect
    package let source: Source
    package let isOn: Bool?
    package let selectedRow: Bool
    /// nil for a global control, otherwise selection of its containing AX row.
    package let inSelectedRow: Bool?
    package let focused: Bool
    package let context: String
    /// Named native ancestors, nearest first. A generic inner group cannot
    /// hide which row owns a repeated action or which menu it belongs to.
    package let owners: [Owner]

    package init(_ id: Int, role: String, label: String, rect: CGRect = .zero,
                 source: Source = .accessibility, isOn: Bool? = nil, focused: Bool = false, context: String = "",
                 selectedRow: Bool = false, inSelectedRow: Bool? = nil, owners: [Owner] = [], identifier: String? = nil) {
        self.id = id
        self.role = role
        self.label = label
        self.identifier = identifier
        self.rect = rect
        self.source = source
        self.isOn = isOn
        self.selectedRow = selectedRow
        self.inSelectedRow = inSelectedRow
        self.focused = focused
        self.owners = owners
        self.context = owners.first(where: { $0.role == "AXRow" && !$0.label.isEmpty })?.label
            ?? owners.first?.label ?? context
    }

    package var editable: Bool {
        ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXEditableText"].contains(role)
    }

    package static func toggleRole(_ role: String) -> Bool {
        ["AXCheckBox", "AXRadioButton", "AXSwitch"].contains(role)
    }

    package var isSearchField: Bool {
        role == "AXSearchField" || (["AXTextField", "AXComboBox"].contains(role)
            && label.words.split(separator: " ").contains("search"))
    }

    /// A newly focused form field isn't evidence that Cmd-L, Cmd-F or
    /// Cmd-N reached its intended destination.
    package func acceptsInput(after key: Shortcut) -> Bool {
        if key == .new { return ["AXTextArea", "AXEditableText"].contains(role) }
        guard ["AXTextField", "AXSearchField", "AXComboBox"].contains(role) else { return false }
        let name = label.words
        let words = Set(name.split(separator: " "))
        let address = ["address", "location", "url", "omnibox"].contains(name)
            || name.contains("address bar") || name.contains("address and search")
            || name.contains("search or enter") || words.contains("url") && words.contains("search")
        if key == .address { return address }
        return key == .find && !address && (isSearchField || words.contains("find"))
    }

    package var isVisual: Bool { source == .ocr || source == .vision }

    package var title: String {
        if !label.isEmpty { return label }
        if editable { return "Text field" }
        return String(role.dropFirst(role.hasPrefix("AX") ? 2 : 0))
    }

    /// Retain the selected row in confirmations after the numbered badges
    /// disappear. “Click More” alone doesn't identify which choice won.
    package var locatedTitle: String {
        context.isEmpty || context == title ? title : "\(title) (\(context))"
    }
}

/// One immutable observation. IDs are scoped to this observation, never reused
/// to address a later version of a window.
package struct Screen: Sendable {
    package let app: App
    package let window: String
    package let bounds: CGRect
    package let revision: Int
    package let windowID: Int?
    package let documentURL: URL?
    /// Verified native result headings, keyed only within this observation.
    package let resultLinks: [Int: URL]
    package let controls: [Control]
    let disabledSettings: [Control]
    package let secure: Bool
    package let containsSecrets: Bool
    package let scanComplete: Bool
    package let menusComplete: Bool
    package let fullScreen: Bool?

    package init(app: App, window: String = "", bounds: CGRect = .zero, revision: Int = 0,
                 windowID: Int? = nil, controls: [Control] = [], secure: Bool = false, containsSecrets: Bool = false,
                 scanComplete: Bool = true, disabledSettings: [Control] = [], documentURL: URL? = nil,
                 resultLinks: [Int: URL] = [:], menusComplete: Bool = true, fullScreen: Bool? = nil) {
        self.app = app
        self.window = window
        self.bounds = bounds
        self.revision = revision
        self.windowID = windowID
        self.documentURL = documentURL
        self.resultLinks = resultLinks
        self.controls = controls
        self.disabledSettings = disabledSettings
        self.secure = secure
        self.containsSecrets = containsSecrets
        self.scanComplete = scanComplete
        self.menusComplete = menusComplete
        self.fullScreen = fullScreen
    }

    package var focused: Control? { controls.first(where: \.focused) }

    /// A disabled switch is still visible evidence, but never a target.
    var readableSettings: [Control] { controls.filter { Control.toggleRole($0.role) } + disabledSettings }

    var selectedRow: Control? {
        let rows = controls.filter(\.selectedRow)
        return rows.count == 1 && !rows[0].label.isEmpty && scanComplete ? rows[0] : nil
    }

    func matchesWindow(of other: Screen) -> Bool {
        app == other.app && windowID == other.windowID && window == other.window && bounds == other.bounds &&
            documentURL == other.documentURL
    }
}

package enum Direction: String, Codable, Sendable, CaseIterable {
    case up, down, left, right, top, bottom
    case pageUp = "up one screen", pageDown = "down one screen"

    package var increases: Bool { self == .down || self == .pageDown || self == .right || self == .bottom }
    package var viewports: Double { self == .pageUp || self == .pageDown ? 1 : 0.5 }
}
package enum Click: String, Sendable { case single = "Click", double = "Double-click", right = "Right-click" }

/// Fixed local destinations. No path from a voice, text or model response
/// can be handed to a file opener.
package enum FinderFolder: String, Codable, CaseIterable, Sendable {
    case downloads = "Downloads", documents = "Documents", desktop = "Desktop"
    case applications = "Applications", utilities = "Utilities", home = "Home"
}

package enum Action: Sendable, Equatable {
    case launch(App)
    case folder(FinderFolder)
    case visit(URL, App)
    case click(Control, Click)
    case type(String, Control?, replaceExisting: Bool = false)
    case sendMessage(String, field: Control, button: Control)
    case key(Shortcut)
    case scroll(Direction, Control?)
    case drag(Control, Control)

    package var isMessageSubmission: Bool {
        if case .sendMessage = self { return true }
        return false
    }

    package var target: Control? {
        switch self {
        case .click(let c, _), .drag(let c, _): c
        case .sendMessage(_, _, let c): c
        case .type(_, let c, _), .scroll(_, let c): c
        default: nil
        }
    }

    package var targets: [Control] {
        if case .drag(let source, let destination) = self { return [source, destination] }
        return target.map { [$0] } ?? []
    }

    package var destination: App? {
        switch self {
        case .launch(let app), .visit(_, let app): app
        case .folder: App("Finder", bundle: "com.apple.finder")
        default: nil
        }
    }

    var receipt: String {
        switch self {
        case .launch(let app): "Opened \(app.name)"
        case .folder(let location): "Opened \(location.rawValue) in Finder"
        case .visit(let url, _): "Opened \(url.host ?? "web address")"
        case .click(let control, _): "Clicked “\(control.locatedTitle)”"
        case .type(_, let field, _): field.map { "Typed in \($0.locatedTitle)" } ?? "Text inserted"
        case .sendMessage: "Submitted to ChatGPT"
        case .key(.bookmark): "Opened bookmark controls. Check the browser to finish."
        case .key(let key): "Performed \(key.title)"
        case .scroll(.top, _): "Scrolled to the top"
        case .scroll(.bottom, _): "Scrolled to the bottom"
        case .scroll(let direction, _): "Scrolled \(direction.rawValue)"
        case .drag(_, let destination): "Dragged to \(destination.locatedTitle)"
        }
    }

    package var description: String {
        switch self {
        case .launch(let app): "Open \(app.name)"
        case .folder(let location): "Open the \(location.rawValue) folder"
        case .visit(let url, _): "Open \(url.absoluteString)"
        case .click(let target, _) where target.source == .menu && !target.context.isEmpty:
            "Choose \(target.context) → \(target.title)"
        case .click(let target, let kind): "\(kind.rawValue) \(target.locatedTitle)"
        case .type(let text, let field, let replace):
            (replace ? "Replace text with " : "Type ") + "“\(text)”" + (field.map { " in \($0.locatedTitle)" } ?? "")
        case .sendMessage(let text, _, _): "Send “\(text)” to ChatGPT"
        case .key(let shortcut): shortcut.title
        case .scroll(let direction, _): "Scroll \(direction.rawValue)"
        case .drag(let source, let destination): "Drag \(source.locatedTitle) to \(destination.locatedTitle)"
        }
    }
}

package struct Proposal: Sendable {
    enum Evidence: Sendable {
        case native
        case composer(replacing: String?, byPlaceholder: Bool = false)
        case intent(ControlIntent)
        case suggestion(String)
        case navigation
    }

    package let action: Action
    package let screen: Screen
    /// A model or a visual target needs one-off review even in an allowed app.
    package let needsReview: Bool
    let evidence: Evidence

    init(_ action: Action, on screen: Screen, needsReview: Bool, evidence: Evidence) {
        self.action = action
        self.screen = screen
        self.needsReview = needsReview
        self.evidence = evidence
    }

    package init(_ action: Action, on screen: Screen, needsReview: Bool = false) {
        self.init(action, on: screen, needsReview: needsReview, evidence: .native)
    }

    package var app: App { action.destination ?? screen.app }

    package var isMessageDraft: Bool {
        if case .composer = evidence { return true }
        return false
    }

    package var priorMessage: String? {
        if case .composer(let text, _) = evidence { return text }
        return nil
    }

    package var byPlaceholder: Bool {
        if case .composer(_, let verified) = evidence { return verified }
        return false
    }

    package var checksSelection: Bool {
        guard case .click(let control, _) = action, !control.isVisual else { return false }
        if case .intent = evidence { return true }
        return Safety.requiresEvidence(control.label)
    }
}

package enum ScreenDetail: Sendable, Equatable {
    case application, focus, navigation, paste, window, menus, results, windowState
}
package enum CursorSpeed: String, CaseIterable, Sendable {
    case instant = "Instant", smooth = "Smooth", deliberate = "Deliberate"
}
package enum ResultState: Sendable, Equatable {
    case verified
    /// Bind the following step to the actual post-action window, even if two
    /// windows share a title or the same application is running twice.
    case verifiedIn(App, windowID: Int)
    /// The destination observed after navigation, never the old page's URL.
    case navigated(WindowProof)
    /// A verified position, not a dispatch. A relative motion didn't occur.
    case atScrollEdge(App, windowID: Int)
    /// A real input was posted but the target app didn't expose a verifiable change.
    case unverified(String)
}

package struct Guidance: LocalizedError, Equatable, Sendable, CustomStringConvertible {
    package let message: String
    package let permission: String?
    let unmatchedName: Bool
    /// Only the native permission check can supply a target. Never derive
    /// one from an error string, screenshot, model reply or command text.
    package let controlTarget: App?

    package init(_ message: String, permission: String? = nil, unmatchedName: Bool = false) {
        self.message = message
        self.permission = permission
        self.unmatchedName = unmatchedName
        controlTarget = nil
    }

    package init(control app: App) {
        unmatchedName = false
        message = "Skydive can’t control \(app.name) yet."
        permission = "App Control"
        controlTarget = App(app.name, bundle: app.bundle)
    }

    init(_ error: Error) { self = error as? Guidance ?? Guidance(error.localizedDescription) }
    package var errorDescription: String? { message }
    package var description: String { message }
}

/// Native APIs and a deterministic, in-memory fixture implement the same boundary.
package protocol Workspace: Sendable {
    func resolve(_ name: String) async throws -> App?
    func resolveCurrent(_ names: [String]) async throws -> [App?]
    /// A launch alone doesn't require reading the destination. Further
    /// operations do, so check that scope before changing the source.
    func requireControl(of app: App) async throws
    func observe(_ detail: ScreenDetail, expecting: App?) async throws -> Screen
    /// Extend this exact window observation, never a different or newer one.
    func includingMenus(_ screen: Screen) async throws -> Screen
    func verifyPlaceholder(_ field: Control, on screen: Screen) async throws
    /// Bind only the resolved edit destination, never the contents of every
    /// text field in a window. Non-native workspaces need no AX snapshot.
    func bindInput(_ proposal: Proposal, requestID: UUID) async throws
    func perform(_ permit: Permit, speed: CursorSpeed) async throws -> ResultState
    func visualTarget(named: String, on: Screen) async throws -> Control?
    func answer(_ question: String, on: Screen) async throws -> String
}

extension Workspace {
    package func resolveCurrent(_ names: [String]) async throws -> [App?] {
        var result = [App?]()
        for name in names { result.append(try await resolve(name)) }
        return result
    }
    package func requireControl(of app: App) async throws {}
    package func verifyPlaceholder(_ field: Control, on screen: Screen) async throws { throw ChatComposer.missing }
    package func bindInput(_ proposal: Proposal, requestID: UUID) async throws {}
    package func includingMenus(_ screen: Screen) async throws -> Screen { try await observe(.menus, expecting: screen.app) }
}

package struct Selection: Sendable {
    package let index: Int?
    package let confidence: Double
    package init(index: Int?, confidence: Double) {
        self.index = index
        self.confidence = confidence
    }
}

package protocol Reasoning: Sendable {
    func select(_ task: String, in app: String, among: [Control]) async throws -> Selection
    func classify(_ task: String, in app: String) async throws -> Workflow?
}
