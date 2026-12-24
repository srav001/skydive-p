import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import SkydiveCore

package enum Access: String, CaseIterable, Sendable {
    case accessibility, microphone, screen, input

    package static var perApp: Bool {
        if #available(macOS 27.3, *) { true } else { false }
    }

    package var name: String {
        switch self {
        case .accessibility: Self.perApp ? "App Control" : "Accessibility"
        case .microphone: "Microphone"
        case .screen: "Screen Recording"
        case .input: "Input Monitoring"
        }
    }

    package var granted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .screen: CGPreflightScreenCaptureAccess()
        case .input: CGPreflightListenEventAccess()
        }
    }

    // The 27.2 SDK lacks the target-key declaration. The 27.3 framework
    // accepts the same CFString, always with precisely one OS bundle ID.
    static func controlOptions(for app: App, prompt: Bool) throws -> [String: Any] {
        try Safety.checkApp(app)
        // The API also recognizes a special, non-bundle value for all
        // applications. Only an ordinary bundle identifier may flow here.
        guard app.bundle.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) })
        else { throw Guidance("I couldn’t verify this app’s identity.") }
        return ["AXTrustedCheckOptionTargetBundleIdentifier": app.bundle, "AXTrustedCheckOptionPrompt": prompt]
    }

    static func denied(_ app: App) -> Guidance {
        if perApp { return Guidance(control: app) }
        return Guidance("Allow Skydive in Privacy & Security → Accessibility.", permission: accessibility.name)
    }

    /// A request can put us in the + menu's Recently Requested section.
    /// The immediate result is a preflight, not the user's eventual decision.
    @MainActor @discardableResult package static func askForControl(of app: App) throws -> Bool {
        guard perApp else { return false }
        try DesktopSafety.checkSession()
        let options = try controlOptions(for: app, prompt: true)
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    package static func hasControl(of app: App) throws -> Bool {
        let options = try controlOptions(for: app, prompt: false)
        return perApp ? AXIsProcessTrustedWithOptions(options as CFDictionary) : AXIsProcessTrusted()
    }

    @MainActor package func request() async {
        switch self {
        case .accessibility:
            // A scoped request needs a specific user-selected target.
            guard !Self.perApp else { return }
            if !granted {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                return
            }
        case .screen:
            if !granted && CGRequestScreenCaptureAccess() { return }
        case .input:
            if !granted && CGRequestListenEventAccess() { return }
        }
        openSettings()
    }

    @MainActor package func openSettings() {
        let pane = switch self {
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .screen: "ScreenCapture"
        case .input: "ListenEvent"
        }
        let base = "x-apple.systempreferences:com.apple.preference.security"
        if let url = URL(string: base + "?Privacy_" + pane), !NSWorkspace.shared.open(url),
           let privacy = URL(string: base) {
            NSWorkspace.shared.open(privacy)
        }
    }
}

enum DesktopSafety {
    static var secureInput: Bool { IsSecureEventInputEnabled() }

    static func checkSession() throws {
        try Task.checkCancellation()
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true,
              session?["kCGSSessionOnConsoleKey"] as? Bool != false, !secureInput else {
            throw Guidance("Unlock your Mac or finish secure input first.")
        }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let promptOwners = ["SecurityAgent", "AuthorizationPromptService", "CoreAutha",
                            "UserNotificationCenter", "CoreServicesUIAgent", "loginwindow", "UniversalAccessAuthWarn"]
        for window in windows {
            guard let name = window[kCGWindowOwnerName as String] as? String, promptOwners.contains(name),
                  let size = window[kCGWindowBounds as String] as? [String: Double],
                  size["Width", default: 0] > 90, size["Height", default: 0] > 40,
                  window[kCGWindowAlpha as String] as? Double != 0 else { continue }
            throw Guidance("Finish the macOS permission or sign-in prompt first.")
        }
    }

    static func frontApp(expecting expected: App?, inspect: Bool = true, accepts: (App) -> Bool = { _ in true }) throws -> App {
        guard let running = NSWorkspace.shared.frontmostApplication,
              running.processIdentifier != getpid(), let app = ApplicationIndex.app(running) else {
            throw Guidance("Switch to the window you want to control.")
        }
        // A focus change isn't a reason to ask for access to a new app.
        guard expected?.matches(app) != false, accepts(app) else { throw NativeScreen.changed }
        if inspect { try requireControl(of: app) }
        else { try Safety.checkApp(app) }
        return app
    }

    static func requireControl(of app: App) throws {
        guard try Access.hasControl(of: app) else { throw Access.denied(app) }
    }
}
