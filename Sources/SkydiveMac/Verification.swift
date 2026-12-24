import ApplicationServices
import AppKit
import SkydiveCore

/// Only keep the pasteboard revision and a marker of the source selection.
/// Never retain the text across steps or pass it to a model.
struct ClipboardToken {
    let request: UUID
    let revision: Int
    var selected: TextMarker?

    static func validate(_ prior: Self?, request: UUID, reviewed: Int?, current: Int) throws {
        guard reviewed == current, prior?.request != request || prior?.revision == current else {
            throw Guidance("The clipboard changed. Copy the intended content again before pasting.")
        }
    }

    func validateText(_ value: String, for request: UUID) throws {
        if self.request == request, let selected, TextMarker(value) != selected {
            throw Guidance("The clipboard doesn’t match the text you selected. Nothing was pasted.")
        }
    }
}

/// A marker for approved text, never the contents. UTF-16 length matters:
/// Accessibility addresses positions in UTF-16, including composed characters.
struct TextMarker: Equatable {
    let digest: Int
    let length: Int

    init(_ value: String) {
        digest = value.hashValue
        length = value.utf16.count
    }
}

/// Only live during the actual edit. Neither a prompt nor a review retains
/// the old document. Validate the *entire* change, not a substring which
/// might already have been present or a caret that merely happened to move.
struct TextBuffer {
    struct Version: Equatable {
        let text: TextMarker
        let selection: NSRange?

        /// Focusing a field can select its entire contents or trigger an
        /// asynchronous rewrite. Only an approved replacement may change the
        /// selection. A blank field has only one possible insertion point.
        func permitsInsertion(at live: Version, replacing: Bool) -> Bool {
            guard text == live.text else { return false }
            if replacing { return live.selection == NSRange(location: 0, length: text.length) }
            return text.length == 0 || selection != nil && live.selection == selection
        }
    }

    let value: String
    let selection: NSRange?
    var version: Version { Version(text: TextMarker(value), selection: selection) }

    init?(value: String, selection: NSRange?) {
        if let range = selection {
            guard range.location >= 0, range.length >= 0, range.length <= value.utf16.count,
                  range.location <= value.utf16.count - range.length else { return nil }
        }
        self.value = value
        self.selection = selection
    }

    static func read(_ field: AXUIElement) -> Self? {
        guard let node = AX.Node(field), !node.protectedInput, node.control(0).editable else { return nil }
        var output: CFArray?
        let keys = [kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(field, keys, [], &output) == .success,
              let values = output as? [CFTypeRef], values.count == 3 else { return nil }
        let range = AX.read(values[1], as: .cfRange, fallback: CFRange(location: -1, length: 0))
        let selection = range.location < 0 ? nil : NSRange(location: range.location, length: range.length)
        if let value = values[0] as? String, values[2] as? Int == nil || values[2] as? Int == value.utf16.count {
            return Self(value: value, selection: selection)
        }
        guard let count = values[2] as? Int, count >= 0 else { return nil }
        if count == 0 { return Self(value: "", selection: selection) }
        var all = CFRange(location: 0, length: count)
        var result: CFTypeRef?
        guard let argument = AXValueCreate(.cfRange, &all),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                         argument, &result) == .success,
              let text = result as? String, text.utf16.count == count else { return nil }
        return Self(value: text, selection: selection)
    }

    var selected: TextMarker? {
        guard let selection, selection.length > 0 else { return nil }
        return TextMarker((value as NSString).substring(with: selection))
    }

    func inserting(_ text: String, matches after: Self) -> Bool {
        guard let selection else {
            return value.isEmpty && !text.isEmpty && after.value.utf16.elementsEqual(text.utf16)
        }
        let expected = (value as NSString).replacingCharacters(in: selection, with: text)
        return after.selection == NSRange(location: selection.location + text.utf16.count, length: 0)
            && after.value.utf16.elementsEqual(expected.utf16)
    }
}

/// Keep only identity and a digest between review and dispatch and between
/// related editing steps. Reused AX controls and same-offset replacements
/// cannot silently redirect the next keystroke.
struct EditAnchor {
    let field: AXUIElement
    let version: TextBuffer.Version
    var requestedPage: URL?
    private let window: AXUIElement?
    private let title: String?
    private let document: URL?

