import AppKit
import SkydiveCore
import SkydiveMac
import SkydiveSpeech

@main
@MainActor
enum SkydiveApp {
    static func main() {
        // Helpers and shaders load lazily. A rebuild must not swap a new
        // bundle under this process, including during an offline self-check.
        let binary = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let lease = open(binary, O_RDONLY | O_SHLOCK | O_NONBLOCK | O_CLOEXEC)
        guard lease >= 0 else {
            FileHandle.standardError.write(Data("Cannot open Skydive: \(String(cString: strerror(errno)))\n".utf8))
            exit(EXIT_FAILURE)
        }
        defer { close(lease) }
        // Launch via Launch Services so macOS checks this app, not a shell.
        // Status only: no device access, target names, requests or event taps.
        if CommandLine.arguments.dropFirst().elementsEqual(["--permission-status"]) {
            let prefs = Preferences()
            prefs.refreshPermissions()
            for access in Access.allCases {
                print("\(access.name): \(prefs.granted.contains(access) ? "allowed" : "not allowed")")
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--self-check" {
            Task {
                do { try await selfCheck(); exit(EXIT_SUCCESS) }
                catch {
                    FileHandle.standardError.write(Data("Self-check failed: \(error.localizedDescription)\n".utf8))
                    exit(EXIT_FAILURE)
                }
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = AppController(saved: SavedItems(url: SavedItems.defaultURL))
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }

    /// Verify the actual signed bundle, including its Metal resources and
    /// dynamically loaded runtimes, without opening any devices or other apps.
    private static func selfCheck() async throws {
        let fixtures = Array(CommandLine.arguments.dropFirst(2))
        guard fixtures.isEmpty || fixtures.count == 2 else {
            throw Guidance("Usage: --self-check [test-speech.aiff test-window.png]")
        }
        let speech = SpeechInput()
        let start = ContinuousClock.now
        try await speech.prepareSpeechModel()
        print("Cohere Nano ready in \(start.duration(to: .now))")
        if let path = fixtures.first {
            let words = try await SpeechInput.transcribeFixture(URL(filePath: path)).words
            guard words == "open notes" else { throw Guidance("Synthetic speech didn't match.") }
            print("Synthetic speech transcribed.")
        }
        let brain = LocalIntelligence()
        let setup = ContinuousClock.now
        let textReaderReady = try await brain.prepareOnce()
        print("Gemma ready in \(setup.duration(to: .now))")
        let options = ["Edit", "Copy", "Print", "Help"].enumerated().map { Control($0.offset, role: "AXButton", label: $0.element) }
        let pick = ContinuousClock.now
        let answer = try await brain.select("Print the document", in: "Editor", among: options)
        guard answer.index == 2 else { throw Guidance("The synthetic screen test did not match.") }
        print("Synthetic control selected in \(pick.duration(to: .now))")
        if !textReaderReady { try await brain.prepare() }
        print("Local text recognition ready in \(setup.duration(to: .now))")
        if let path = fixtures.last {
            let image = try Data(contentsOf: URL(filePath: path))
            let screen = Screen(app: App("Field Recorder", bundle: "test.recorder"))
            let switches = try await brain.answer("Which of the three switches is off?", image: image, screen: screen)
            guard switches == "Off: Automatic gain" else { throw Guidance("Synthetic switch check didn't match.") }
            let answer = try await brain.answer("What is the sample rate?", image: image, screen: screen)
            guard ["48,000", "48000", "48 khz"].contains(where: { answer.lowercased().contains($0) }) else {
                throw Guidance("Synthetic image answer didn't match.")
            }
            print("Synthetic switch positions and image answer verified.")
            let task = "In Finder, select all then copy the selection"
            let workflow = try await brain.classify(task, in: "Finder")
            guard workflow?.commands(for: task, active: "Finder") == [.key(.selectAll), .key(.copy)] else {
                throw Guidance("The local workflow check didn't match.")
            }
            print("Synthetic workflow validated without dispatching input.")
        }
        await brain.releaseIfIdle()
        print("Offline self-check passed.")
    }
}
