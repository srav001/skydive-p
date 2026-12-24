import AppKit
import ApplicationServices
import SkydiveCore
import Testing
@testable import SkydiveMac

/// Opt-in only. Two local documents in one tab, with no script, network,
/// form submission or saved state. Only --acoustic drives the installed app.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_SAFARI_TEST"] == "1"))
func safariDesktopFixture() async throws {
    let id = "com.apple.Safari"
    try DesktopSafety.checkSession()
    try DesktopSafety.requireControl(of: App("Safari", bundle: id))
    try #require(Access.input.granted)
    let acoustic = try ProcessInfo.processInfo.environment["SKYDIVE_ACOUSTIC_VOICE"].map(AcousticSafari.init)
    let safari = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id))
    let token = UUID().uuidString
    let dir = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: ".build/fixture/\(token)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func page(_ name: String, _ content: String) throws -> URL {
        let file = dir.appending(path: name + ".html")
        try """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">
        <title>Skydive \(name) \(token)</title>
        <style>body{margin:40px;font:20px system-ui;color-scheme:light dark}
        input,a{font:inherit;padding:8px}input[type=checkbox]{width:24px;height:24px;vertical-align:middle}</style>
        <h1>Skydive · Offline test</h1>\(content)
        """.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
    let hangar = try page("Hangar", """
        <p><label>Pilot name <input aria-label="Pilot name" autocomplete="off" spellcheck="false"></label></p>
        <p><label><input aria-label="Cabin lights" type="checkbox" autocomplete="off"> Cabin lights</label></p>
        <p><a href="Flight.html">Flight details</a></p><p>Project code: CONDOR</p>
        <p style="margin-top:1370vh">Project code: INDIGO</p>
        """)
    let flight = try page("Flight", """
        <h2>Flight details</h2><a href="Hangar.html">Return to hangar</a>
        <table style="margin-top:25px;border-spacing:24px 8px">
        <caption>Connecting trains</caption>
        <tr><td>Central</td><td>Delayed</td></tr>
        <tr><td>Harbor Express</td><td>On time</td></tr>
        <tr><td>Airport</td><td>Boarding</td></tr></table>
        """)
    let pages = ["Skydive Hangar \(token)": hangar, "Skydive Flight \(token)": flight]
    let running = try await NSWorkspace.shared.open([hangar], withApplicationAt: safari, configuration: .init())
    try #require(running.bundleIdentifier == id)
    let app = App("Safari", bundle: id, pid: running.processIdentifier)
    let root = AXUIElementCreateApplication(app.pid)
    let owns: @Sendable (App) -> Bool = { candidate in
        guard app.matches(candidate), let window = try? AX.focusedWindow(AXUIElementCreateApplication(app.pid), in: app),
              let title = AX.attribute(window, kAXTitleAttribute) as? String else { return false }
        return pages[title] != nil
    }
    for _ in 0..<120 {
        if running.isActive && owns(app) { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(running.isActive && owns(app))
    let window = try #require(try AX.focusedWindow(root, in: app))
    let fence = InputFence()
    let desktop = Desktop(intelligence: LocalIntelligence(), fence: fence, accepts: owns)
    let session = Session(workspace: desktop, reasoning: ExactOnly())
    defer { session.close() }
    session.speed = .instant
    func check(_ expected: URL) throws -> NativeScreen {
        guard running.isActive, owns(app), NativeScreen.same(window, try AX.focusedWindow(root, in: app)) else {
            throw NativeScreen.changed
        }
        let screen = try NativeScreen(app: app, revision: 0, detail: .window)
        guard NativeScreen.same(screen.window, window), screen.scanComplete, !screen.hasSecrets,
              pages[screen.title] == expected, screen.documentURL?.standardizedFileURL == expected.standardizedFileURL
        else { throw NativeScreen.changed }
        return screen
    }
    func loaded(_ expected: URL) async throws -> NativeScreen {
        for _ in 0..<40 {
            if let screen = try? check(expected) { return screen }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Guidance("Safari didn't show the expected test page.")
    }
    // On failure, clean up only a still-active, fully identified test page.
    // Never refocus Safari or post a second Close if the first was delayed.
    var closing = false
    func closeFixture() throws {
        try DesktopSafety.checkSession()
        guard !closing, running.isActive, let title = AX.attribute(window, kAXTitleAttribute) as? String,
              let url = pages[title] else { throw NativeScreen.changed }
        let final = try check(url)
        closing = true
        guard fence.arm() else { return }
        try Input(screen: final, fence: fence).press(.closeTab) { owns(app) }
    }
    func element(_ screen: NativeScreen, _ role: String, _ label: String) throws -> AXUIElement {
        let matches = screen.controls.filter { $0.label == label && $0.role == role }
        try #require(matches.count == 1)
        let ref = try screen.validate(matches[0])
        try #require(AX.insideWebPage(ref) == true)
        return ref
    }
    @discardableResult func run(_ command: String, from: URL, to: URL? = nil,
                                matching: (Action) -> Bool) async throws -> NativeScreen {
        let before = try check(from)
        let start = ContinuousClock.now
        fence.interrupt()
        session.submit(command)
        guard case .reviewing(let proposal, _) = try await session.settleDesktopStep(),
              app.matches(proposal.app), proposal.screen.window == before.title, proposal.action.destination == nil,
              proposal.action.targets.allSatisfy({ $0.source == .accessibility }), matching(proposal.action)
        else { throw Guidance("Unexpected Safari proposal for \(command).") }
        _ = try check(from)
        fence.arm()
        session.confirm(revision: session.revision)
        switch try await session.settleDesktopStep() {
        case .stopped(let error): throw error
        case .result where session.completed == 1: break
        default: throw Guidance("Unexpected result for \(command).")
        }
        let after = try await loaded(to ?? from)
        print("SAFARI \(command) verified \(start.duration(to: .now))")
        return after
    }
    func exercise() async throws {
        let first = try await loaded(hangar)
        let field = try element(first, "AXTextField", "Pilot name")
        try #require(TextBuffer.read(field)?.value == "")
        let typed = try await run("Type “Blue sky” into Pilot name", from: hangar) {
            guard case .type("Blue sky", let field?, false) = $0 else { return false }
            return field.role == "AXTextField" && field.label == "Pilot name"
        }
        let updated = try element(typed, "AXTextField", "Pilot name")
        try #require(TextBuffer.read(updated)?.value == "Blue sky")
        for flag in [true, false] {
            let checked = try await run(flag ? "Check Cabin lights" : "Uncheck Cabin lights", from: hangar) {
                guard case .click(let box, .single) = $0 else { return false }
                return box.role == "AXCheckBox" && box.label == "Cabin lights" && box.isOn == !flag
            }
            let box = try element(checked, "AXCheckBox", "Cabin lights")
            try #require(AX.Node(box)?.isOn == flag)
        }
        func link(_ label: String, from: URL, to: URL) async throws {
            let ref = try element(check(from), "AXLink", label)
            let href = AX.attribute(ref, kAXURLAttribute) as? URL
            try #require(href?.standardizedFileURL == to.standardizedFileURL)
            try await run("Click " + label, from: from, to: to) {
                guard case .click(let link, .single) = $0 else { return false }
                return link.role == "AXLink" && link.label == label
            }
        }
        try await link("Flight details", from: hangar, to: flight)
        try await run("Go back", from: flight, to: hangar) { $0 == .key(.back) }
        try await run("Go forward", from: hangar, to: flight) { $0 == .key(.forward) }
        try await link("Return to hangar", from: flight, to: hangar)
        if let acoustic {
            let screen = try check(hangar)
            let pilot = try element(screen, "AXTextField", "Pilot name")
            let cabin = try element(screen, "AXCheckBox", "Cabin lights")
            try await acoustic.exercise(pilot: pilot, cabin: cabin, checkFocus: { navigating in
                guard running.isActive else { throw Guidance("Safari lost focus.") }
                guard NativeScreen.same(window, try AX.focusedWindow(root, in: app)) else {
                    throw Guidance("The active Safari window changed.")
                }
                if !navigating, !owns(app) { throw NativeScreen.changed }
            }, verify: { atFlight in _ = try check(atFlight ? flight : hangar) })
            return
        }
        if ProcessInfo.processInfo.environment["SKYDIVE_HISTORY_STRESS"] == "1" {
            session.setLiveVoice(true)
            for _ in 1...25 {
                var visited = [URL]()
                session.onChange = { phase in
                    if case .acting(let step) = phase, let page = step.screen.documentURL {
                        visited.append(page.standardizedFileURL)
                    }
                }
                _ = try await loaded(hangar)
                try #require(fence.arm())
                session.submit(DesktopVoice.history, origin: .liveMic)
                let result = try await session.settleDesktopStep()
                if case .stopped(let issue) = result { throw issue }
                try #require(visited == [hangar.standardizedFileURL, flight.standardizedFileURL] && session.completed == 2)
                _ = try await loaded(hangar)
            }
            session.onChange = nil
            return
        }

        let clips = URL(filePath: try #require(ProcessInfo.processInfo.environment["SKYDIVE_LIVE_DESKTOP"]))
        let voice = DesktopVoice()
        let input = try await voice.connect(session, fence: fence)
        defer { input.cancel() }
        for (phrase, from, to) in [("Go back a page", hangar, flight), ("Go forward a page", flight, hangar)] {
            _ = try check(from)
            _ = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
            let page = try await loaded(to)
            if to == flight {
                let native = page.value(windowID: 1)
                try #require(native.nativeValue(for: DesktopVoice.train) == "Harbor Express")
                let train = try await voice.say(DesktopVoice.train, in: clips, input: input, session: session, fence: fence)
                try #require(train == "Harbor Express")
            }
        }
        for (phrase, from, to, value) in [(DesktopVoice.backAndRead, hangar, flight, "Harbor Express"),
                                          (DesktopVoice.forwardAndRead, flight, hangar, "CONDOR")] {
            _ = try check(from)
            let answer = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
            _ = try await loaded(to)
            try #require(answer == value)
        }
        var observed: [URL] = []
        session.onChange = { phase in
            if case .acting(let step) = phase, let url = step.screen.documentURL {
                observed.append(url.standardizedFileURL)
            }
        }
        _ = try check(hangar)
        _ = try await voice.say(DesktopVoice.history, in: clips, input: input, session: session, fence: fence)
        session.onChange = nil
        try #require(session.completed == 2 && observed == [hangar.standardizedFileURL, flight.standardizedFileURL])
        let pilot = try element(try await loaded(hangar), "AXTextField", "Pilot name")
        var area = pilot
        for _ in 0..<12 {
            if AX.attribute(area, kAXRoleAttribute) as? String == "AXScrollArea" { break }
            area = try #require(AX.element(area, kAXParentAttribute))
        }
        try #require(AX.attribute(area, kAXRoleAttribute) as? String == "AXScrollArea")
        let height = AX.frame(area).height
        try #require(height > 0)
        let top = AX.frame(pilot).midY
        let code = try await voice.say("What is the project code", in: clips, input: input, session: session, fence: fence)
        try #require(code.uppercased().contains("CONDOR"))
        // Same label in both viewports. Using the last answer or the
        // offscreen AX node here would return the wrong project.
        for (phrase, expected) in [(DesktopVoice.bottomAndRead, "INDIGO"), (DesktopVoice.topAndRead, "CONDOR")] {
            _ = try check(hangar)
            let value = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
            _ = try check(hangar)
            try #require(value == expected)
        }
        _ = try check(hangar)
        _ = try await voice.say("Scroll", in: clips, input: input, session: session, fence: fence)
        _ = try check(hangar)
        try #require(abs(top - AX.frame(pilot).midY) < 2)
        var y = top
        for (phrase, down) in DesktopVoice.scrolls {
            _ = try check(hangar)
            _ = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
            _ = try check(hangar)
            let next = AX.frame(pilot).midY
            try #require(down ? next < y : next > y)
            y = next
        }
        try #require(abs(top - y) < 2)
        let edge = try await voice.say("Again", in: clips, input: input, session: session, fence: fence)
        _ = try check(hangar)
        try #require(edge == "Already at the top." && abs(top - AX.frame(pilot).midY) < 2)
        for (phrase, down) in DesktopVoice.browserScrolls {
            _ = try check(hangar)
            _ = try await voice.say(phrase, in: clips, input: input, session: session, fence: fence)
            _ = try check(hangar)
            let next = AX.frame(pilot).midY
            try #require(down ? next < y : next > y)
            if phrase.contains("half a screen") {
                print("SAFARI viewport \(height) displacement \(abs(y - next))")
                try #require(abs(abs(y - next) - height / 2) < 2)
            }
            if phrase.contains("as far") { try #require(top - next > 10 * height) }
            y = next
        }
        try #require(abs(top - y) < 2)
    }
    do { try await exercise() }
    catch {
        // A failed navigation may still be replacing the AX tree. Recheck
        // only the original test page; never retry Close or refocus Safari.
        for _ in 0..<12 {
            guard !closing, running.isActive, NativeScreen.same(window, try? AX.focusedWindow(root, in: app)) else { break }
            do { try closeFixture(); break }
            catch let issue as Guidance where issue == NativeScreen.changed {
                try await Task.sleep(for: .milliseconds(25))
            } catch { break }
        }
        throw error
    }
    try closeFixture()
    for _ in 0..<40 {
        if !owns(app) { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("The test tab did not close.")
}
