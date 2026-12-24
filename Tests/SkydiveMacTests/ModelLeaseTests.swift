import Foundation
import Synchronization
import Testing
import SkydiveCore
import SkydiveGemma
@testable import SkydiveMac

/// Deliberately let the client actor re-enter while the transport owns
/// a long load. There is no process, model, file, or screen in these tests.
private actor Probe: InferenceService {
    private(set) var events = [String]()
    var hold: String?
    init(holding: String? = nil) { hold = holding }

    func resume() { hold = nil }
    func release() { events.append("unload") }

    func wait(for event: String) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !events.contains(event), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(1)) }
        try #require(events.contains(event))
    }

    func call(_ job: Inquiry) async throws -> Reply {
        let name: String
        switch job {
        case .loadWeights: name = "weights"
        case .prepareImages: name = "blank"
        case .answer: name = "answer"
        default: throw Guidance("Unexpected work")
        }
        events.append(name)
        do {
            while hold == name { try await Task.sleep(for: .milliseconds(2)) }
            try Task.checkCancellation()
        } catch {
            events.append("interrupted")
            throw error
        }
        return name == "answer" ? .answer("Local answer") : .ready
    }
}

private let screen = Screen(app: App("Map", bundle: "test.Map"))

@Test func speculativeWorkMustBeEligibleAtEachStage() async throws {
    let gate = Mutex(false)
    let service = Probe(holding: "weights")
    let brain = LocalIntelligence(model: service)
    await brain.primeIfCold(lease: .zero, eligible: { gate.withLock { $0 } })
    #expect(await service.events.isEmpty)
    gate.withLock { $0 = true }
    let task = Task { await brain.primeIfCold(lease: .zero, eligible: { gate.withLock { $0 } }) }
    try await service.wait(for: "weights")
    gate.withLock { $0 = false }
    await service.resume()
    await task.value
    #expect(await service.events == ["weights", "unload"])
}

@Test(arguments: ["weights", "blank"])
func aDismissedDraftCannotKillForegroundInference(holding: String) async throws {
    let service = Probe(holding: holding)
    let brain = LocalIntelligence(model: service)
    let draft = Task { await brain.primeIfCold(lease: .zero, eligible: { true }) }
    try await service.wait(for: holding)
    let response = try await brain.answer("What’s visible?", image: nil, screen: screen)
    #expect(response == "Local answer")
    draft.cancel()
    await service.resume()
    await draft.value
    let expected = holding == "weights" ? ["weights", "answer"] : ["weights", "blank", "answer"]
    #expect(await service.events == expected)
    await brain.releaseIfIdle()
    #expect(await service.events == expected + ["unload"])
}

@Test func memoryWarningOutlivesEachVisualModelLease() async throws {
    let service = Probe()
    let brain = LocalIntelligence(model: service)
    await brain.setMemoryPressure(true)
    await brain.primeIfCold(lease: .zero, eligible: { true })
    #expect(await service.events == ["unload"])
    let answer = try await brain.answer("What’s visible?", image: nil, screen: screen)
    #expect(answer == "Local answer")
    for _ in 0..<100 where await service.events.count < 3 {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await service.events == ["unload", "answer", "unload"])
    await brain.setMemoryPressure(false)
    await brain.primeIfCold(lease: .zero, eligible: { true })
    #expect(await service.events.suffix(3) == ["weights", "blank", "unload"])
}

@Test(arguments: [true, false])
func pressureOrDismissalCancelsOnlySpeculation(pressure: Bool) async throws {
    let service = Probe(holding: "weights")
    let brain = LocalIntelligence(model: service)
    let draft = Task { await brain.primeIfCold(lease: .zero, eligible: { true }) }
    try await service.wait(for: "weights")
    if pressure { await brain.releaseIfIdle() } else { draft.cancel() }
    try await service.wait(for: "interrupted")
    await draft.value
    #expect(await service.events == ["weights", "interrupted", "unload"])
}

@Test func pressureDuringForegroundWorkWaitsForTheAnswer() async throws {
    let service = Probe(holding: "answer")
    let brain = LocalIntelligence(model: service)
    let response = Task { try await brain.answer("Any addresses?", image: nil, screen: screen) }
    try await service.wait(for: "answer")
    await brain.releaseIfIdle()
    #expect(await service.events == ["answer"])
    await service.resume()
    #expect(try await response.value == "Local answer")
    try await service.wait(for: "unload")
    #expect(await service.events == ["answer", "unload"])
}

@Test func anUnclaimedLeaseReleasesAfterOnlyOneWarmup() async throws {
    let service = Probe()
    let brain = LocalIntelligence(model: service)
    let task = Task { await brain.primeIfCold(lease: .milliseconds(100), eligible: { true }) }
    try await service.wait(for: "blank")
    await brain.primeIfCold(lease: .zero, eligible: { true })
    await task.value
    #expect(await service.events == ["weights", "blank", "unload"])
}