    init(field: AXUIElement, window: AXUIElement?, version: TextBuffer.Version) {
        self.field = field
        self.version = version
        self.window = window
        title = window.flatMap { AX.attribute($0, kAXTitleAttribute) as? String }
        document = window.flatMap(NativeScreen.document)
    }

    func validate(_ screen: NativeScreen, requireFocus: Bool = true) throws {
        guard NativeScreen.same(window, screen.window),
              title == window.flatMap({ AX.attribute($0, kAXTitleAttribute) as? String }),
              document == window.flatMap(NativeScreen.document),
              !requireFocus || NativeScreen.same(field, screen.focus),
              TextBuffer.read(field)?.version == version else { throw NativeScreen.changed }
    }

    func validateMessage(on screen: NativeScreen, control: Control, text: String) throws {
        guard screen.app.isChatGPT, NativeScreen.same(field, try screen.validate(control)),
              NativeScreen.same(field, AX.element(screen.root, kAXFocusedUIElementAttribute)),
              let draft = TextBuffer.read(field), draft.value.utf16.elementsEqual(text.utf16) else {
            throw Desktop.draftChanged
        }
        try validate(screen)
    }
}

struct Insertion {
    let field: AXUIElement
    let text: String
    let replaceExisting: Bool
    let before: TextBuffer?

    init(field: AXUIElement, text: String, replaceExisting: Bool) {
        self.field = field
        self.text = text
        self.replaceExisting = replaceExisting
        before = TextBuffer.read(field)
    }

    static func valueHash(_ field: AXUIElement) -> Int? {
        TextBuffer.read(field)?.version.text.digest
    }

    static func selection(_ field: AXUIElement) -> CFRange? {
        let value = AX.read(AX.attribute(field, kAXSelectedTextRangeAttribute),
                            as: .cfRange, fallback: CFRange(location: -1, length: 0))
        return value.location >= 0 && value.length >= 0 ? value : nil
    }

    static func length(_ field: AXUIElement) -> Int? {
        guard !AX.isSecure(field) else { return nil }
        return AX.attribute(field, kAXNumberOfCharactersAttribute) as? Int ??
            (AX.attribute(field, kAXValueAttribute) as? String)?.utf16.count
    }

    func matches(_ reviewed: EditAnchor?) -> Bool {
        guard let reviewed, NativeScreen.same(reviewed.field, field), let before,
              reviewed.version.permitsInsertion(at: before.version, replacing: replaceExisting) else { return false }
        return TextBuffer.read(field)?.version == before.version
    }

    func result(after prefix: String? = nil) -> TextBuffer.Version? {
        guard let before, let current = TextBuffer.read(field),
              before.inserting(prefix ?? text, matches: current) else { return nil }
        return current.version
    }
}

/// A line command has an exact destination derived from the caret before posting.
/// AX offsets (including NSString ranges) count UTF-16 code units.
struct LineSelection {
    let expected: NSRange

    init?(key: Shortcut, before: NSRange, line: NSRange) {
        guard before.length == 0, line.location >= 0, line.length >= 0,
              line.location <= Int.max - line.length, before.location >= line.location,
              before.location <= NSMaxRange(line) else { return nil }
        let end = NSMaxRange(line)
        switch key {
        case .lineStart: expected = NSRange(location: line.location, length: 0)
        case .lineEnd: expected = NSRange(location: end, length: 0)
        case .selectToLineEnd: expected = NSRange(location: before.location, length: end - before.location)
        default: return nil
        }
    }

    func matches(_ selection: CFRange?) -> Bool {
        selection?.location == expected.location && selection?.length == expected.length
    }

