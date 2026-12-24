import ApplicationServices
import SkydiveCore
import Testing
@testable import SkydiveMac

// Exercise both request shapes without sending a permissions request.
@Test func controlChecksAlwaysNameOnePermittedBundle() throws {
    let app = App("Fixture", bundle: "test.fixture", pid: 24)
    for prompt in [false, true] {
        let options = try Access.controlOptions(for: app, prompt: prompt)
        #expect(options.count == 2)
        #expect(options["AXTrustedCheckOptionTargetBundleIdentifier"] as? String == app.bundle)
        #expect(options["AXTrustedCheckOptionPrompt"] as? Bool == prompt)
        for bundle in ["", "*", "test.other/invalid", "one\ntwo", "com.apple.Terminal", "com.apple.Passwords", "com.apple.SecurityAgent"] {
            #expect(throws: Guidance.self) { try Access.controlOptions(for: App("Fixture", bundle: bundle), prompt: prompt) }
        }
    }
}

@Test func aSourceMayNotSwitchApplicationsOrProcessesDuringReview() {
    let active = App("Fixture", bundle: "test.fixture", pid: 31)
    #expect(App("Fixture", bundle: active.bundle).matches(active))
    #expect(active.matches(active))
    #expect(!active.matches(App("Fixture", bundle: active.bundle, pid: 32)))
    #expect(!active.matches(App("Fixture", bundle: "test.other", pid: active.pid)))
}

@Test func realControlDenialNeverFallsThroughToInput() throws {
    let app = App("Fixture", bundle: "test.fixture", pid: 24)
    let denied = Access.denied(app)
    #expect(throws: denied) { try AX.checked(.apiDisabled, in: app) }
    #expect(denied.controlTarget == (Access.perApp ? App(app.name, bundle: app.bundle) : nil))
    #expect(Guidance(denied.message, permission: denied.permission).controlTarget == nil)
    #expect(try AX.checked(.cannotComplete, in: app) == .cannotComplete)
    #expect(try AX.checked(.attributeUnsupported, in: app) == .attributeUnsupported)
    do {
        _ = try AX.checked(.apiDisabled, in: App("Protected", bundle: "com.apple.Passwords"))
        Issue.record("A protected app was accepted.")
    } catch let failure as Guidance {
        #expect(failure.permission == nil && failure.controlTarget == nil)
    }
}
