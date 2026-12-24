import AppKit
import ApplicationServices
import SkydiveCore

/// Keep blocking AX IPC off both the main actor and Swift's cooperative pool.
/// No state outlives a session except the installed-app index and timed model cache.
package actor Desktop: Workspace {
    private let queue = DispatchSerialQueue(label: "Skydive.Desktop", qos: .userInitiated)
    package nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let apps = ApplicationIndex()
    private let intelligence: LocalIntelligence
    private let fence: InputFence
    private let accepts: @Sendable (App) -> Bool
    private let web = WebBridge()
    private var revision = 0
    private var lastWindow: AXUIElement?
    private var windowID = 0
    private var snapshot: NativeScreen?
    private var stamp: VisualStamp?
    private var copied: ClipboardToken?
    private var edit: (request: UUID, target: EditAnchor)?
    private struct Observation {
        let feed: LiveWindow
        let origin: NativeScreen
        var context = LiveContext()
        var latest: (image: WindowImage, sequence: UInt64, received: ContinuousClock.Instant)?
    }
    private var observation: Observation?
    private var pausedFeed: LiveWindow?
    var waitingForWindow: Bool { pausedFeed != nil }

    // Some apps don't emit layout notifications. A new utterance is also
    // a reason to check again, never authorization to reuse an old frame.
    package func recheckWindow() { pausedFeed?.close(retarget: true) }

    /// A dropped or superseded sample invalidates the previous frame even
    /// while its replacement is still being checked on the AX queue.
    var liveFrameTime: ContinuousClock.Instant? {
        guard let observation, let latest = observation.latest, observation.feed.current(latest.sequence) else { return nil }
        return latest.received
    }

    package init(intelligence: LocalIntelligence, fence: InputFence, accepts: @escaping @Sendable (App) -> Bool = { _ in true }) {
        self.accepts = accepts
        self.intelligence = intelligence
        self.fence = fence
    }

    package func clear(keepingWindow: Bool = false, keepingDraft: Bool = false) {
        guard !Task.isCancelled else { return }
        revision &+= 1
        snapshot = nil
        stamp = nil
        if !keepingWindow && !keepingDraft { lastWindow = nil }
        copied = nil
        if !keepingDraft {
            edit = nil
            web.restore()
        }
    }

    private func identify(_ window: AXUIElement?) -> Int {
        if !NativeScreen.same(lastWindow, window) {
            lastWindow = window
            windowID &+= 1
        }
        return windowID
    }

    package func resolve(_ name: String) async throws -> App? {
        try await apps.resolve(name)
    }
    package func resolveCurrent(_ names: [String]) async throws -> [App?] { try await apps.resolveCurrent(names) }
    package func applicationChoices() async -> [App] { await apps.choices() }

    /// This task is owned by the visible microphone. It has no input permit,
    /// never requests permission, and never changes the action's AX snapshot.
    package func watchWindow() async {
        do {
            var target: App?
            var recovery = LiveWindow.Recovery()
            while !Task.isCancelled, Access.screen.granted {
                try DesktopSafety.checkSession()
                let app = try DesktopSafety.frontApp(expecting: target, accepts: accepts)
                target = app
                let end: LiveWindow.End
                do { end = try await followFrontWindow(in: app) }
                catch let error as Guidance where error == NativeScreen.changed { end = .unsettled }
                guard end != .stopped else { return }
                if let delay = recovery.delay(after: end) {
                    try await Task.sleep(for: delay)
                } else {
                    guard try await waitForWindow(in: app) == .changed else { return }
                    recovery = LiveWindow.Recovery()
                }
            }
        } catch {
            // A closed or inaccessible window ends the stream. An explicit
            // visual question can still request a separately verified still.
        }
    }

    private func waitForWindow(in app: App) async throws -> LiveWindow.End {
        try DesktopSafety.checkSession()
        _ = try DesktopSafety.frontApp(expecting: app, accepts: accepts)
        let feed = LiveWindow()
        guard let observer = feed.observe(app) else { return .stopped }
        pausedFeed = feed
        defer {
            feed.close()
            feed.stopObserving(observer)
            if pausedFeed === feed { pausedFeed = nil }
        }
        return await feed.waitForChange() ? .changed : .stopped
    }

    private func followFrontWindow(in app: App) async throws -> LiveWindow.End {
        let origin: NativeScreen
        do { origin = try NativeScreen(app: app, revision: 0, detail: .window) }
        catch let error as Guidance where error.permission == nil { return try await waitForWindow(in: app) }
        guard origin.captureReady else { return try await waitForWindow(in: app) }
        let screen = origin.value(windowID: nil)
        let feed = LiveWindow()
        let observer = feed.observe(app, window: origin.window)
        defer {
            feed.close()
            feed.stopObserving(observer)
            if observation?.feed === feed { observation = nil }
        }
        try origin.validateWindow()
        observation?.feed.close()
        observation = Observation(feed: feed, origin: origin)
        observation?.context.observe(screen)
        try await withTaskCancellationHandler {
            try await feed.run(screen) { image, frame in
                try await self.accept(image, frame: frame, from: feed)
            }
        } onCancel: { feed.close() }
        guard feed.retarget else { return .stopped }
        return observation?.latest == nil ? .unsettled : .changed
    }

    private func accept(_ image: WindowImage, frame: LiveWindow.Frame, from feed: LiveWindow) throws {
        try Task.checkCancellation()
        guard let origin = observation?.origin, observation?.feed === feed, Access.screen.granted else {
            throw NativeScreen.changed
        }
        guard feed.current(frame.sequence) else { return }
        let checked: Screen
        do { checked = try origin.checkedForCapture() }
        catch let error as Guidance where error.permission == nil {
            // Retire all pixels now. The next pass must reauthorize the app
            // and scan a new window before it can create a new capture.
            feed.close(retarget: true)
            return
        }
        guard feed.current(frame.sequence), !Task.isCancelled else { return }
        observation?.context.observe(checked)
        observation?.latest = (image, frame.sequence, frame.received)
    }

    package func requireControl(of app: App) async throws {
        guard accepts(app) else { throw Guidance("This application is outside the permitted scope.") }
        try DesktopSafety.checkSession()
        try DesktopSafety.requireControl(of: app)
    }

    package func observe(_ detail: ScreenDetail, expecting expected: App? = nil) async throws -> Screen {
        try DesktopSafety.checkSession()
        let app = try DesktopSafety.frontApp(expecting: expected, inspect: detail != .application, accepts: accepts)
        revision &+= 1
        stamp = nil
        let index = revision
        var current = try NativeScreen(app: app, revision: index, detail: detail)
        if detail == .window || detail == .results, try web.requestWebTree(for: current) {
            for ms in [60, 165, 340, 590, 850] {
                try await Task.sleep(for: .milliseconds(ms))
                guard revision == index else { throw NativeScreen.changed }
                _ = try DesktopSafety.frontApp(expecting: app)
                current = try NativeScreen(app: app, revision: index, detail: detail)
                if current.hasWebArea { break }
            }
        }
        try Task.checkCancellation()
        snapshot = current
        return current.value(windowID: detail == .application ? nil : identify(current.window))
    }

    package func includingMenus(_ screen: Screen) async throws -> Screen {
        try Task.checkCancellation()
        let observation = try current(screen)
        try observation.validateWindow()
        if observation.detail != .menus { try observation.addMenus() }
        return observation.value(windowID: identify(observation.window))
    }

    private func current(_ screen: Screen, for action: Action? = nil) throws -> NativeScreen {
        guard let snapshot, snapshot.app == screen.app, snapshot.revision == screen.revision,
              snapshot.revision == revision else { throw NativeScreen.changed }
        if snapshot.detail == .application {
            guard case .launch = action else { throw NativeScreen.changed }
        }
        return snapshot
    }

    package func verifyPlaceholder(_ field: Control, on screen: Screen) async throws {
        let native = try current(screen)
        guard field == (try ChatComposer.unnamedEditor(on: screen)),
              TextBuffer.read(try native.validate(field))?.value.isEmpty == true else {
            throw Guidance("I couldn’t verify an empty message box. I left it unchanged.")
        }
        let crop = try await capture(native, fresh: true).crop(to: field.rect)
        try await intelligence.verifyChatPlaceholder(in: crop)
        try current(screen).validateWindow()
        _ = try native.validate(field)
        stamp = try crop.fingerprint()
    }

    package func visualTarget(named target: String, on screen: Screen) async throws -> Control? {
        let image = try await capture(current(screen))
        guard let control = try await intelligence.locate(target, in: image) else { return nil }
        try current(screen).validateWindow()
        stamp = try image.fingerprint()
        return control
    }

    package func answer(_ question: String, on screen: Screen) async throws -> String {
        let native = try current(screen)
        try native.validateWindow()
        if let value = screen.nativeValue(for: question) { return value }
        let image = screen.scanComplete && Access.screen.granted ? try await capture(native).encoded : nil
        try current(screen).validateWindow()
        var changes: [String] = []
        if let observation, liveFrameTime != nil, native.sameWindow(as: observation.origin) {
            changes = observation.context.recent(on: screen)
        }
        let answer = try await intelligence.answer(question, image: image, screen: screen, changes: changes)
        try current(screen).validateWindow()
        return answer
    }

    private func capture(_ screen: NativeScreen, fresh: Bool = false) async throws -> WindowImage {
        guard Access.screen.granted else { throw Guidance("Allow Screen Recording to find visual controls.", permission: Access.screen.name) }
        let authorized = try screen.checkedForCapture()
        if !fresh, let observation, let image = observation.latest?.image, screen.sameWindow(as: observation.origin),
           let received = liveFrameTime, received.duration(to: .now) < .milliseconds(550) { return image }
        let image = try await WindowImage.capture(authorized)
        _ = try screen.checkedForCapture()
        return image
    }

    package func bindInput(_ proposal: Proposal, requestID: UUID) async throws {
        let screen = try current(proposal.screen)
        let field: AXUIElement
        switch proposal.action {
        case .type(_, let control?, _):
            if let prior = proposal.priorMessage {
                guard let edit, edit.request == requestID else { throw Self.draftChanged }
                try edit.target.validateMessage(on: screen, control: control, text: prior)
                screen.reviewedInput = edit.target
                return
            }
            field = try screen.validate(control)
        case .sendMessage(let text, let control, let button):
            guard let edit, edit.request == requestID, try Self.canPress(screen.validate(button), in: screen.app) else {
                throw Self.draftChanged
            }
            try edit.target.validateMessage(on: screen, control: control, text: text)
            screen.reviewedInput = edit.target
            return
        case .key(.duplicate):
            guard let item = FinderSelection.capture(screen) else {
                throw Guidance("Select one file in a Finder window. I couldn’t verify a single selection.")
            }
            screen.reviewedFile = item
            return
        case .key(let key) where [.copy, .cut, .paste, .delete, .selectAll, .undo, .redo, .space, .enter,
                                  .lineStart, .lineEnd, .selectToLineEnd, .documentStart, .documentEnd].contains(key):
            guard let focus = screen.focus, proposal.screen.focused?.editable == true else { return }
            field = focus
        default: return
        }
        guard let text = TextBuffer.read(field) else {
            throw Guidance("I can’t verify this field’s text. Finish the edit yourself.")
        }
        if proposal.isMessageDraft, !text.value.isEmpty {
            throw Guidance("There’s already a draft in ChatGPT. I left it unchanged.")
        }
        screen.reviewedInput = EditAnchor(field: field, window: screen.window, version: text.version)
    }

    static let draftChanged = Guidance("I couldn’t verify the same ChatGPT draft. I didn’t press Send.")

    package func perform(_ permit: Permit, speed: CursorSpeed) async throws -> ResultState {
        let proposal = permit.proposal
        let screen = try current(proposal.screen, for: proposal.action)
        let input = try Input(screen: screen, fence: fence)
        let previous = edit?.request == permit.requestID ? edit?.target : nil
        if previous == nil {
            if case .sendMessage = proposal.action { throw Self.draftChanged }
            if proposal.priorMessage != nil { throw Self.draftChanged }
        }
        if let previous {
            switch proposal.action {
            case .type, .key: try previous.validate(screen)
            default: break
            }
        }
        edit = nil
        // A completed scroll can keep the same window, title and URL.
        // An immediate read must capture afresh unless a newer sample arrived.
        defer {
            observation?.feed.didAct()
            observation?.latest = nil
        }
        let outcome = try await dispatch(permit, on: screen, speed: speed, input: input, requestedPage: previous?.requestedPage)
        try input.checkFence()
        guard case .verified = outcome else { return outcome }
        try Task.checkCancellation()
        // NSWorkspace already established the exact active process. A
        // standalone launch mustn't request access to its windows.
        if permit.launchOnly { return .verified }
        let live = try DesktopSafety.frontApp(expecting: proposal.app, accepts: accepts)
        let root = live.pid == screen.app.pid ? screen.root : AXUIElementCreateApplication(live.pid)
        return .verifiedIn(live, windowID: identify(try AX.focusedWindow(root, in: live)))
    }

    private func dispatch(_ permit: Permit, on screen: NativeScreen, speed: CursorSpeed, input: Input,
                          requestedPage: URL?) async throws -> ResultState {
        let proposal = permit.proposal
        // Consume the observation exactly once, including a failed validation.
        let reviewed = stamp
        snapshot = nil
        stamp = nil
        try input.checkFence()
        if let app = proposal.action.destination {
            guard accepts(app) else { throw NativeScreen.changed }
            if permit.launchOnly { try Safety.checkApp(app) }
            else { try DesktopSafety.requireControl(of: app) }
            return try await launch(app, action: proposal.action, input: input)
        }
        let target = proposal.action.target
        if case .click(let control, _) = proposal.action, speed != .instant && !control.rect.isEmpty {
            try await Task.sleep(for: speed == .smooth ? .milliseconds(70) : .milliseconds(320))
        }
        if case .type = proposal.action { try input.check(requireFocus: true) }
        else { try input.check(requireFocus: target == nil) }
        try screen.reviewedInput?.validate(screen, requireFocus: target == nil)
        var ref: AXUIElement?
        if let target {
            if target.isVisual {
                let live = try await capture(screen, fresh: true)
                guard let reviewed, try live.fingerprint() == reviewed else { throw NativeScreen.changed }
            } else {
                ref = try screen.validate(target)
            }
        }
        try input.checkFence()
        switch proposal.action {
        case .launch, .visit, .folder: throw NativeScreen.changed
        case .sendMessage(let text, let field, let button):
            guard let ref, let anchor = screen.reviewedInput, try Self.canPress(ref, in: screen.app) else {
                throw Self.draftChanged
            }
            let watch = ChangeWatch(screen, action: proposal.action, target: ref)
            try screen.validateSelection(message: proposal)
            try input.requireHit(button.rect.center, ref: ref)
            try input.check(requireFocus: true)
            _ = try screen.validate(button)
            try anchor.validateMessage(on: screen, control: field, text: text)
            try input.checkFence()
            // One AX press only. A timeout is not evidence that nothing
            // happened; never retry, inject Return or click by coordinates.
            let status = try AX.checked(AXUIElementPerformAction(ref, kAXPressAction as CFString), in: screen.app)
            guard status == .success || status == .cannotComplete else { throw Input.unavailable }
            return try watch.verify(input: input, windowID: identify)
        case .drag(let from, let to):
            let watch = ChangeWatch(screen, action: proposal.action, target: ref)
            try await input.drag(from: from, to: to, speed: speed)
            return try watch.verify(input: input, windowID: identify)
        case .click(let control, let kind):
            if proposal.checksSelection { try screen.validateSelection() }
            let watch = ChangeWatch(screen, action: proposal.action, target: ref, writesNext: permit.writesNext)
            if kind == .single, let ref, try Self.canPress(ref, in: screen.app) {
                try input.check()
                _ = try screen.validate(control)
                if control.source != .menu { try input.requireHit(control.rect.center, ref: ref) }
                try input.checkFence()
                let status = try AX.checked(AXUIElementPerformAction(ref, kAXPressAction as CFString), in: screen.app)
                // A timeout may mean a dialog opened. Never click a second time.
                guard status == .success || status == .cannotComplete else { throw Input.unavailable }
            } else {
                guard control.source != .menu else { throw Input.unavailable }
                try input.click(kind, at: control.rect.center, ref: ref)
            }
            let result = try watch.verify(input: input, windowID: identify)
            edit = watch.nextEdit.map { (permit.requestID, $0) }
            return result
        case .key(let key):
            let watch = ChangeWatch(screen, action: proposal.action, target: nil, writesNext: permit.writesNext)
            try input.press(key) {
                if key == .paste { try watch.preparePaste(copied, request: permit.requestID) }
                return try watch.willPress(key)
            }
            if key == .enter, let requestedPage, let browser = NSRunningApplication(processIdentifier: screen.app.pid) {
                return try await verifyDestination(browser, app: screen.app, resource: requestedPage,
                                                   action: .visit(requestedPage, screen.app), input: input)
            }
            let result = try watch.verify(input: input, windowID: identify)
            edit = watch.nextEdit.map { (permit.requestID, $0) }
            if case .verifiedIn = result, let count = watch.copiedRevision {
                copied = ClipboardToken(request: permit.requestID, revision: count, selected: watch.copiedText)
            }
            return result
        case .type(let text, let control, let replace):
            guard let control, let field = ref, !AX.isSecure(field) else { throw NativeScreen.changed }
            if proposal.isMessageDraft {
                if proposal.byPlaceholder {
                    let crop = try await capture(screen, fresh: true).crop(to: control.rect)
                    guard let reviewed, try crop.fingerprint() == reviewed else { throw NativeScreen.changed }
                    try input.check(requireFocus: true)
                }
                try screen.validateSelection(message: proposal)
                if let prior = proposal.priorMessage {
                    guard let anchor = screen.reviewedInput else { throw Self.draftChanged }
                    try anchor.validateMessage(on: screen, control: control, text: prior)
                }
            }
            try await input.prepareText(field, replace: replace)
            let watch = ChangeWatch(screen, action: proposal.action, target: field)
            func checkSelection() throws {
                try input.check(requireFocus: !replace && NativeScreen.same(field, screen.focus))
                _ = try screen.validate(control)
                try watch.validateInsertion()
                try input.checkFence()
            }
            // WebKit can report writable AXSelectedText and return success
            // without applying the edit. Choose one route before dispatch;
            // never retry an unverified insertion or type a submit key.
            let multiline = text.contains(where: \.isNewline)
            if multiline || AX.insideWebPage(field) != true,
               try AX.settable(field, kAXSelectedTextAttribute, in: screen.app) {
                try checkSelection()
                let status = try AX.set(field, kAXSelectedTextAttribute, text as CFString, in: screen.app)
                guard status == .success || status == .cannotComplete else { throw Input.unavailable }
            } else {
                if multiline {
                    throw Guidance("This field can’t safely insert multiple lines. Use a single line.")
                }
                try input.type(text, into: field, beforePosting: checkSelection) { prefix in
                    try watch.verifyPrefix(prefix, input: input)
                }
            }
            let result = try watch.verify(input: input, windowID: identify)
            edit = watch.nextEdit.map { (permit.requestID, $0) }
            return result
        case .scroll(let direction, _):
            let point = target?.rect.center ?? screen.bounds.center
            let hit = try input.requireHit(point, ref: ref)
            let horizontal = direction == .left || direction == .right
            guard let (area, scrollBar) = Self.scrollArea(for: hit, horizontal: horizontal),
                  let position = AX.attribute(scrollBar, kAXValueAttribute) as? Double, (0...1).contains(position) else {
                throw Guidance("I couldn’t find a scroll bar in this part of the window.")
            }
            let watch = ChangeWatch(screen, action: proposal.action, target: scrollBar)
            func length(_ ref: AXUIElement) -> CGFloat {
                let size = AX.read(AX.attribute(ref, kAXSizeAttribute), as: .cgSize, fallback: CGSize.zero)
                return horizontal ? size.width : size.height
            }
            let viewport = length(area)
            var contents: CFArray?
            let status = AXUIElementCopyAttributeValues(area, kAXContentsAttribute as CFString, 0, 2, &contents)
            let extent: Double
            if status == .success, let items = contents as? [AXUIElement], items.count == 1 { extent = length(items[0]) }
            else { extent = 0 }
            if let target = Self.scrollPosition(direction, from: position, viewport: viewport, extent: extent) {
                if try target == position || AX.settable(scrollBar, kAXValueAttribute, in: screen.app) {
                    try input.check()
                    try input.requireHit(point, ref: hit)
                    guard AX.attribute(scrollBar, kAXValueAttribute) as? Double == position else { throw NativeScreen.changed }
                    try input.checkFence()
                    if target == position { return .atScrollEdge(screen.app, windowID: identify(screen.window)) }
                    guard try AX.set(scrollBar, kAXValueAttribute, target as NSNumber, in: screen.app) == .success
                    else { throw Input.unavailable }
                    return try watch.verify(input: input, windowID: identify)
                }
            }
            if direction == .top || direction == .bottom {
                throw Guidance("This app doesn’t expose the end of its scroll area.")
            }
            guard let points = Int32(exactly: (viewport * direction.viewports).rounded()), points > 0 else { throw NativeScreen.changed }
            try input.scroll(direction, points: Int64(points), at: point, over: hit)
            return try watch.verify(input: input, windowID: identify)
        }
    }

    private static func canPress(_ ref: AXUIElement, in app: App) throws -> Bool {
        var actions: CFArray?
        return try AX.checked(AXUIElementCopyActionNames(ref, &actions), in: app) == .success
            && (actions as? [String])?.contains(kAXPressAction) == true
    }

    /// AX scroll values are fractions of the *entire scroll range*. Compute
    /// the requested viewport step so a longer document doesn't skip more content.
    /// Virtualized views can omit the range; use a measured wheel event then.
    static func scrollPosition(_ direction: Direction, from position: Double, viewport: Double, extent: Double) -> Double? {
        if direction == .top { return 0 }
        if direction == .bottom { return 1 }
        let forward = direction.increases
        if position == (forward ? 1 : 0) { return position }
        guard viewport.isFinite, viewport > 0, extent.isFinite, extent > viewport else { return nil }
        let delta = viewport * direction.viewports / (extent - viewport)
        return min(1, max(0, position + (forward ? delta : -delta)))
    }

    private static func scrollArea(for hit: AXUIElement, horizontal: Bool) -> (AXUIElement, AXUIElement)? {
        let key = horizontal ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
        var current: AXUIElement? = hit
        for _ in 0..<16 {
            guard let ref = current else { break }
            if let bar = AX.element(ref, key) { return (ref, bar) }
            current = AX.element(ref, kAXParentAttribute)
        }
        return nil
    }

    static func samePage(_ actual: URL, _ requested: URL) -> Bool {
        func components(_ url: URL) -> URLComponents? {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let host = parts.host, !host.isEmpty, let scheme = parts.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), parts.user == nil, parts.password == nil else { return nil }
            parts.host = host.lowercased()
            parts.scheme = scheme
            if parts.path.isEmpty { parts.path = "/" }
            if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
            return parts
        }
        guard let actual = components(actual), let requested = components(requested) else { return false }
        return actual == requested
    }

    static func sameFolder(_ actual: URL, _ requested: URL) -> Bool {
        actual.isFileURL && requested.isFileURL && ["", "localhost"].contains(actual.host ?? "") &&
            actual.standardizedFileURL.path == requested.standardizedFileURL.path
    }

    private func launch(_ app: App, action: Action, input: Input) async throws -> ResultState {
        guard let target = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundle),
              Bundle(url: target)?.bundleIdentifier == app.bundle else { throw NativeScreen.changed }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let resource: URL?
        switch action {
        case .visit(let url, _): resource = url
        case .folder(let folder):
            config.addsToRecentItems = false
            resource = folder.location
        default: resource = nil
        }
        try input.check(requireFocus: true)
        let running: NSRunningApplication
        if let resource {
            running = try await NSWorkspace.shared.open([resource], withApplicationAt: target, configuration: config)
        } else {
            running = try await NSWorkspace.shared.openApplication(at: target, configuration: config)
        }
        return try await verifyDestination(running, app: app, resource: resource, action: action, input: input)
    }

    /// Navigation through the address bar and NSWorkspace must establish
    /// the same URL. A changing title or selected tab is not enough.
    private func verifyDestination(_ running: NSRunningApplication, app: App, resource: URL?,
                                   action: Action, input: Input) async throws -> ResultState {
        for delay in [0, 25, 50, 100, 200, 400, 600] {
            try await Task.sleep(for: .milliseconds(delay))
            try input.checkFence()
            guard running.isActive, running.bundleIdentifier == app.bundle,
                  app.pid == 0 || running.processIdentifier == app.pid else { continue }
            guard let resource else { return .verified }
            let live = try DesktopSafety.frontApp(expecting: app) { $0.pid == running.processIdentifier && accepts($0) }
            if case .folder = action {
                let check = try NativeScreen(app: live, revision: revision, detail: .focus)
                if let address = check.documentURL, Self.sameFolder(address, resource) { return .verified }
                continue
            }
            let check = try NativeScreen(app: live, revision: revision, detail: .window)
            if let address = check.documentURL, Self.samePage(address, resource) { return .verified }
            _ = try web.requestWebTree(for: check)
        }
        if case .visit = action {
            return .unverified("The browser opened, but I couldn’t verify the web address. Check the page before continuing.")
        }
        if case .folder(let folder) = action {
            return .unverified("I couldn’t verify the \(folder.rawValue) folder in Finder. Check the window before continuing.")
        }
        return .unverified("Opened \(app.name), but it isn’t the active app.")
    }
}

private extension FinderFolder {
    var location: URL {
        switch self {
        case .downloads: .downloadsDirectory
        case .documents: .documentsDirectory
        case .desktop: .desktopDirectory
        case .home: .homeDirectory
        case .applications: .applicationDirectory
        case .utilities: URL(filePath: "/Applications/Utilities", directoryHint: .isDirectory)
        }
    }
}
