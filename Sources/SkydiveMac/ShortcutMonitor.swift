import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem
import Synchronization

package enum Trigger: String, CaseIterable, Sendable {
    case command = "Right Command", control = "Right Control", instant = "Right ⌥ + Right ⌘", none = "Off"

    var code: Int64 { self == .command ? 54 : 62 }
    var bit: UInt64 { self == .command ? 0x10 : 0x2000 }
}

package enum Gesture: Equatable, Sendable {
    case down, up, chord, escape, takeover
}

/// The hotkey never suppresses or stores input. No key or mouse callbacks
/// while idle, except while disambiguating the modifier from a normal shortcut.
struct GestureState {
    private enum ChordPhase {
        case ready, primed(UInt64), locked, draining(UInt64)
    }

    private static let rightOption = UInt64(NX_DEVICERALTKEYMASK)
    private static let rightCommand = UInt64(NX_DEVICERCMDKEYMASK)
    private static let pairMask = rightOption | rightCommand
    private static let modifiers = UInt64(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK
        | NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK | NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK
        | NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK | NX_DEVICE_ALPHASHIFT_STATELESS_MASK
        | NX_ALPHASHIFTMASK | NX_ALPHASHIFT_STATELESS_MASK | NX_SHIFTMASK | NX_CONTROLMASK
        | NX_ALTERNATEMASK | NX_COMMANDMASK | NX_HELPMASK | NX_SECONDARYFNMASK)

    var trigger: Trigger {
        didSet {
            guard trigger != oldValue else { return }
            triggerRevision &+= 1
            held = false
            resetInstant()
        }
    }
    private(set) var triggerRevision: UInt64 = 0
    var held = false
    var open = false
    var working = false
    var watchingChat = false
    private var chordPhase: ChordPhase = .ready
    private var pair: UInt64 = 0
    private var releaseSequence: UInt64 = 0
    private(set) var pendingRelease: UInt64?
    var needsInput: Bool { held || open || working || pendingRelease != nil }

    init(trigger: Trigger = .command, held: Bool = false, open: Bool = false, working: Bool = false) {
        self.trigger = trigger
        self.held = held
        self.open = open
        self.working = working
    }

    private mutating func resetInstant() {
        chordPhase = pair == 0 ? .ready : .locked
        pendingRelease = nil
    }

    mutating func deliveredRelease(_ sequence: UInt64) {
        if pendingRelease == sequence { pendingRelease = nil }
    }

    /// Disabling our own idle tap also delivers a notification, possibly
    /// after the next tap or panel has already enabled it again.
    mutating func lostInput(_ reason: CGEventType, flagsOn: Bool, inputOn: Bool) -> Bool {
        guard reason == .tapDisabledByTimeout || !flagsOn || (needsInput && !inputOn) else { return false }
        let interrupted = needsInput
        if interrupted { triggerRevision &+= 1 }
        held = false
        working = false
        resetInstant()
        return interrupted
    }

    mutating func accept(_ type: CGEventType, key: Int64, flags: UInt64) -> Gesture? {
        if trigger != .instant {
            switch type {
            case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp: return nil
            default: break
            }
        }
        let priorPair = pair
        if type == .flagsChanged { pair = flags & Self.pairMask }
        if open, !(held && trigger == .instant), type == .keyDown,
           key == 53 || (key == 47 && flags & CGEventFlags.maskCommand.rawValue != 0) {
            held = false
            working = false
            resetInstant()
            return .escape
        }
        if type == .flagsChanged, trigger == .instant {
            let side = switch key {
            case Int64(kVK_RightOption): Self.rightOption
            case Int64(kVK_RightCommand): Self.rightCommand
            default: UInt64(0)
            }
            var allowed = pair
            if pair & Self.rightOption != 0 { allowed |= CGEventFlags.maskAlternate.rawValue }
            if pair & Self.rightCommand != 0 { allowed |= CGEventFlags.maskCommand.rawValue }
            let clean = flags & Self.modifiers & ~allowed == 0
            if held, side != 0, clean {
                if pair == Self.pairMask { return nil } // Duplicate flags for a held component.
                if pair & side == 0 {
                    held = false
                    chordPhase = .draining(Self.pairMask ^ side)
                    // Protect the window before the main-thread release starts transcription.
                    releaseSequence &+= 1
                    pendingRelease = releaseSequence
                    return .up
                }
            }
            if !held {
                if case .draining(let trailing) = chordPhase, side == trailing, pair == 0, clean {
                    chordPhase = .ready
                    return nil
                }
                if side != 0, pair == priorPair, clean {
                    return nil // A repeated snapshot is not new input.
                }
                switch chordPhase {
                case .ready where side != 0 && pair == side && priorPair == 0 && clean:
                    chordPhase = .primed(side)
                case .primed(let first) where side == (Self.pairMask ^ first) && priorPair == first
                                                && pair == Self.pairMask && clean:
                    chordPhase = .locked
                    held = true
                    working = false
                    pendingRelease = nil
                    return .down
                default:
                    if pair == 0 { chordPhase = .ready }
                    else if !clean || pair == Self.pairMask { chordPhase = .locked }
                }
            }
        } else if type == .flagsChanged && trigger != .none && key == trigger.code {
            if held && flags & trigger.bit == 0 {
                held = false
                return .up
            }
            let modifiers: UInt64 = 0x207f | CGEventFlags.maskSecondaryFn.rawValue
            if !held, flags & modifiers == trigger.bit {
                held = true
                working = false
                return .down
            }
        }
        // Control-scroll, middle clicks and drags are intentional chords too.
        if held {
            // The user can point while speaking. Releasing the trigger
            // takes effect here, before the main thread begins decoding.
            if type == .mouseMoved { return nil }
            held = false
            working = false
            resetInstant()
            return .chord
        }
        // A modifier can start a shortcut or change the meaning of a click.
        // Stop on that first input, not on the next key or mouse button.
        if working || pendingRelease != nil || (watchingChat && type != .mouseMoved) {
            working = false
            watchingChat = false
            pendingRelease = nil
            return .takeover
        }
        return nil
    }
}

