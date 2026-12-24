import Foundation
import SkydiveCore
import CoreGraphics
import Testing
@testable import SkydiveMac

@Test func navigationMustSettleAfterTransientHeadingsAndMissingFrames() {
    var change = PageTransition()
    let start = ContinuousClock.now
    let url = URL(string: "https://example.org/results")!
    let interim = PageTransition.Page(title: "Loading…", windowURL: url, pageURL: nil)
    let page = PageTransition.Page(title: "Results", windowURL: url, pageURL: url)
    func settled(_ value: PageTransition.Page?, _ ms: Int) -> Bool {
        change.settled(value, at: start + .milliseconds(ms))
    }
    #expect(!settled(interim, 0))
    #expect(!settled(interim, 1))
    #expect(!settled(page, 40))
    #expect(!settled(nil, 60))
    #expect(!settled(page, 120))
    #expect(settled(page, 155))
    let lagging = PageTransition.Page(title: "Previous", windowURL: nil, pageURL: url, mirroredTitle: "Results")
    #expect(!settled(lagging, 170))
    #expect(!settled(lagging, 280))
    let consistent = PageTransition.Page(title: "Results", windowURL: nil, pageURL: url, mirroredTitle: "Results")
    #expect(!settled(consistent, 300))
    #expect(settled(consistent, 340))
}

@Test func scrollStepsFollowTheWindowNotTheLengthOfTheDocument() throws {
    for extent in [1_200.0, 5_000.0, 80_800.0, 1_000_000.0] {
        let step = try #require(Desktop.scrollPosition(.down, from: 0, viewport: 800, extent: extent))
        #expect(abs(step * (extent - 800) - 400) < 0.001)
        #expect(Desktop.scrollPosition(.up, from: step, viewport: 800, extent: extent) == 0)
    }
    #expect(Desktop.scrollPosition(.right, from: 0.9, viewport: 300, extent: 1000) == 1)
    #expect(Desktop.scrollPosition(.left, from: 0.1, viewport: 300, extent: 1000) == 0)
    #expect(Desktop.scrollPosition(.down, from: 0.5, viewport: 300, extent: 0) == nil)
    #expect(Desktop.scrollPosition(.bottom, from: 0.5, viewport: 0, extent: 0) == 1)
    #expect(Desktop.scrollPosition(.top, from: 0.5, viewport: 0, extent: 0) == 0)
    #expect(Desktop.scrollPosition(.pageDown, from: 0, viewport: 800, extent: 4000) == 0.25)
    #expect(Desktop.scrollPosition(.pageUp, from: 0.75, viewport: 800, extent: 4000) == 0.5)
    #expect(Desktop.scrollPosition(.pageDown, from: 0.9, viewport: 800, extent: 4000) == 1)
}

@Test func aBrowserWithoutAPageTreeIsNotAnInspectedNativeWindow() {
    for bundle in ["com.apple.Safari", "org.mozilla.firefox", "app.zen-browser.zen"] {
        #expect(WebBridge.Host(App("Browser", bundle: bundle), electron: false) == .browser)
    }
    #expect(WebBridge.Host(App("Ardia", bundle: "com.ardia.browser"), electron: false) == .chromium)
    let other = App("Editor", bundle: "test.editor")
    #expect(WebBridge.Host(other, electron: true) == .electron)
    #expect(WebBridge.Host(other, electron: false) == nil)
}