    // Exclude the newline from the line contents; CRLF consumes two UTF-16 units.
    static func hardLine(in text: NSString, at caret: Int) -> NSRange? {
        guard caret >= 0, caret <= text.length else { return nil }
        var start = 0, end = 0, contentsEnd = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: caret, length: 0))
        guard caret <= contentsEnd else { return nil }
        return NSRange(location: start, length: contentsEnd - start)
    }

    static func contents(of range: NSRange, text: NSString) -> NSRange? {
        guard range.location >= 0, range.length == text.length,
              range.location <= Int.max - range.length else { return nil }
        var end = 0, contentsEnd = 0
        text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: 0, length: 0))
        guard end == text.length else { return nil }
        return NSRange(location: range.location, length: contentsEnd)
    }

    private static func parameter(_ field: AXUIElement, _ key: String, _ argument: CFTypeRef) -> CFTypeRef? {
        var output: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, key as CFString, argument, &output) == .success else { return nil }
        return output
    }

    private static func line(in field: AXUIElement, at caret: Int) -> NSRange? {
        if let index = parameter(field, kAXLineForIndexParameterizedAttribute, NSNumber(value: caret)) as? NSNumber,
           index.intValue >= 0,
           let value = parameter(field, kAXRangeForLineParameterizedAttribute, index) {
            var span = AX.read(value, as: .cfRange, fallback: CFRange(location: -1, length: 0))
            guard span.location >= 0, span.length >= 0, span.location <= Int.max - span.length,
                  let argument = AXValueCreate(.cfRange, &span) else { return nil }
            let range = NSRange(location: span.location, length: span.length)
            if let text = parameter(field, kAXStringForRangeParameterizedAttribute, argument) as? NSString {
                return contents(of: range, text: text)
            }
            if let text = AX.attribute(field, kAXValueAttribute) as? NSString, NSMaxRange(range) <= text.length {
                return contents(of: range, text: text.substring(with: range) as NSString)
            }
            return nil
        }
        guard let text = AX.attribute(field, kAXValueAttribute) as? NSString else { return nil }
        return hardLine(in: text, at: caret)
    }

    static func capture(_ screen: NativeScreen, key: Shortcut) -> Self? {
        guard let field = screen.focus, let before = screen.caret, before.length == 0,
              let node = AX.Node(field), !node.protectedInput, node.control(0).editable,
              let current = Insertion.selection(field), current.location == before.location, current.length == before.length,
              let range = line(in: field, at: before.location) else { return nil }
        return Self(key: key, before: NSRange(location: before.location, length: before.length), line: range)
    }
}

/// Browsers publish the address, interim title and final title separately.
/// A second command must not act on a mix of two pages. Notifications can
/// arrive in a burst, so two callbacks alone aren't a stability check.
struct PageTransition {
    struct Page: Equatable {
        let title: String
        let windowURL: URL?
        let pageURL: URL?
        var mirroredTitle: String?
    }

    private var candidate: (page: Page, first: ContinuousClock.Instant)?
    var destination: Page? { candidate?.page }

    mutating func settled(_ page: Page?, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let page, page.mirroredTitle == nil || page.mirroredTitle == page.title else {
            candidate = nil
            return false
        }
        guard let candidate, candidate.page == page else {
            self.candidate = (page, now)
            return false
        }
        return now - candidate.first >= .milliseconds(32)
    }
}

/// Observe only for the duration of a dispatch. Notifications wake the
/// verifier; an unrelated title, focus or value notification is not proof.
final class ChangeWatch {
    private(set) var copiedRevision: Int?
    private(set) var copiedText: TextMarker?
    private(set) var nextEdit: EditAnchor?
    private var observer: AXObserver?
    private let loop = CFRunLoopGetCurrent()
    private var menuOpened = false
    private var selectionChanged = false
    private var sheetOpened = false
    private var pageTransition = PageTransition()
    private var destinationWindow: AXUIElement?
    private let screen: NativeScreen
    private let target: AXUIElement?
    private let initialValue: Double?
    private var initialClipboard: Int?
    private let initialText: Int?
    private let action: Action
    private var insertion: Insertion?
    private var lineSelection: LineSelection?
    private let writesNext: Bool

