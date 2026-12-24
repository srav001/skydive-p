import AppKit
import Carbon.HIToolbox
import SkydiveCore
import Synchronization

/// Invalidated synchronously by physical input, independently of main-thread
/// UI work. No event payloads or pressed keys are recorded.
package final class InputFence: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var armed = false
        var pendingInterrupts = 0
    }
    private let state = Mutex(State())
    package init() {}

    /// A new explicit request or review, never a driver callback, arms input.
    /// An interrupt that races *before* Input.init must also prevent dispatch.
    @discardableResult package func arm() -> Bool {
        state.withLock {
            guard $0.pendingInterrupts == 0 else { return false }
            $0.generation &+= 1
            $0.armed = true
            return true
        }
    }
    package func interrupt() { state.withLock { $0.armed = false } }

    /// A completed transcription can reach the main actor before a physical
    /// interruption already seen on the monitor thread. Neither it nor an
    /// old queued approval may rearm input during that interval.
    package func interrupt(andNotify handler: @escaping @MainActor @Sendable () -> Void) {
        state.withLock { $0.armed = false; $0.pendingInterrupts += 1 }
        DispatchQueue.main.async { [self] in
            state.withLock { $0.pendingInterrupts -= 1 }
            handler()
        }
    }
    var token: UInt64? { state.withLock { $0.armed ? $0.generation : nil } }
    package static let marker: Int64 = Int64.random(in: 1...Int64.max)
}

/// Lives for exactly one authorized operation. Paired key/button releases are
/// always sent, including when a user takes over mid-drag.
struct Input {
    private let screen: NativeScreen
    private let fence: InputFence
    private let token: UInt64
    private let source: CGEventSource
    private var app: App { screen.app }

    init(screen: NativeScreen, fence: InputFence) throws {
        self.screen = screen
        self.fence = fence
        guard let ticket = fence.token else { throw CancellationError() }
        token = ticket
        guard let source = CGEventSource(stateID: .privateState) else { throw Self.unavailable }
        self.source = source
    }

    static let unavailable = Guidance("macOS couldn’t prepare this input. Check the target window and try again.")
    static let covered = Guidance("The target is covered or moved. Bring the intended window to the front.")

    // Valid even after a successful command has changed the active window.
    func checkFence() throws {
        try Task.checkCancellation()
        guard token == fence.token else { throw CancellationError() }
        guard Access.input.granted else {
            throw Guidance("Input Monitoring is off. Skydive stopped because it can’t detect when you take over.",
                           permission: Access.input.name)
        }
        guard !DesktopSafety.secureInput else { throw Guidance("Finish secure input first.") }
    }

