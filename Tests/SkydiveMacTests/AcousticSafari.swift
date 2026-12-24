import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import SkydiveCore
import Testing
@testable import SkydiveMac

/// Black-box test: no SpeechInput, injected samples or Session access.
/// macOS speaks an allow-listed phrase. Only the installed app opens the mic.
@MainActor
struct AcousticSafari {
    private let voice: String
    private let app: NSRunningApplication
    private let root: AXUIElement
    private let system = AudioObjectID(kAudioObjectSystemObject)

    init(voice: String) throws {
        try #require(["Samantha", "Daniel", "Aman"].contains(voice))
        self.voice = voice
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.srav001.Skydive")
        try #require(running.count == 1)
        app = running[0]
        try #require(app.bundleURL?.path == "/Applications/Skydive.app" && app.isFinishedLaunching)
        root = AXUIElementCreateApplication(app.processIdentifier)
        try #require(CGPreflightPostEventAccess())
        try requireIdle()
    }

    private func requireIdle() throws {
        try #require((AX.attribute(root, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == true)
        try #require(!listening && builtIn)
    }

    private func read(_ id: AudioObjectID, _ key: AudioObjectPropertySelector, pid: pid_t? = nil) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(4), value: UInt32 = 0
        let status: OSStatus
        if var pid { status = AudioObjectGetPropertyData(id, &address, 4, &pid, &size, &value) }
        else { status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) }
        return status == noErr && size == 4 ? value : nil
    }

    private var listening: Bool {
        guard let id = read(system, kAudioHardwarePropertyTranslatePIDToProcessObject, pid: app.processIdentifier),
              id != 0 else { return false }
        return read(id, kAudioProcessPropertyIsRunningInput) == 1
    }

    private var builtIn: Bool {
        [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice].allSatisfy {
            guard let id = read(system, $0) else { return false }
            return read(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
        }
    }

    private func tapCommand() throws {
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: true))
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: false))
        down.type = .flagsChanged
        up.type = .flagsChanged
        down.flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        up.flags = []
        down.post(tap: .cghidEventTap)
        usleep(55_000)
        up.post(tap: .cghidEventTap)
    }

    private var panel: (visible: Bool, text: Set<String>, stop: AXUIElement?) {
        let windows = AX.attribute(root, kAXWindowsAttribute) as? [AXUIElement]
        var items = windows ?? []
        // Don't retain or print a transcript of anything else in the room.
        let known: Set = ["listening", "stopped", "command stopped", "on this screen", "working",
                          "review in safari", LiveVoice.Question.scroll.prompt.words,
                          "which one", "condor", "indigo", "harbor express", "you re in control",
                          "working in safari", NativeScreen.changed.message.words, Input.covered.message.words]
        var result = Set<String>()
        var stop: AXUIElement?
        for _ in 0..<120 {
            guard let item = items.popLast() else { break }
            switch AX.attribute(item, kAXRoleAttribute) as? String {
            case "AXStaticText", "AXTextArea":
                if let text = AX.attribute(item, kAXValueAttribute) as? String {
                    let words = text.words
                    if known.contains(words) { result.insert(words) }
                    // Report the class of a failure, never unknown text.
                    for reason in ["secure input", "same choices", "window changed", "scroll bar",
                                   "result wasn t visible", "plan that reliably", "verify that exact action"] {
                        if words.contains(reason) { result.insert(reason) }
                    }
                    if words == "click cabin lights" || words.hasPrefix("click cabin lights ") {
                        result.insert("click cabin lights")
                    }
                }
            case "AXButton":
                if let name = AX.attribute(item, kAXDescriptionAttribute) as? String,
                   ["Stop listening", "Stop", "End Live Voice"].contains(name) { stop = item }
            default: items += AX.children(item, limit: 64) ?? []
            }
        }
        // A failed AX read is not evidence that the panel closed.
        return (windows?.isEmpty != true, result, stop)
    }

    func exercise(pilot: AXUIElement, cabin: AXUIElement, checkFocus: (Bool) throws -> Void,
                  verify: (Bool) throws -> Void) async throws {
        let directory = URL(filePath: try #require(ProcessInfo.processInfo.environment["SKYDIVE_LIVE_DESKTOP"]))
        func safe(navigating: Bool = false) throws {
            try DesktopSafety.checkSession()
            guard !app.isTerminated else { throw Guidance("Skydive quit.") }
            guard builtIn else { throw Guidance("The audio route changed.") }
            try checkFocus(navigating)
        }
        // AppKit replaces the bar's controls on a state change. Observe one
        // complete snapshot before playback; never retry a key or a phrase.
        func ready(starting: Bool = false) async throws -> Set<String> {
            let until = ContinuousClock.now + .seconds(starting ? 3 : 1)
            repeat {
                try safe()
                let state = panel
                if listening, state.stop != nil, !starting || state.text.contains("listening") {
                    return state.text
                }
                try await Task.sleep(for: .milliseconds(40))
            } while .now < until
            throw Guidance("Could not verify both the live microphone and its Stop button.")
        }
        try safe()
        try verify(false)
        try requireIdle()
        try #require(AX.Node(cabin)?.isOn == false)
        let top = AX.frame(pilot).midY
        var atFlight = false
        let output = try #require(read(system, kAudioHardwarePropertyDefaultOutputDevice))
        try tapCommand()
        do {
            _ = try await ready(starting: true)
            print("ACOUSTIC \(voice): input active, built-in mic and speakers")
            try await Task.sleep(for: .milliseconds(400))
            enum Effect { case down, up, top, bottom, clarify, review, read, history, stop }
            func speak(_ phrase: String, _ expected: Effect, answer: String? = nil) async throws {
                let before = try await ready()
                try verify(atFlight)
                if let answer { try #require(!before.contains(answer.words), "Stale answer before playback.") }
                // Navigation replaces the WebKit tree; never reuse the
                // original field to judge a later history or reading step.
                let movement = [.down, .up, .top, .bottom].contains(expected)
                let y = movement ? AX.frame(pilot).midY : 0
                let destination = expected == .history ? !atFlight : atFlight
                let player = try AVAudioPlayer(contentsOf: directory.appending(path: phrase + ".aiff"))
                print("ACOUSTIC Speak: \(phrase)")
                let start = ContinuousClock.now
                try #require(player.play())
                defer { player.stop() }
                var physicalPlayback = false
                while player.isPlaying {
                    // Speak clips end in silence. Safari can already be between
                    // history entries while the player drains the last frames.
                    try safe(navigating: expected == .history)
                    if listening, read(output, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 {
                        physicalPlayback = true
                    }
                    guard start.duration(to: .now) < .seconds(10) else { throw Guidance("Playback stalled.") }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let end = ContinuousClock.now
                try #require(physicalPlayback)
                var seen = Set<String>()
                while end.duration(to: .now) < .seconds(6) {
                    // Between WebKit documents the title can disappear.
                    // Observe only; the exact URL and title must agree
                    // before counting the turn or starting another one.
                    try safe(navigating: expected == .history)
                    let state = panel
                    seen.formUnion(state.text)
                    guard state.text.isDisjoint(with: ["stopped", "command stopped"]) else {
                        throw Guidance("Skydive stopped on \(phrase). Mic active: \(listening). UI: \(seen.sorted())")
                    }
                    let next = movement ? AX.frame(pilot).midY : 0
                    let passed = switch expected {
                    case .down: next < y - 5
                    case .up: next > y + 5
                    case .top: abs(next - top) < 2 && abs(next - y) > 5
                    case .bottom: top - next > 3000
                    case .clarify: state.text.contains(LiveVoice.Question.scroll.prompt.words)
                    case .review: state.text.isSuperset(of: ["review in safari", "click cabin lights"])
                    case .read: true
                    case .history: (try? verify(destination)) != nil
                    case .stop: !listening && !state.visible
                    }
                    if passed, answer.map({ state.text.contains($0.words) }) ?? true {
                        let latency = end.duration(to: .now)
                        try await Task.sleep(for: .milliseconds(380))
                        try safe()
                        try verify(destination)
                        try #require(listening == (expected != .stop))
                        let last = movement ? AX.frame(pilot).midY : 0
                        if expected == .clarify || expected == .review {
                            try #require(AX.Node(cabin)?.isOn == false && abs(AX.frame(pilot).midY - top) < 2)
                        }
                        if movement {
                            try #require(AX.frame(pilot).height > 0)
                            try #require(expected == .down || expected == .bottom ? last < y - 5 : last > y + 5)
                        }
                        atFlight = destination
                        print("ACOUSTIC OK \(phrase) Δy=\(Int(y - last)) ms=\(Int(latency / .milliseconds(1)))")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let delta = movement ? Int(y - AX.frame(pilot).midY) : 0
                print("ACOUSTIC MISS \(phrase): \(seen.sorted()), mic=\(listening) Δy=\(delta)")
                throw Guidance("No verified effect for \(phrase).")
            }
            try await speak("Scroll down", .down)
            try await speak("Again", .down)
            try await speak("Scroll up", .up)
            try await speak("Go to the top of the page", .top)
            try await speak("Scroll", .clarify)
            try await speak("Down", .down)
            try await speak("The other way", .up)
            try await speak("Check Cabin lights", .review)
            try await speak("What is the project code", .read, answer: "CONDOR")
            try #require(AX.Node(cabin)?.isOn == false)
            try await speak(DesktopVoice.bottomAndRead, .bottom, answer: "INDIGO")
            try await speak(DesktopVoice.topAndRead, .top, answer: "CONDOR")
            try await speak("Go back a page", .history)
            try await speak(DesktopVoice.train, .read, answer: "Harbor Express")
            try await speak("Go forward a page", .history)
            try await speak(DesktopVoice.backAndRead, .history, answer: "Harbor Express")
            try await speak(DesktopVoice.forwardAndRead, .history, answer: "CONDOR")
            try await speak("Stop listening", .stop)
            try #require(!listening)
        } catch {
            if let button = panel.stop { AXUIElementPerformAction(button, kAXPressAction as CFString) }
            for _ in 0..<20 where listening { try? await Task.sleep(for: .milliseconds(40)) }
            if listening, let stop = panel.stop { AXUIElementPerformAction(stop, kAXPressAction as CFString) }
            for _ in 0..<20 where listening { try? await Task.sleep(for: .milliseconds(40)) }
            print("ACOUSTIC cleanup: mic active=\(listening)")
            #expect(!listening, "Use Esc to end the microphone session.")
            throw error
        }
    }
}
