import Foundation
import Testing
import SkydiveCore
@testable import SkydiveMac

@Test func resolvesStockApps() async throws {
    let apps = ApplicationIndex()
    #expect(try await apps.resolve("Calculator")?.bundle == "com.apple.calculator")
    #expect(try await apps.resolve("TextEdit")?.bundle == "com.apple.TextEdit")
    #expect(try await apps.resolve("/bin/sh") == nil)
    #expect(try await apps.resolve("not-a-real-app-9971") == nil)
}

@Test func browserPreference() async throws {
    let apps = ApplicationIndex()
    let ardia = try await apps.resolve("Ardia")
    #expect(try await apps.resolve("Chrome") == ardia)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_INDEX_BENCH"] == "1"))
func savedAppLookupLatency() async throws {
    let apps = ApplicationIndex()
    var times = [Double]()
    for _ in 0..<25 {
        let start = ContinuousClock.now
        let matches = try await apps.resolveCurrent(["Calculator", "Skydive Synthetic 79", "TextEdit"])
        times.append((ContinuousClock.now - start) / .milliseconds(1))
        #expect(matches.count == 3)
        #expect(matches[0]?.bundle == "com.apple.calculator")
        #expect(matches[1] == nil)
        #expect(matches[2]?.bundle == "com.apple.TextEdit")
    }
    let first = times[0]
    times.sort()
    print("INDEX first=\(first) p50=\(times[12]) p95=\(times[23]) ms fresh identity+collision checks")
}

@Test func savedAppLookupSeesChangesAfterWarming() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let apps = ApplicationIndex(roots: [root])
    let primary = root.appendingPathComponent("Synthetic Fixture.app/Contents/Info.plist")
    let second = root.appendingPathComponent("Utilities/Synthetic Extra.app/Contents/Info.plist")
    let alternate = primary.deletingLastPathComponent().appendingPathComponent("Info-macos.plist")

    func write(_ url: URL, bundle: String, display: String, atomically: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundle, "CFBundleDisplayName": display
        ], format: .xml, options: 0)
        try data.write(to: url, options: atomically ? .atomic : [])
    }

    let primaryID = "example.synthetic.app"
    let replacementID = "example.synthetic.new"
    let names = ["Synthetic Fixture", "Fixture Alias A", "Fixture Alias B"]
    #expect(try await apps.resolveCurrent(names) == [nil, nil, nil])

    try write(primary, bundle: primaryID, display: "Fixture Alias A")
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [primaryID, primaryID, nil])
    let originalDate = try #require(primary.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    try write(primary, bundle: primaryID, display: "Fixture Alias B", atomically: false)
    try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: primary.path)
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [primaryID, nil, primaryID])

    try write(second, bundle: replacementID, display: "Synthetic Fixture")
    await #expect(throws: Guidance.self) { try await apps.resolveCurrent(names) }
    try write(second, bundle: primaryID, display: "Synthetic Extra")
    await #expect(throws: Guidance.self) { try await apps.resolveCurrent(names) }
    try FileManager.default.removeItem(at: second)
    let link = root.appendingPathComponent("Utilities/Synthetic Fixture.app")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Synthetic Fixture.app"))
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [primaryID, nil, primaryID])

    try write(alternate, bundle: replacementID, display: "Fixture Alias A")
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [replacementID, replacementID, nil])
    try FileManager.default.removeItem(at: alternate)
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [primaryID, nil, primaryID])

    try write(primary, bundle: replacementID, display: "Fixture Alias A")
    #expect(try await apps.resolveCurrent(names).map { $0?.bundle } == [replacementID, replacementID, nil])
    try FileManager.default.removeItem(at: primary)
    #expect(try await apps.resolveCurrent(names) == [nil, nil, nil])
}