    func check(requireFocus: Bool = false, continuingGesture: Bool = false) throws {
        try screen.validateWindow(requireFocus: requireFocus, continuingGesture: continuingGesture)
        try checkFence()
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: InputFence.marker)
        event.postToPid(app.pid)
    }

    func press(_ key: Shortcut, beforePosting: () throws -> Bool) throws {
        let (code, modifiers) = key.binding
        let keys = modifiers + [code]
        let downs = keys.compactMap { CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode($0), keyDown: true) }
        let ups = keys.reversed().compactMap { CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode($0), keyDown: false) }
        guard downs.count == keys.count, ups.count == keys.count else { throw Self.unavailable }
        var flags: CGEventFlags = []
        for (k, event) in zip(keys, downs) {
            flags.formUnion(Self.flag(k))
            event.flags = flags
        }
        for (k, event) in zip(keys.reversed(), ups) {
            flags.subtract(Self.flag(k))
            event.flags = flags
        }
        try check(requireFocus: true)
        guard try beforePosting() else { return }
        // A pasteboard provider or an accessibility query can yield to an
        // app dialog. Re-check the actual destination, not just the fence.
        try check(requireFocus: true)
        try screen.reviewedInput?.validate(screen)
        if key == .duplicate, screen.reviewedFile?.matches(FinderSelection.capture(screen)) != true {
            throw NativeScreen.changed
        }
        if key == .paste, NSPasteboard.general.changeCount != screen.pasteRevision {
            throw Guidance("The clipboard changed. Check it and try again.")
        }
        try checkFence()
        downs.forEach(post)
        ups.forEach(post)
    }

    private static func flag(_ code: Int) -> CGEventFlags {
        switch code {
        case kVK_Command: .maskCommand
        case kVK_Shift: .maskShift
        case kVK_Control: .maskControl
        default: []
        }
    }

    /// CGEvent's Unicode payload is limited. Never split a UTF-16 surrogate pair.
    static func chunks(_ text: String) -> [[UInt16]] {
        var chunks = [[UInt16]]()
        var part = [UInt16]()
        for scalar in text.unicodeScalars {
            if part.count + scalar.utf16.count > 20 {
                chunks.append(part)
                part.removeAll(keepingCapacity: true)
            }
            part.append(contentsOf: scalar.utf16)
        }
        if !part.isEmpty { chunks.append(part) }
        return chunks
    }

    /// The web process may acknowledge a focus or selection request before
    /// the browser publishes the result. Set once, then wait for the exact
    /// field and range. Never inject a click or Command-A as a fallback.
    nonisolated(nonsending) func prepareText(_ field: AXUIElement, replace: Bool) async throws {
        func focused() -> Bool { NativeScreen.same(field, AX.element(screen.root, kAXFocusedUIElementAttribute)) }
        nonisolated(nonsending) func apply(_ key: String, _ value: CFTypeRef, failure: String,
                                          confirmed: () -> Bool) async throws {
            try checkFence()
            guard try AX.set(field, key, value, in: app) == .success else { throw Guidance(failure) }
            let deadline = ContinuousClock.now + .milliseconds(300)
            while !confirmed() {
                guard .now < deadline else { throw Guidance(failure) }
                try await Task.sleep(for: .milliseconds(6))
                try check()
            }
        }
        if !focused() {
            try check(requireFocus: true)
            try await apply(kAXFocusedAttribute, kCFBooleanTrue, failure: "Click the intended text field first.", confirmed: focused)
        }
        guard replace else { return }
        guard let length = Insertion.length(field), length >= 0, let current = Insertion.selection(field) else {
            throw Guidance("I couldn’t verify this text selection. I left the text unchanged.")
        }
        if current.location == 0, current.length == length { return }
        var all = CFRange(location: 0, length: length)
        try check()
        guard focused(), !AX.isSecure(field), let value = AXValueCreate(.cfRange, &all) else { throw NativeScreen.changed }
        try await apply(kAXSelectedTextRangeAttribute, value, failure: "I couldn’t select the existing text. I left it unchanged.") {
            guard focused(), let range = Insertion.selection(field) else { return false }
            return range.location == 0 && range.length == length
        }
    }

    func type(_ text: String, into field: AXUIElement, beforePosting: () throws -> Void,
              verifyPrefix: (String) throws -> Void) throws {
        var sent = ""
        for (index, part) in Self.chunks(text).enumerated() {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { throw Self.unavailable }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
            up.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
            try check(continuingGesture: index > 0)
            guard NativeScreen.same(field, AX.element(screen.root, kAXFocusedUIElementAttribute)), !AX.isSecure(field) else {
                throw NativeScreen.changed
            }
            if index == 0 { try beforePosting() }
            else {
                try verifyPrefix(sent)
                try check(continuingGesture: true)
            }
            try checkFence()
            post(down)
            post(up)
            sent += String(decoding: part, as: UTF16.self)
        }
    }

    /// Pid-directed Quartz mouse events alone have window number zero. AppKit
    /// needs both the exact reviewed window and a top-down point in that window.
    /// Don't send a global event or move the user's system cursor to compensate.
    private struct Route {
        let id: Int
        let bounds: CGRect

        func event(_ type: NSEvent.EventType, at point: CGPoint, count: Int = 1) throws -> CGEvent {
            guard bounds.contains(point) else { throw Input.covered }
            let local = CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
            // NSEvent converts the supplied point into a flipped CGEvent on
            // the primary display. Setting location afterwards loses routing.
            let cocoa = CGPoint(x: local.x, y: CGDisplayBounds(CGMainDisplayID()).height - local.y)
            guard let event = NSEvent.mouseEvent(with: type, location: cocoa, modifierFlags: [],
                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: id, context: nil,
                      eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1)?.cgEvent,
                  abs(event.location.x - local.x) < 1, abs(event.location.y - local.y) < 1 else { throw Input.unavailable }
            return event
        }
    }

    private func route() throws -> Route {
        let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let matches = (visible as? [[String: Any]] ?? []).compactMap { row -> Route? in
            guard row[kCGWindowOwnerPID as String] as? Int32 == app.pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let rect = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: rect as CFDictionary),
                  frame == screen.bounds, let id = row[kCGWindowNumber as String] as? Int else { return nil }
            return Route(id: id, bounds: frame)
        }
        guard matches.count == 1, let route = matches.first else { throw Self.covered }
        return route
    }

    func scroll(_ direction: Direction, points: Int64, at point: CGPoint, over hit: AXUIElement) throws {
        let delta = direction.increases ? -points : points
        let horizontal = direction == .left || direction == .right
        let event = try route().event(.mouseMoved, at: point)
        event.type = .scrollWheel
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(horizontal ? .scrollWheelEventPointDeltaAxis2 : .scrollWheelEventPointDeltaAxis1, value: delta)
        event.setIntegerValueField(horizontal ? .scrollWheelEventDeltaAxis2 : .scrollWheelEventDeltaAxis1, value: delta / 10)
        try check()
        try requireHit(point, ref: hit)
        try checkFence()
        post(event)
    }

    @discardableResult
    func requireHit(_ point: CGPoint, ref: AXUIElement? = nil) throws -> AXUIElement {
        var pid: pid_t = 0
        guard let window = screen.window, let hit = AX.hit(at: point), AXUIElementGetPid(hit, &pid) == .success, pid == app.pid,
              CFEqual(hit, window) || NativeScreen.same(AX.element(hit, kAXWindowAttribute), window),
              AX.Node(hit)?.protectedInput == false, ref.map({ AX.matches(hit, orAncestor: $0) }) ?? true else {
            throw Self.covered
        }
        return hit
    }

    func click(_ kind: Click, at point: CGPoint, ref: AXUIElement?) throws {
        let right = kind == .right
        let window = try route()
        let hit = try requireHit(point, ref: ref)
        for count in 1...(kind == .double ? 2 : 1) {
            let down = try window.event(right ? .rightMouseDown : .leftMouseDown, at: point, count: count)
            let up = try window.event(right ? .rightMouseUp : .leftMouseUp, at: point, count: count)
            try check(continuingGesture: count > 1)
            try requireHit(point, ref: hit)
            try checkFence()
            post(down)
            post(up)
        }
    }

    nonisolated(nonsending) func drag(from source: SkydiveCore.Control, to destination: SkydiveCore.Control, speed: CursorSpeed) async throws {
        let start = source.rect.center, end = destination.rect.center
        let window = try route()
        let down = try window.event(.leftMouseDown, at: start)
        var up = try window.event(.leftMouseUp, at: start)
        try check()
        try requireHit(start, ref: screen.validate(source))
        try requireHit(end, ref: screen.validate(destination))
        try checkFence()
        post(down)
        defer { post(up) }
        let steps = switch speed { case .instant: 5; case .smooth: 14; case .deliberate: 32 }
        for index in 1...steps {
            try await Task.sleep(for: .milliseconds(12))
            let amount = CGFloat(index) / CGFloat(steps)
            let p = CGPoint(x: start.x + (end.x - start.x) * amount, y: start.y + (end.y - start.y) * amount)
            try check(continuingGesture: true)
            if index == steps {
                try requireHit(end, ref: screen.validate(destination))
                try checkFence()
            }
            let movement = try window.event(.leftMouseDragged, at: p)
            up = try window.event(.leftMouseUp, at: p)
            post(movement)
        }
    }
}