@Test func mixedSwitchesAreNotTreatedAsChecked() {
    #expect(AX.Node.state(1) == true)
    #expect(AX.Node.state(0) == false)
    for value: NSNumber? in [nil, 2, -1, 0.5] { #expect(AX.Node.state(value) == nil) }
}

@Test func folderVerificationChecksTheExactLocalURLNotItsTitle() throws {
    let target = URL(filePath: "/Users/example/Downloads", directoryHint: .isDirectory)
    #expect(Desktop.sameFolder(try #require(URL(string: "file:///Users/example/Downloads/")), target))
    for other in ["file:///Users/other/Downloads", "https://example.org/Users/example/Downloads",
                  "file://remote/Users/example/Downloads", "file:///Users/example/Downloads/Other"] {
        #expect(!Desktop.sameFolder(try #require(URL(string: other)), target))
    }
}

@Test func invalidationPrecedesAndOutlivesDispatch() throws {
    let fence = InputFence()
    #expect(fence.token == nil)
    fence.arm()
    let first = try #require(fence.token)
    fence.interrupt()
    #expect(fence.token == nil)
    fence.arm()
    let next = try #require(fence.token)
    #expect(first != next)
    fence.interrupt()
    #expect(fence.token == nil)
}

@MainActor
@Test func queuedPhysicalInterruptionsBlockRearming() async {
    let fence = InputFence()
    fence.arm()
    var handled = 0
    fence.interrupt {
        handled += 1
        #expect(!fence.arm())
    }
    fence.interrupt { handled += 1 }
    #expect(fence.token == nil)
    #expect(!fence.arm())
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
    #expect(handled == 2)
    #expect(fence.arm())
    #expect(fence.token != nil)
}

@Test func pointerChordsNeverBecomeDictationOrTaps() {
    for event in [CGEventType.scrollWheel, .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
        let trigger = Trigger.control
        var state = GestureState(trigger: trigger)
        #expect(state.accept(.flagsChanged, key: trigger.code, flags: trigger.bit) == .down)
        #expect(state.accept(.mouseMoved, key: 0, flags: trigger.bit) == nil)
        #expect(state.accept(event, key: 0, flags: trigger.bit) == .chord)
        #expect(state.accept(.flagsChanged, key: trigger.code, flags: 0) == nil)
        #expect(!state.needsInput)
    }
}

@Test func modifierTapAndOrdinaryShortcuts() {
    for key in [Trigger.command, .control] {
        var state = GestureState(trigger: key)
        #expect(!state.needsInput)
        #expect(state.accept(.flagsChanged, key: key.code, flags: key.bit) == .down)
        #expect(state.needsInput)
        #expect(state.accept(.flagsChanged, key: key.code, flags: 0) == .up)
        #expect(!state.needsInput)
        #expect(state.accept(.flagsChanged, key: key.code, flags: key.bit) == .down)
        #expect(state.accept(.keyDown, key: 8, flags: key.bit) == .chord)
        #expect(state.accept(.flagsChanged, key: key.code, flags: 0) == nil)
        #expect(state.accept(.flagsChanged, key: key.code, flags: key.bit | 0x2) == nil)
        #expect(!state.held)
    }
}

@Test func escapeAndTakeoverAreScoped() {
    var state = GestureState()
    #expect(state.accept(.keyDown, key: 53, flags: 0) == nil)
    #expect(state.accept(.keyDown, key: 47, flags: CGEventFlags.maskCommand.rawValue) == nil)
    state.open = true
    #expect(state.accept(.keyDown, key: 53, flags: 0) == .escape)
    #expect(state.accept(.keyDown, key: 47, flags: CGEventFlags.maskCommand.rawValue) == .escape)
    #expect(state.accept(.keyDown, key: 0, flags: 0) == nil)
    for action in [CGEventType.leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel, .keyDown] {
        state.working = true
        #expect(state.accept(action, key: 0, flags: 0) == .takeover)
        #expect(!state.working)
        #expect(state.accept(action, key: 0, flags: 0) == nil)
    }
}

@Test func modifierStartsTakeoverBeforeTheRestOfTheShortcut() {
    let modifiers: [(Int64, UInt64)] = [(56, 0x20002), (58, 0x80020), (55, 0x100008), (59, 0x40001)]
    for trigger in Trigger.allCases {
        for (code, mask) in modifiers {
            var state = GestureState(trigger: trigger, open: true, working: true)
            #expect(state.accept(.flagsChanged, key: code, flags: mask) == .takeover)
            #expect(state.accept(.keyDown, key: 31, flags: mask) == nil)
            #expect(!state.working && !state.held)
        }
    }
}

@Test func takeoverStartsAtDictationReleaseBeforeTheMainThreadCatchesUp() {
    for action in [CGEventType.mouseMoved, .leftMouseDown, .keyDown, .scrollWheel] {
        var state = GestureState(held: true, open: true, working: true)
        #expect(state.accept(.mouseMoved, key: 0, flags: 0x10) == nil)
        #expect(state.accept(.flagsChanged, key: 54, flags: 0) == .up)
        #expect(state.accept(action, key: 0, flags: 0) == .takeover)
        #expect(!state.working)
    }
}

@Test func intentionalTapShutdownDoesNotCancelTheNextRequest() {
    var state = GestureState()
    #expect(state.accept(.flagsChanged, key: 54, flags: 0x10) == .down)
    #expect(state.accept(.flagsChanged, key: 54, flags: 0) == .up)
    #expect(!state.needsInput)
    let idle = state.lostInput(.tapDisabledByUserInput, flagsOn: true, inputOn: false)
    #expect(!idle)
    state.open = true
    state.working = true
    let stale = state.lostInput(.tapDisabledByUserInput, flagsOn: true, inputOn: true)
    #expect(!stale && state.working)
}

@Test func realMonitoringLossCancelsWorkAndHeldShortcuts() {
    for (flags, input) in [(true, false), (false, true), (false, false)] {
        var working = GestureState(open: true, working: true)
        let interrupted = working.lostInput(.tapDisabledByUserInput, flagsOn: flags, inputOn: input)
        #expect(interrupted && !working.working && working.needsInput)
        var holding = GestureState(held: true)
        let cancelled = holding.lostInput(.tapDisabledByUserInput, flagsOn: flags, inputOn: input)
        #expect(cancelled && !holding.held && !holding.needsInput)
    }
    var state = GestureState(working: true)
    let timedOut = state.lostInput(.tapDisabledByTimeout, flagsOn: true, inputOn: true)
    #expect(timedOut && !state.working)
}

@Test func unicodeChunksAreBoundedAndLossless() {
    let text = String(repeating: "café 태양 🌱✨ \u{0301}", count: 100)
    let pieces = Input.chunks(text)
    #expect(pieces.allSatisfy { $0.count <= 20 })
    #expect(pieces.map { String(decoding: $0, as: UTF16.self) }.joined() == text)
}

@Test func addressAndFindShortcutsCannotTargetOtherFields() {
    let email = SkydiveCore.Control(1, role: "AXTextField", label: "Email")
    let address = SkydiveCore.Control(2, role: "AXComboBox", label: "Address and search bar")
    let search = SkydiveCore.Control(3, role: "AXSearchField", label: "Find")
    #expect(!email.acceptsInput(after: .address))
    #expect(!email.acceptsInput(after: .find))
    #expect(address.acceptsInput(after: .address))
    #expect(!address.acceptsInput(after: .find))
    #expect(search.acceptsInput(after: .find))
    #expect(!search.acceptsInput(after: .address))
    for label in ["Email address", "Billing address", "Location name", "Photo URL"] {
        #expect(!SkydiveCore.Control(5, role: "AXTextField", label: label).acceptsInput(after: .address))
    }
}

@Test func verifyAddressNotJustBrowserActivation() throws {
    let target = try #require(URL(string: "https://example.org/notes?filter=all#me"))
    #expect(Desktop.samePage(target, try #require(URL(string: "https://EXAMPLE.org:443/notes?filter=all#me"))))
    for mismatch in ["http://example.org/notes?filter=all#me", "https://example.org/notes?filter=mine#me",
                     "https://example.org/notes", "https://other.test/notes?filter=all#me", "https://example.org/",
                     "https://example.org/new?filter=all#me", "https://example.org/notes?filter=all#other"] {
        #expect(!Desktop.samePage(target, try #require(URL(string: mismatch))))
    }
    #expect(Desktop.samePage(try #require(URL(string: "https://example.org")), try #require(URL(string: "https://example.org/"))))
}

@Test func escapeDuringHoldDoesNotLeaveHeldModifier() {
    var state = GestureState(open: true)
    #expect(state.accept(.flagsChanged, key: 54, flags: 0x10) == .down)
    #expect(state.accept(.keyDown, key: 53, flags: 0x10) == .escape)
    #expect(!state.held)
    #expect(state.accept(.flagsChanged, key: 54, flags: 0) == nil)
}

@Test func clipboardIdentityIsBoundToReviewAndTransfer() throws {
    let task = UUID()
    let copied = ClipboardToken(request: task, revision: 13)
    try ClipboardToken.validate(copied, request: task, reviewed: 13, current: 13)
    try ClipboardToken.validate(copied, request: UUID(), reviewed: 14, current: 14)
    try ClipboardToken.validate(nil, request: task, reviewed: 7, current: 7)
    #expect(throws: Guidance.self) { try ClipboardToken.validate(nil, request: task, reviewed: nil, current: 1) }
    #expect(throws: Guidance.self) { try ClipboardToken.validate(nil, request: task, reviewed: 7, current: 8) }
    #expect(throws: Guidance.self) { try ClipboardToken.validate(copied, request: task, reviewed: 14, current: 14) }
    let selected = ClipboardToken(request: task, revision: 13, selected: TextMarker("First draft"))
    try selected.validateText("First draft", for: task)
    try selected.validateText("Other item", for: UUID())
    #expect(throws: Guidance.self) { try selected.validateText("Wrong draft", for: task) }
}

@Test func insertionMustPreserveUnselectedTextAndEndAtTheRightCaret() throws {
    let old = try #require(TextBuffer(value: "A🌱 day", selection: NSRange(location: 1, length: 2)))
    #expect(old.selected == TextMarker("🌱"))
    func result(_ value: String, _ caret: Int, _ length: Int = 0) throws -> TextBuffer {
        try #require(TextBuffer(value: value, selection: NSRange(location: caret, length: length)))
    }
    let text = " good"
    #expect(old.inserting(text, matches: try result("A good day", 6)))
    #expect(!old.inserting(text, matches: try result("B good day", 6)))
    #expect(!old.inserting(text, matches: try result("A good day!", 6)))
    #expect(!old.inserting(text, matches: try result("A good day", 5)))
    #expect(!old.inserting(text, matches: try result("A good day", 6, 1)))
    #expect(try result("A🌱 day", 1, 2).version == old.version)
    #expect(try result("A🌱 hat", 1, 2).version != old.version)
    #expect(try result("A🌱 day", 1).version != old.version)
    #expect(TextBuffer(value: "abc", selection: NSRange(location: 2, length: 2)) == nil)
    #expect(TextBuffer(value: "abc", selection: NSRange(location: Int.max, length: 2)) == nil)
}

@Test func everyUnicodeChunkMustMatchBeforeTypingMore() throws {
    let before = try #require(TextBuffer(value: "• end", selection: NSRange(location: 2, length: 0)))
    var inserted = ""
    let chunks = Input.chunks(String(repeating: "🇫🇷 croissant 🥐 謝謝! ", count: 3))
    #expect(chunks.count > 2)
    for part in chunks {
        inserted += String(decoding: part, as: UTF16.self)
        let caret = NSRange(location: 2 + inserted.utf16.count, length: 0)
        let after = try #require(TextBuffer(value: "• " + inserted + "end", selection: caret))
        let drift = try #require(TextBuffer(value: "• " + inserted + "different", selection: caret))
        #expect(before.inserting(inserted, matches: after))
        #expect(!before.inserting(inserted, matches: drift))
    }
}

@Test func focusingAFieldCannotSilentlyAuthorizeReplacingItsText() throws {
    func version(_ text: String, _ range: NSRange?) throws -> TextBuffer.Version {
        try #require(TextBuffer(value: text, selection: range)).version
    }
    let end = NSRange(location: 3, length: 0)
    let all = NSRange(location: 0, length: 3)
    let reviewed = try version("abc", end)
    let focused = try version("abc", all)
    #expect(reviewed.permitsInsertion(at: reviewed, replacing: false))
    #expect(!reviewed.permitsInsertion(at: focused, replacing: false))
    #expect(reviewed.permitsInsertion(at: focused, replacing: true))
    #expect(!reviewed.permitsInsertion(at: reviewed, replacing: true))
    #expect(try !reviewed.permitsInsertion(at: version("xyz", all), replacing: true))
    #expect(try !version("abc", nil).permitsInsertion(at: reviewed, replacing: false))
    #expect(try version("", nil).permitsInsertion(at: version("", NSRange(location: 0, length: 0)), replacing: false))
}

@Test func visualApprovalIncludesTheRowNotJustItsButton() throws {
    let bounds = CGRect(x: 0, y: 0, width: 960, height: 400)
    let canvas = try #require(CGContext(data: nil, width: 960, height: 400, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    func mark(_ id: CGWindowID) throws -> VisualStamp {
        try WindowImage(image: #require(canvas.makeImage()), bounds: bounds, id: id).fingerprint()
    }
    canvas.setFillColor(gray: 1, alpha: 1)
    canvas.fill(bounds)
    canvas.setFillColor(gray: 0, alpha: 1)
    canvas.fill(CGRect(x: 850, y: 180, width: 40, height: 40))
    let original = try mark(7)
    #expect(try mark(7) == original)
    #expect(try mark(8) != original)
    canvas.fill(CGRect(x: 22, y: 180, width: 44, height: 40))
    #expect(try mark(7) != original)
}
