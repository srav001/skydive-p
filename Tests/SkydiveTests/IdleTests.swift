import AppKit
import Darwin
import Foundation
import SkydiveCore
import SkydiveMac
import Testing
@testable import Skydive

/// NSProcessInfo posted a real thermal notification on a user-interactive
/// worker. Use private centers to exercise the same selectors without changing
/// the Mac's power state, starting the app, or accessing any devices.
@MainActor
@Test(.timeLimit(.minutes(1)))
func systemNotificationsHopFromThePostingThread() async {
    let process = NotificationCenter()
    let workspace = NotificationCenter()
    let fence = InputFence()
    let (events, sink) = AsyncStream<Bool>.makeStream()
    var stops = 0
    let observer = SystemNotifications(process: process, workspace: workspace, fence: fence) {
        MainActor.preconditionIsolated()
        sink.yield(true)
    } stop: {
        MainActor.preconditionIsolated()
        stops += 1
        sink.yield(false)
    }
    defer { sink.finish(); withExtendedLifetime(observer) {} }
    workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(stops == 1)
    let power = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
    let sleep = [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                 NSWorkspace.sessionDidResignActiveNotification]
    DispatchQueue.global(qos: .userInteractive).async {
        for _ in 0..<32 {
            for name in power { process.post(name: name, object: nil) }
            for name in sleep { workspace.post(name: name, object: nil) }
        }
    }
    var results = [Bool]()
    for await event in events.prefix(161) { results.append(event) }
    #expect(results.first == false)
    #expect(results.dropFirst().elementsEqual(Array(repeating: [true, true, false, false, false], count: 32).joined()))
    #expect(stops == 97)
    #expect(fence.arm())
}

/// Opt in to a ten-minute resource check. Construct the real controller and
/// prime both engines, but do not register any event taps or devices.
/// SKYDIVE_IDLE_UI=1 also renders and closes synthetic UI before sampling.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_IDLE_BENCH"] == "1"))
func idleAfterInference() async throws {
    let exe = URL(filePath: ProcessInfo.processInfo.environment["SKYDIVE_TEST_ENGINE"] ?? ".build/release/SkydiveEngine")
    let app = AppController(brain: LocalIntelligence(executable: exe))
    defer { withExtendedLifetime(app) {} }
    try record("cold")
    if ProcessInfo.processInfo.environment["SKYDIVE_IDLE_UI"] == "1" {
        try await exerciseUI()
        try record("ui-closed")
    }
    try await app.speech.prepareSpeechModel()
    try record("speech-primed")
    try await app.brain.prepare()
    let controls = ["Undo", "Export", "Close"].enumerated().map { Control($0.offset, role: "AXButton", label: $0.element) }
    let pick = try await app.brain.select("Export this image", in: "Preview", among: controls)
    #expect(pick.index == 1)
    await app.brain.forgetScreen()
    try record("model-active")
    let start = ContinuousClock.now
    let cpu = cpuTime()
    for delay in [105, 135, 300, 600] {
        try await Task.sleep(until: start + .seconds(delay), clock: .continuous)
        try record("t=\(delay)s", cpu: (cpuTime() - cpu) * 100 / ((ContinuousClock.now - start) / .seconds(1)))
    }
    try await app.brain.prepare()
    try record("reloaded")
    await app.brain.releaseIfIdle()
    try record("explicit-release")
}

@MainActor
private func exerciseUI() async throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let suite = "test.idle.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    let settings = SettingsView(settings: prefs) { _ in }
    let window = NSWindow(contentRect: settings.bounds, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.contentView = settings
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.center()
    window.orderFrontRegardless()
    defer { window.close() }
    let panel = CommandPanel()
    defer { panel.hide() }
    panel.present(BarState(content: .listening))
    panel.updateLevel(0.05)
    try await Task.sleep(for: .milliseconds(500))
    prefs.welcomed = true
    let example = Proposal(.key(.new), on: Screen(app: App("Notes", bundle: "test.notes")))
    panel.present(BarState(content: .task(.reviewing(example, .app)), plan: ["New note", "Type “Example”"]))
    try await Task.sleep(for: .milliseconds(500))
    #expect(!window.isKeyWindow && !panel.typing)
}

private func cpuTime() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

private func record(_ stage: String, cpu: Double = 0) throws {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    try #require(result == KERN_SUCCESS)
    var children = [pid_t](repeating: 0, count: 8)
    let capacity = Int32(children.count * MemoryLayout<pid_t>.stride)
    let n = proc_listchildpids(getpid(), &children, capacity)
    try #require(n >= 0)
    var footprint = info.phys_footprint, resident = info.resident_size
    for child in children where child > 0 {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(child, RUSAGE_INFO_V4, $0) }
        }
        try #require(status == 0)
        footprint += usage.ri_phys_footprint
        resident += usage.ri_resident_size
    }
    let line = String(format: "IDLE %@ children=%d footprint=%.1f MiB resident=%.1f MiB parent-cpu=%.4f%%\n",
                      stage, n, Double(footprint) / 1_048_576, Double(resident) / 1_048_576, cpu)
    FileHandle.standardOutput.write(Data(line.utf8))
    if ["model-active", "t=105s", "reloaded"].contains(stage) { #expect(n > 0) }
    else { #expect(n == 0) }
}
