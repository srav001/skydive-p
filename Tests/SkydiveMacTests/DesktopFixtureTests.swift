import AppKit
import ApplicationServices
import SkydiveCore
import Testing
@testable import SkydiveMac

private let enabled = ProcessInfo.processInfo.environment["SKYDIVE_DESKTOP_TEST"] == "1"
private let fixtureBundle = "local.skydive.DesktopFixture"

struct ExactOnly: Reasoning {
    func select(_ task: String, in app: String, among items: [Control]) async throws -> Selection {
        throw Guidance("Expected the exact fixture control “\(task)”, found \(items.count) controls.")
    }
    func classify(_ task: String, in app: String) async throws -> Workflow? { nil }
}

extension Session {
    func settleDesktopStep(timeout: Duration = .seconds(7)) async throws -> Phase {
        let deadline = ContinuousClock.now + timeout
        while .now < deadline {
            switch phase {
            case .acting, .planning: try await Task.sleep(for: .milliseconds(3))
            default: return phase
            }
        }
        throw Guidance("The desktop operation timed out.")
    }
}

/// A real, separate Cocoa process. Never grant permission, use the clipboard,
/// move the user's pointer, read other apps' AX trees or launch external URLs.
@MainActor
@Test(.enabled(if: enabled))
func nativeDesktopFixture() async throws {
    try #require(Access.input.granted, "Test host does not have Input Monitoring access")
    try #require(AXIsProcessTrusted(), "Test host does not have Accessibility access")
    try DesktopSafety.checkSession()
    let env = ProcessInfo.processInfo.environment
    let brain = LocalIntelligence(executable: env["SKYDIVE_TEST_ENGINE"].map { URL(filePath: $0) })
    // Finish first-run model preparation before bringing a test app forward.
    if env["SKYDIVE_LIVE_DESKTOP"] != nil { try await brain.prepare() }
    let fixture = Process()
    let commands = Pipe()
    fixture.executableURL = URL(filePath: FileManager.default.currentDirectoryPath)
        .appending(path: ".build/fixture/Skydive Fixture.app/Contents/MacOS/Fixture")
    fixture.standardInput = commands
    try fixture.run()
    let pid = fixture.processIdentifier
    defer {
        commands.fileHandleForWriting.closeFile()
        if fixture.isRunning { fixture.terminate() }
        fixture.waitUntilExit()
    }
    func signal(_ command: String) async throws {
        try commands.fileHandleForWriting.write(contentsOf: Data(command.utf8))
        try await Task.sleep(for: .milliseconds(75))
    }
    let owns: @Sendable (App) -> Bool = { app in
        if app.pid != pid || app.bundle != fixtureBundle {
            print("NATIVE rejected foreign app: samePid=\(app.pid == pid) sameBundle=\(app.bundle == fixtureBundle)")
            return false
        }
        return true
    }
    for _ in 0..<80 {
        if !fixture.isRunning || NSRunningApplication(processIdentifier: pid)?.isFinishedLaunching == true { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(fixture.isRunning, "Fixture exited before launch")
    let running = try #require(NSRunningApplication(processIdentifier: pid))
    try #require(running.bundleIdentifier == fixtureBundle)
    let fixtureApp = App("Sandbox", bundle: fixtureBundle, pid: pid)
    try DesktopSafety.requireControl(of: fixtureApp)
    if !running.isActive {
        let url = try #require(running.bundleURL)
        let active = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        try #require(active.processIdentifier == pid)
    }
    for _ in 0..<60 {
        if running.isActive { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(running.isActive, "The test window did not become frontmost")

    let fence = InputFence()
    let desktop = Desktop(intelligence: brain, fence: fence, accepts: owns)
    let session = Session(workspace: desktop, reasoning: ExactOnly())
    session.speed = .instant

    func settle() async throws -> Phase { try await session.settleDesktopStep() }
    func propose(_ command: String) async throws {
        session.submit(command)
        switch try await settle() {
        case .reviewing(let proposal, _):
            try #require(owns(proposal.app) && proposal.action.destination == nil)
            print("NATIVE proposed \(proposal.action.description)")
        case .stopped(let message): throw Guidance("Preparing \(command): \(message)")
        default: throw Guidance("Expected a review for \(command)")
        }
    }
    func run(_ command: String, verified: Bool = true) async throws {
        let start = ContinuousClock.now
        try await propose(command)
        let ready = ContinuousClock.now
        fence.arm()
        session.confirm(revision: session.revision)
        let phase = try await settle()
        print("NATIVE command=\(command) review=\(start.duration(to: ready)) total=\(start.duration(to: .now))")
        switch phase {
        case .result where verified: break
        case .stopped where !verified: break
        case .stopped(let error): throw Guidance("Executing \(command): \(error)")
        default: throw Guidance("Unexpected outcome for \(command).")
        }
    }
    func valueOfFocus() throws -> String? {
        let root = AXUIElementCreateApplication(pid)
        let field = try #require(AX.element(root, kAXFocusedUIElementAttribute))
        return AX.attribute(field, kAXValueAttribute) as? String
    }
    print("NATIVE alive=\(fixture.isRunning) active=\(NSRunningApplication(processIdentifier: pid)?.isActive == true) front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)")
    let root = AXUIElementCreateApplication(pid)
    for _ in 0..<60 {
        try #require(running.isActive)
        if let window = try AX.focusedWindow(root, in: fixtureApp), AX.attribute(window, kAXTitleAttribute) as? String == "Sandbox",
           AX.element(root, kAXFocusedUIElementAttribute).flatMap(AX.Node.init)?.label == "Subject" { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    let identity = try await desktop.observe(.application)
    #expect(identity.app.bundle == fixtureBundle && identity.app.pid == pid)
    #expect(identity.windowID == nil && identity.window.isEmpty && identity.bounds.isEmpty)
    #expect(identity.controls.isEmpty && !identity.scanComplete)
    await #expect(throws: Guidance.self) { _ = try await desktop.includingMenus(identity) }
    let initial = try await desktop.observe(.window)
    print("NATIVE \(initial.window) focus=\(initial.focused?.title ?? "-") \(initial.controls.map { $0.title })")
    try #require(initial.window == "Sandbox")
    try #require(initial.focused?.title == "Subject")
    try #require(initial.controls.contains { $0.label == "Pin draft" && $0.isOn == false })
    let drafts = initial.controls.filter { $0.label == "Read draft" }
    try #require(drafts.count == 1)
    #expect(drafts.first?.role == "AXButton")
    #expect(drafts.first?.context == "First draft")
    let menu = try await desktop.observe(.menus)
    #expect(menu.menusComplete)
    #expect(menu.controls.contains { $0.source == .menu && $0.label == "Advance counter" })
    #expect(!menu.controls.contains { $0.label == "Pin draft" })
    #expect(!menu.scanComplete)
    await #expect(throws: Guidance.self) { _ = try await desktop.includingMenus(initial) }

    // AppKit publishes the AX window before its opening animation finishes.
    // Wait for the fixture to own the test point, never try a click to find out.
    let button = try #require(initial.controls.first { $0.label == "Advance" })
    var visible = false
    for _ in 0..<60 {
        try #require(running.isActive)
        var owner: pid_t = 0
        if let hit = AX.hit(at: button.rect.center), AXUIElementGetPid(hit, &owner) == .success, owner == pid {
            visible = AX.Node(hit)?.label == button.label
            if visible { break }
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(visible, "Test button is obscured")
    if let directory = env["SKYDIVE_LIVE_DESKTOP"] {
        try await checkLiveDesktop(desktop, session: session, fence: fence, clips: URL(filePath: directory), signal: signal)
        await brain.releaseIfIdle()
        return
    }
    let snapshot = try NativeScreen(app: initial.app, revision: 0, detail: .window)
    _ = try snapshot.checkedForCapture()
    try await signal("reveal")
    #expect(throws: Guidance.self) { _ = try snapshot.checkedForCapture() }
    try await signal("conceal")
    _ = try snapshot.checkedForCapture()
    try await run("Click Advance")
    #expect(try await desktop.observe(.focus).window == "Sandbox 1")
    try await run("Turn on Pin draft")
    #expect(try await desktop.observe(.window).controls.contains { $0.label == "Pin draft" && $0.isOn == true })
    try await run("Type “Hello, café 🌱” into Subject")
    #expect(try valueOfFocus() == "Hello, café 🌱")
    try await run("Select all")
    try await propose("Type “First draft” then press Return")
    session.interrupt()
    try await run("Change that to “Second draft”")
    #expect(try valueOfFocus() == "Second draft")
    #expect(session.completed == 1)
    try await propose("Type “wrong caret”")
    let anchored = try NativeScreen(app: initial.app, revision: 0, detail: .focus)
    let field = try #require(anchored.focus)
    let anchor = EditAnchor(field: field, window: anchored.window, version: try #require(TextBuffer.read(field)).version)
    try anchor.validate(anchored)
    try await signal("selection")
    let shifted = try NativeScreen(app: initial.app, revision: 0, detail: .focus)
    #expect(throws: Guidance.self) { try anchor.validate(shifted) }
    session.interrupt()
    try await propose("Make that “wrong revised caret”")
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Accepted stale text selection") }
    #expect(try valueOfFocus() == "Second draft")
    try await propose("Type “wrong contents”")
    try await signal("replace")
    #expect(try valueOfFocus() == "Edited draft")
    #expect(Insertion.selection(field)?.location == 1)
    #expect(Insertion.selection(field)?.length == 2)
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Accepted a different document at the same caret") }
    #expect(try valueOfFocus() == "Edited draft")
    try await run("Press Tab")
    #expect(try await desktop.observe(.focus).focused?.title == "Message")
    try await run("Type “A short message”")
    #expect(try valueOfFocus() == "A short message")
    try await run("Move to the start of the line")
    try await run("Move to the start of the line")
    #expect(try await desktop.observe(.focus).focused?.title == "Message")
    try await run("Select to end of line")
    let message = try #require(AX.element(root, kAXFocusedUIElementAttribute))
    #expect(Insertion.selection(message)?.length == "A short message".utf16.count)
    try await signal("query")
    try await run("Search for hiking trails")
    #expect(try valueOfFocus() == "hiking trails")
    try await propose("Search for walks")
    try await run("Replace that with “city parks”")
    #expect(try valueOfFocus() == "city parks")
    try await signal("focus")
    try await run("Click Advance counter")
    #expect(try await desktop.observe(.focus).window == "Sandbox 2")
    try await run("Double click Advance")
    try await Task.sleep(for: .milliseconds(150))
    let doubleTitle = try await desktop.observe(.focus).window
    print("NATIVE after double click", doubleTitle)
    #expect(doubleTitle == "Sandbox 4")
    try await propose("Scroll down")
    try await signal("cover")
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Scrolled an overlaid window") }
    try await signal("uncover")
    #expect(try await desktop.observe(.window).controls.contains { $0.title == "Observation 1" })
    do { try await run("Scroll down") }
    catch {
        let changed = try await desktop.observe(.window)
        print("NATIVE after unverified scroll \(changed.controls.map { $0.title })")
        throw error
    }
    let next = try await desktop.observe(.window)
    #expect(!next.controls.contains { $0.title == "Observation 1" })
    #expect(next.controls.contains { $0.title.hasPrefix("Observation ") })
    try await run("Click No effect", verified: false)

    // UI reuse: same button, same coordinates, same title, different owner.
    let stable = try NativeScreen(app: fixtureApp, revision: 0, detail: .window)
    let read = try #require(stable.controls.first { $0.label == "Read draft" })
    _ = try stable.validate(read)
    try await propose("Click Read draft")
    try await signal("reuse")
    #expect(throws: Guidance.self) { _ = try stable.validate(read) }
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Accepted a different draft") }
    #expect(try await desktop.observe(.focus).window == "Sandbox 4")

    // Reviewed proposals can't cross a window or text selection change.
    try await propose("Click Advance")
    try await signal("mutate")
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Accepted stale window") }
    #expect(try await desktop.observe(.focus).window == "Sandbox 5")
    try await signal("original")
    try await propose("Type “wrong field”")
    try await signal("focus")
    fence.arm()
    session.confirm(revision: session.revision)
    guard case .stopped = try await settle() else { throw Guidance("Accepted stale focus") }
    #expect(try valueOfFocus() == "A short message")

    // Manual takeover during the aiming delay must prevent the press.
    session.speed = .deliberate
    try await propose("Click Advance")
    fence.arm()
    session.confirm(revision: session.revision)
    try await Task.sleep(for: .milliseconds(80))
    fence.interrupt()
    session.interrupt()
    try await Task.sleep(for: .milliseconds(350))
    #expect(try await desktop.observe(.focus).window == "Sandbox 5")
    session.speed = .instant
    try await run("Click Show secure", verified: false)
    await #expect(throws: Guidance.self) { _ = try await desktop.observe(.window) }
    session.close()
    await desktop.clear()
}