/// The monitor thread is owned for the process lifetime. The C callback has
/// no reference to a window; each state transition dispatches one small event.
package final class ShortcutMonitor: Sendable {
    private struct Ports: @unchecked Sendable {
        let flags: CFMachPort
        let input: CFMachPort
    }
    private struct State {
        var gestures = GestureState()
        var ports: Ports?
        var starting = false

        // The one writer for the intermittent tap. Each disable enqueues
        // a notification, even when the tap is already off.
        func syncInput(from enabled: Bool) {
            guard enabled != gestures.needsInput, let ports else { return }
            CGEvent.tapEnable(tap: ports.input, enable: gestures.needsInput)
        }

        mutating func update<T>(_ body: (inout GestureState) -> T) -> T {
            let before = gestures.needsInput
            defer { syncInput(from: before) }
            return body(&gestures)
        }
    }

    private let state = Mutex(State())
    private let fence: InputFence
    private let handle: @MainActor @Sendable (Gesture) -> Void

    package init(fence: InputFence, handle: @escaping @MainActor @Sendable (Gesture) -> Void) {
        self.fence = fence
        self.handle = handle
    }

    package var running: Bool {
        state.withLock { state in
            guard let ports = state.ports, CGEvent.tapIsEnabled(tap: ports.flags) else { return false }
            return !state.gestures.needsInput || CGEvent.tapIsEnabled(tap: ports.input)
        }
    }

    package var holding: Bool { state.withLock { $0.gestures.held } }

    package func configure(trigger: Trigger, open: Bool, working: Bool, watchingChat: Bool = false) {
        state.withLock {
            $0.update { gestures in
                gestures.trigger = trigger
                gestures.open = open
                gestures.working = working
                gestures.watchingChat = watchingChat
            }
        }
    }

    package func start() {
        guard CGPreflightListenEventAccess(), state.withLock({ s in
            if s.ports != nil || s.starting { return false }
            s.starting = true
            return true
        }) else { return }
        let thread = Thread { [self] in run() }
        thread.qualityOfService = .userInteractive
        thread.name = "Skydive control"
        thread.start()
    }

    private func run() {
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context { Unmanaged<ShortcutMonitor>.fromOpaque(context).takeUnretainedValue().receive(type, event) }
            return Unmanaged.passUnretained(event)
        }
        func make(_ events: [CGEventType]) -> CFMachPort? {
            CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                              eventsOfInterest: events.reduce(0) { $0 | (1 << $1.rawValue) },
                              callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        guard let flags = make([.flagsChanged]),
              let input = make([.keyDown, .keyUp, .mouseMoved,
                                .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]) else {
            state.withLock { $0.starting = false }
            return
        }
        for port in [flags, input] {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        }
        state.withLock { s in
            s.starting = false
            s.ports = Ports(flags: flags, input: input)
            s.syncInput(from: CGEvent.tapIsEnabled(tap: input))
        }
        CFRunLoopRun()
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            state.withLock { s in
                guard let ports = s.ports else { return }
                let flags = CGEvent.tapIsEnabled(tap: ports.flags)
                let input = CGEvent.tapIsEnabled(tap: ports.input)
                if s.gestures.lostInput(type, flagsOn: flags, inputOn: input) {
                    fence.interrupt { [handle] in handle(.escape) }
                }
                if !flags { CGEvent.tapEnable(tap: ports.flags, enable: true) }
                s.syncInput(from: input)
            }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != InputFence.marker else { return }
        let transition = state.withLock { s in
            s.update { gestures -> (Gesture, UInt64, UInt64?)? in
                guard let outcome = gestures.accept(type, key: event.getIntegerValueField(.keyboardEventKeycode),
                                                    flags: event.flags.rawValue) else { return nil }
                return (outcome, gestures.triggerRevision, outcome == .up ? gestures.pendingRelease : nil)
            }
        }
        guard let (outcome, revision, release) = transition else { return }
        let notify: @MainActor @Sendable () -> Void = { [self] in
            if outcome == .down || outcome == .up || outcome == .chord {
                guard state.withLock({ $0.gestures.triggerRevision == revision }) else { return }
            }
            handle(outcome)
            if let release { state.withLock { $0.update { $0.deliveredRelease(release) } } }
        }
        switch outcome {
        case .takeover, .down, .escape: fence.interrupt(andNotify: notify)
        default: DispatchQueue.main.async(execute: notify)
        }
    }
}