    init(_ screen: NativeScreen, action: Action, target: AXUIElement?, writesNext: Bool = false) {
        self.screen = screen
        self.target = target
        self.action = action
        self.writesNext = writesNext
        initialValue = target.flatMap(Self.state)
        if case .type(let text, _, let replace) = action, let target {
            insertion = Insertion(field: target, text: text, replaceExisting: replace)
        }
        else { insertion = nil }
        switch action {
        case .key(.cut), .key(.undo), .key(.redo), .key(.delete), .key(.space), .key(.enter):
            initialText = screen.focus.flatMap(Insertion.valueHash)
        case .key(.new) where writesNext: initialText = screen.focus.flatMap(Insertion.valueHash)
        default: initialText = nil
        }
        guard AXObserverCreate(screen.app.pid, { _, subject, note, context in
            guard let context else { return }
            let watch = Unmanaged<ChangeWatch>.fromOpaque(context).takeUnretainedValue()
            switch note as String {
            case kAXMenuOpenedNotification: watch.menuOpened = true
            case kAXSelectedChildrenChangedNotification:
                if let window = watch.screen.window, CFEqual(subject, window) ||
                    NativeScreen.same(AX.element(subject, kAXWindowAttribute), window) {
                    watch.selectionChanged = true
                }
            case kAXSheetCreatedNotification: watch.sheetOpened = true
            default: break
            }
        }, &observer) == .success, let observer else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for note in [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
                     kAXMenuOpenedNotification, kAXSelectedChildrenChangedNotification,
                     kAXSheetCreatedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(observer, screen.root, note as CFString, context)
        }
        if let object = target ?? screen.focus {
            for note in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
                AXObserverAddNotification(observer, object, note as CFString, context)
            }
        }
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    deinit {
        if let observer { CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode) }
    }

    func willPress(_ key: Shortcut) throws -> Bool {
        if key == .copy || key == .cut {
            if let field = screen.focus, screen.controls.first(where: \.focused)?.editable == true {
                guard let source = TextBuffer.read(field), let selected = source.selected else {
                    throw Guidance("Select the text to copy first.")
                }
                copiedText = selected
            }
            initialClipboard = NSPasteboard.general.changeCount
        }
        if key == .lineStart || key == .lineEnd || key == .selectToLineEnd {
            guard let destination = LineSelection.capture(screen, key: key) else {
                throw Guidance("Place the cursor on the line first. I couldn’t verify that line’s boundaries.")
            }
            lineSelection = destination
            if key == .selectToLineEnd, destination.expected.length == 0 {
                throw Guidance("There’s no text to select after the cursor on this line.")
            }
            return !destination.matches(screen.caret)
        }
        return true
    }

    /// Only an explicitly approved Paste into a text field needs its
    /// plain-text representation. Never use the clipboard for dictation.
    func preparePaste(_ token: ClipboardToken?, request: UUID) throws {
        let board = NSPasteboard.general
        try ClipboardToken.validate(token, request: request, reviewed: screen.pasteRevision, current: board.changeCount)
        if let field = screen.focus, screen.controls.first(where: \.focused)?.editable == true {
            guard let value = board.string(forType: .string), !value.isEmpty else {
                throw Guidance("I can’t verify this clipboard as text. Paste it yourself.")
            }
            try token?.validateText(value, for: request)
            insertion = Insertion(field: field, text: value, replaceExisting: false)
            try validateInsertion()
        }
        try ClipboardToken.validate(token, request: request, reviewed: screen.pasteRevision, current: board.changeCount)
    }

    func validateInsertion() throws {
        guard let insertion, insertion.matches(screen.reviewedInput),
              NativeScreen.same(insertion.field, AX.element(screen.root, kAXFocusedUIElementAttribute))
        else { throw NativeScreen.changed }
    }

    func verifyPrefix(_ prefix: String, input: Input) throws {
        let deadline = ContinuousClock.now + .milliseconds(450)
        while let insertion {
            try input.checkFence()
            guard NativeScreen.same(insertion.field, AX.element(screen.root, kAXFocusedUIElementAttribute)) else { break }
            if insertion.result(after: prefix) != nil { return }
            if .now >= deadline { break }
            CFRunLoopRunInMode(.defaultMode, 0.004, true)
        }
        throw Guidance("Typing stopped because the field changed. Check the partial text.")
    }

    private static func state(_ ref: AXUIElement) -> Double? {
        guard !AX.isSecure(ref) else { return nil }
        if let value = AX.attribute(ref, kAXValueAttribute) as? NSNumber { return value.doubleValue }
        if let selected = AX.attribute(ref, kAXSelectedAttribute) as? Bool { return selected ? 1 : 0 }
        if AX.attribute(ref, kAXRoleAttribute) as? String == "AXMenuItem" {
            return (AX.attribute(ref, kAXMenuItemMarkCharAttribute) as? String)?.isEmpty == false ? 1 : 0
        }
        return nil
    }

    private var changedText: Bool {
        guard let initialText, let field = screen.focus, let value = Insertion.valueHash(field) else { return false }
        return initialText != value
    }

    private func verified(in window: AXUIElement?, focus: AXUIElement?) -> Bool {
        func navigated() -> Bool {
            if !NativeScreen.same(destinationWindow, window) {
                pageTransition = PageTransition()
                destinationWindow = window
            }
            return pageTransition.settled(window.flatMap { screen.destination(in: $0, focus: focus) })
        }
        var changedDocument: Bool {
            !screen.sameDocument(window)
                || (window.flatMap { AX.attribute($0, kAXTitleAttribute) as? String } ?? "") != screen.title
        }
        if let insertion {
            guard screen.sameDocument(window),
                  NativeScreen.same(insertion.field, focus),
                  let result = insertion.result() else { return false }
            nextEdit = EditAnchor(field: insertion.field, window: window, version: result)
            if screen.app.isBrowser, case .type(let text, let control?, _) = action,
               control.acceptsInput(after: .address), let url = URL(string: text),
               ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil,
               url.user == nil, url.password == nil {
                nextEdit?.requestedPage = url
            }
            return true
        }
        if let clipboard = initialClipboard {
            let current = NSPasteboard.general.changeCount
            guard screen.sameDocument(window), current != clipboard,
                  action != .key(.cut) || changedText || selectionChanged else { return false }
            copiedRevision = current
            return true
        }
        switch action {
        case .sendMessage:
            // A successful press is not a delivery receipt. Require the
            // original composer to clear before reporting local submission.
            guard let field = screen.focus, NativeScreen.same(window, screen.window),
                  NativeScreen.same(window, AX.element(field, kAXWindowAttribute)),
                  TextBuffer.read(field)?.value.isEmpty == true, let target else { return false }
            guard NativeScreen.same(AX.element(target, kAXWindowAttribute), window) else { return true }
            guard let button = AX.Node(target) else { return false }
            return !button.enabled || ["stop generating", "stop response", "stop streaming"].contains(button.label.words)
        case .drag(let source, let destination):
            guard screen.sameDocument(window), let target, let current = AX.Node(target),
                  NativeScreen.same(AX.element(target, kAXWindowAttribute), window),
                  current.label == source.label, current.role == source.role, !current.hidden else { return false }
            return current.frame != source.rect && current.frame.intersects(destination.rect)
        case .scroll(let direction, _):
            guard screen.sameDocument(window), let initialValue, let target, let value = Self.state(target) else { return false }
            if direction == .top { return value == 0 }
            if direction == .bottom { return value == 1 }
            return direction.increases ? value > initialValue : value < initialValue
        case .click(let control, let click):
            if click == .right { return menuOpened }
            if screen.app.isBrowser, control.role == "AXLink" {
                return sheetOpened || navigated()
            }
            // Selecting a Finder row is only the first half of opening it.
            if click == .double, screen.app.bundle == "com.apple.finder",
               ["AXRow", "AXCell", "AXIcon"].contains(control.role) { return changedDocument }
            if let prior = control.isOn, let target { return AX.Node(target)?.isOn == !prior }
            if let target {
                if let value = Self.state(target), let initialValue, value != initialValue { return true }
                if control.editable { return NativeScreen.same(target, focus) }
            }
            return menuOpened || sheetOpened || selectionChanged || changedDocument
        case .key(let key):
            let moved = !NativeScreen.same(focus, screen.focus)
            let selection = focus.flatMap(Insertion.selection)
            let changedSelection = selection?.location != screen.caret?.location || selection?.length != screen.caret?.length
            switch key {
            case .bookmark: return screen.sameDocument(window) && (sheetOpened || menuOpened)
            case .duplicate:
                return screen.sameDocument(window) && screen.reviewedFile?.hasCopy(in: FinderSelection.capture(screen)) == true
            case .address, .find:
                guard screen.sameDocument(window), let focus, let node = AX.Node(focus), !node.protectedInput,
                      node.control(0).acceptsInput(after: key),
                      !screen.app.isBrowser || AX.insideWebPage(focus) == false,
                      key != .find || moved || node.label.words.split(separator: " ").contains("find"),
                      Self.fullySelected(focus, selection: selection, allowEmpty: true) else { return false }
                return anchor(focus, window: window)
            case .selectAll:
                if let focus, screen.controls.first(where: \.focused)?.editable == true {
                    guard !moved, screen.sameDocument(window),
                          Self.fullySelected(focus, selection: selection, allowEmpty: false) else { return false }
                    return anchor(focus, window: window)
                }
                return selectionChanged
            case .minimize:
                guard let previous = screen.window else { return false }
                return AX.attribute(previous, kAXMinimizedAttribute) as? Bool == true
            case .findNext, .findPrevious: return selectionChanged || changedSelection
            case .lineStart, .lineEnd, .selectToLineEnd:
                return !moved && !changedDocument && lineSelection?.matches(selection) == true
            case .documentStart, .documentEnd:
                guard !moved, !changedDocument, let selection, let focus, !AX.isSecure(focus), selection.length == 0 else { return false }
                if key == .documentStart { return selection.location == 0 }
                return Insertion.length(focus) == selection.location
            case .tab, .shiftTab: return moved && focus != nil && !changedDocument
            case .up, .down, .left, .right: return moved || selectionChanged || changedSelection
            case .delete, .paste, .undo, .redo:
                guard screen.sameDocument(window) else { return false }
                if screen.controls.first(where: \.focused)?.editable == true { return !moved && changedText }
                return selectionChanged
            case .enter, .space:
                if screen.controls.first(where: \.focused)?.editable == true {
                    return changedDocument || sheetOpened || !moved && changedText
                }
                return moved || selectionChanged || changedDocument || sheetOpened
            case .new:
                guard writesNext else { return changedDocument || sheetOpened || selectionChanged }
                guard changedDocument || selectionChanged && (moved || changedText), let focus, let node = AX.Node(focus),
                      node.control(0).acceptsInput(after: .new) else { return false }
                return anchor(focus, window: window, blank: true)
            case .back, .forward, .newTab, .reopenTab, .closeTab, .nextTab, .previousTab, .reload:
                return navigated()
            case .close: return changedDocument
            case .print, .save: return changedDocument || sheetOpened
            default: return moved || selectionChanged || changedDocument || menuOpened
            }
        default: return false
        }
    }

    private func anchor(_ field: AXUIElement, window: AXUIElement?, blank: Bool = false) -> Bool {
        guard let state = TextBuffer.read(field), !blank || state.value.isEmpty else { return false }
        nextEdit = EditAnchor(field: field, window: window, version: state.version)
        return true
    }

    private static func fullySelected(_ field: AXUIElement, selection: CFRange?, allowEmpty: Bool) -> Bool {
        guard let length = Insertion.length(field) else { return false }
        return (length == 0 && allowEmpty) || (length > 0 && selection?.location == 0 && selection?.length == length)
    }

    func verify(input: Input, windowID: (AXUIElement?) -> Int) throws -> ResultState {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1050))
        var delay = 0.0
        repeat {
            if delay > 0 { CFRunLoopRunInMode(.defaultMode, delay, true) }
            delay = delay == 0 ? 0.012 : min(0.05, delay * 2)
            try input.checkFence()
            let current = try AX.focusedWindow(screen.root, in: screen.app)
            // During page replacement WebKit can still point at an element
            // it has destroyed. Retry observation only, never the action.
            let focus: (element: AXUIElement, node: AX.Node)?
            do { focus = try AX.focus(screen.root, in: screen.app) }
            catch let issue as Guidance where issue == NativeScreen.changed {
                pageTransition = PageTransition()
                continue
            }
            if focus?.node.protectedInput == true {
                throw Guidance("Finish the private field yourself before continuing.")
            }
            if verified(in: current, focus: focus?.element) {
                if nextEdit == nil, writesNext || lineSelection != nil {
                    guard let field = focus?.element, anchor(field, window: current)
                    else { throw Guidance("Select the field where the text should go, then give the next instruction.") }
                }
                try input.checkFence()
                _ = try DesktopSafety.frontApp(expecting: screen.app)
                guard NativeScreen.same(try AX.focusedWindow(screen.root, in: screen.app), current) else { throw NativeScreen.changed }
                let id = windowID(current)
                if screen.app.isBrowser, let page = pageTransition.destination, let url = page.pageURL ?? page.windowURL {
                    return .navigated(WindowProof(browser: screen.app, windowID: id, title: page.title, document: url))
                }
                return .verifiedIn(screen.app, windowID: id)
            }
        } while .now < deadline
        if case .sendMessage = action {
            return .unverified("I pressed Send but couldn’t verify the result. Check ChatGPT before trying again.")
        }
        return .unverified("Input sent to \(screen.app.name), but the result wasn’t visible. Check before continuing.")
    }
}
