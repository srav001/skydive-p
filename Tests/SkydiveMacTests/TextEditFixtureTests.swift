import AppKit
import ApplicationServices
import SkydiveCore
import Testing
@testable import SkydiveMac

/// Opt in on an idle Mac. No typing, clipboard, saving, or closing any
/// document other than this run's unchanged, uniquely named local text file.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_TEXTEDIT_TEST"] == "1"))
func textEditDesktopFixture() async throws {
    let id = "com.apple.TextEdit"
    try DesktopSafety.checkSession()
    try DesktopSafety.requireControl(of: App("TextEdit", bundle: id))
    try #require(Access.input.granted)
    let editor = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id))
    let dir = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: ".build/fixture")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appending(path: "Skydive-\(UUID().uuidString).txt")
    let line = "Flight plan ✈︎"
    let text = line + (1...160).map { "\nWaypoint \($0)" }.joined()
    try text.write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let running = try await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: .init())
    try #require(running.bundleIdentifier == id)
    let app = App("TextEdit", bundle: id, pid: running.processIdentifier)
    let owns: @Sendable (App) -> Bool = { candidate in
        guard app.matches(candidate), let window = try? AX.focusedWindow(AXUIElementCreateApplication(app.pid), in: app) else {
            return false
        }
        return NativeScreen.document(window)?.standardizedFileURL == file.standardizedFileURL
    }
    for _ in 0..<100 {
        if running.isActive && owns(app) { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(running.isActive && owns(app))
    let original = try NativeScreen(app: app, revision: 0, detail: .focus)
    let window = try #require(original.window)
    let field = try #require(original.focus)
    // TextEdit can finish animating a new document after activation.
    // Pin the AX identities and URL, not its pre-animation coordinates.
    func checked() throws -> NativeScreen {
        guard running.isActive, owns(app) else { throw NativeScreen.changed }
        let current = try NativeScreen(app: app, revision: 0, detail: .focus)
        guard NativeScreen.same(current.window, original.window), current.documentURL?.standardizedFileURL == file.standardizedFileURL,
              NativeScreen.same(current.focus, field), TextBuffer.read(field)?.value == text else { throw NativeScreen.changed }
        return current
    }
    func position() throws -> Int {
        _ = try checked()
        guard let range = Insertion.selection(field), range.length == 0 else { throw NativeScreen.changed }
        return range.location
    }
    let fence = InputFence()
    var closing = false
    func closeDocument() throws {
        try DesktopSafety.checkSession()
        guard !closing else { return }
        let current = try checked()
        guard let close = AX.element(window, kAXCloseButtonAttribute), AX.Node(close)?.enabled == true,
              AX.attribute(window, "AXEdited") as? Bool != true else { throw NativeScreen.changed }
        try current.validateWindow(requireFocus: true)
        try DesktopSafety.checkSession()
        guard running.isActive, owns(app), NativeScreen.same(AX.element(window, kAXCloseButtonAttribute), close)
        else { throw NativeScreen.changed }
        closing = true
        try #require(AXUIElementPerformAction(close, kAXPressAction as CFString) == .success)
    }
    defer { if !closing { try? closeDocument() } }
    let desktop = Desktop(intelligence: LocalIntelligence(), fence: fence, accepts: owns)
    let session = Session(workspace: desktop, reasoning: ExactOnly())
    defer { session.close() }
    let clips = URL(filePath: try #require(ProcessInfo.processInfo.environment["SKYDIVE_LIVE_DESKTOP"]))
    let voice = DesktopVoice()
    let input = try await voice.connect(session, fence: fence)
    defer { input.cancel() }
    try #require(try position() == 0)
    for (phrase, expected) in zip(DesktopVoice.cursor, [text.utf16.count, 0, line.utf16.count, 0]) {
        _ = try position()
        _ = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
        try #require(try position() == expected)
    }
    _ = try await voice.say(DesktopVoice.selectLine, in: clips, input: input, session: session, fence: fence)
    _ = try checked()
    let selected = try #require(Insertion.selection(field))
    try #require(selected.location == 0 && selected.length == line.utf16.count)
    try #require(try String(contentsOf: file, encoding: .utf8) == text)
    try closeDocument()
    for _ in 0..<40 {
        if running.isTerminated { return }
        if let windows = AX.attribute(original.root, kAXWindowsAttribute) as? [AXUIElement],
           !windows.contains(where: { NativeScreen.same(window, $0) }) { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("The test document did not close.")
}
