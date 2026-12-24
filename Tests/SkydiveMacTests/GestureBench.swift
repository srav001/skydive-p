import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem
import Testing
@testable import SkydiveMac

private struct Trace: Decodable {
    let id: String
    let sequence, expected: [String]

    struct Input {
        let type: CGEventType
        let key: Int64
        let flags: UInt64
    }

    func inputs() throws -> [Input] {
        let modifiers: [Character: (Int, Int32)] = [
            "C": (kVK_RightCommand, NX_DEVICERCMDKEYMASK | NX_COMMANDMASK),
            "O": (kVK_RightOption, NX_DEVICERALTKEYMASK | NX_ALTERNATEMASK),
            "L": (kVK_Command, NX_DEVICELCMDKEYMASK | NX_COMMANDMASK),
            "R": (kVK_RightControl, NX_DEVICERCTLKEYMASK | NX_CONTROLMASK),
            "S": (kVK_Shift, NX_DEVICELSHIFTKEYMASK | NX_SHIFTMASK)
        ]
        let others: [String: CGEventType] = ["click": .leftMouseDown, "key": .keyDown, "move": .mouseMoved, "scroll": .scrollWheel]
        var pressed = Set<Character>()
        return try sequence.map { key in
            var code = 0
            if let letter = key.last, let modifier = modifiers[letter] {
                if key.first == "+" { pressed.insert(letter) } else { pressed.remove(letter) }
                code = modifier.0
            }
            let flags = pressed.reduce(0) { $0 | modifiers[$1]!.1 }
            let type = code == 0 ? try #require(others[key]) : .flagsChanged
            return Input(type: type, key: Int64(code), flags: UInt64(flags))
        }
    }
}

/// Never installs a tap. Replay independently-authored physical traces both
/// with immediate and delayed delivery of the main-thread release.
@Test func activationTraces() throws {
    let path = ProcessInfo.processInfo.environment["SKYDIVE_GESTURE_FIXTURE"]
        ?? "Tests/SkydiveCoreTests/Fixtures/activation.json"
    let traces = try JSONDecoder().decode([Trace].self, from: Data(contentsOf: URL(filePath: path)))
    var times = [Double]()
    for trace in traces {
        let events = try trace.inputs()
        for delayed in [true, false] {
            var result = [String]()
            var state = GestureState(trigger: .instant)
            let start = ContinuousClock.now
            for e in events {
                if e.type != .flagsChanged && !state.needsInput { continue }
                switch state.accept(e.type, key: e.key, flags: e.flags) {
                case .down: result.append("start"); state.working = true
                case .chord: result.append("abort")
                case .up:
                    if !delayed, let release = state.pendingRelease { state.deliveredRelease(release) }
                    result.append("finish")
                case .takeover: result.append("takeover")
                case .escape, nil: break
                }
            }
            times.append((ContinuousClock.now - start) / .microseconds(1))
            #expect(result == trace.expected, "\(trace.id) delayed: \(delayed)")
        }
    }
    try #require(!times.isEmpty)
    times.sort()
    print("GESTURE traces=\(traces.count) passes=\(times.count) p50=\(times[times.count / 2]) p95=\(times[Int(ceil(Double(times.count)*0.95))-1]) µs per simulated sequence")
}