extension Shortcut {
    var binding: (Int, [Int]) {
        let cmd = [kVK_Command], shift = [kVK_Command, kVK_Shift]
        switch self {
        case .undo: return (kVK_ANSI_Z, cmd)
        case .redo: return (kVK_ANSI_Z, shift)
        case .copy: return (kVK_ANSI_C, cmd)
        case .cut: return (kVK_ANSI_X, cmd)
        case .paste: return (kVK_ANSI_V, cmd)
        case .selectAll: return (kVK_ANSI_A, cmd)
        case .save: return (kVK_ANSI_S, cmd)
        case .print: return (kVK_ANSI_P, cmd)
        case .find: return (kVK_ANSI_F, cmd)
        case .new: return (kVK_ANSI_N, cmd)
        case .close, .closeTab: return (kVK_ANSI_W, cmd)
        case .duplicate, .bookmark: return (kVK_ANSI_D, cmd)
        case .newTab: return (kVK_ANSI_T, cmd)
        case .reopenTab: return (kVK_ANSI_T, shift)
        case .minimize: return (kVK_ANSI_M, cmd)
        case .findNext: return (kVK_ANSI_G, cmd)
        case .findPrevious: return (kVK_ANSI_G, shift)
        case .lineStart: return (kVK_LeftArrow, cmd)
        case .lineEnd: return (kVK_RightArrow, cmd)
        case .documentStart: return (kVK_UpArrow, cmd)
        case .documentEnd: return (kVK_DownArrow, cmd)
        case .selectToLineEnd: return (kVK_RightArrow, shift)
        case .nextTab: return (kVK_Tab, [kVK_Control])
        case .previousTab: return (kVK_Tab, [kVK_Control, kVK_Shift])
        case .reload: return (kVK_ANSI_R, cmd)
        case .back: return (kVK_ANSI_LeftBracket, cmd)
        case .forward: return (kVK_ANSI_RightBracket, cmd)
        case .address: return (kVK_ANSI_L, cmd)
        case .zoomIn: return (kVK_ANSI_Equal, cmd)
        case .zoomOut: return (kVK_ANSI_Minus, cmd)
        case .resetZoom: return (kVK_ANSI_0, cmd)
        case .enter: return (kVK_Return, [])
        case .escape: return (kVK_Escape, [])
        case .tab: return (kVK_Tab, [])
        case .shiftTab: return (kVK_Tab, [kVK_Shift])
        case .space: return (kVK_Space, [])
        case .up: return (kVK_UpArrow, [])
        case .down: return (kVK_DownArrow, [])
        case .left: return (kVK_LeftArrow, [])
        case .right: return (kVK_RightArrow, [])
        case .delete: return (kVK_Delete, [])
        }
    }
}
