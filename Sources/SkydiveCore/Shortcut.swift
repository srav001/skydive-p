import Foundation

extension App {
    static let browserNames: Set<String> = ["ardia", "safari", "firefox", "microsoft edge", "brave browser", "arc", "vivaldi", "zen"]

    package var isBrowser: Bool {
        ["com.ardia.browser", "com.apple.safari", "com.google.chrome", "org.mozilla.firefox",
         "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.browser",
         "com.vivaldi.vivaldi", "app.zen-browser.zen"].contains(bundle.lowercased())
    }
}

/// A closed set: generated text never becomes arbitrary keystrokes.
package enum Shortcut: String, CaseIterable, Sendable {
    case undo, redo, copy, cut, paste, selectAll, save, print, find, new, close, duplicate
    case newTab, closeTab, nextTab, previousTab, reload, back, forward, address, bookmark, zoomIn, zoomOut, resetZoom
    case enter, escape, tab, shiftTab, space, up, down, left, right, delete
    case reopenTab, minimize, findNext, findPrevious
    case lineStart, lineEnd, documentStart, documentEnd, selectToLineEnd

    package var title: String {
        switch self {
        case .new: "New document"
        case .selectAll: "Select all"
        case .minimize: "Minimize window"
        case .reopenTab: "Reopen closed tab"
        case .findNext: "Find next match"
        case .findPrevious: "Find previous match"
        case .lineStart: "Move to start of line"
        case .lineEnd: "Move to end of line"
        case .documentStart: "Move to start of document"
        case .documentEnd: "Move to end of document"
        case .selectToLineEnd: "Select to end of line"
        case .newTab: "New tab"
        case .closeTab: "Close tab"
        case .nextTab: "Next tab"
        case .previousTab: "Previous tab"
        case .zoomIn: "Zoom in"
        case .zoomOut: "Zoom out"
        case .resetZoom: "Actual size"
        case .address: "Focus address bar"
        case .bookmark: "Bookmark this page"
        case .enter: "Press Return"
        case .shiftTab: "Press Shift-Tab"
        case .escape, .tab, .space, .delete: "Press " + rawValue.capitalized
        case .up, .down, .left, .right: "Press " + rawValue.capitalized + " Arrow"
        default: rawValue.capitalized
        }
    }

    package var browserOnly: Bool {
        switch self {
        case .newTab, .reopenTab, .closeTab, .nextTab, .previousTab, .reload, .back, .forward, .address, .bookmark: true
        default: false
        }
    }

    var requiresTextField: Bool {
        switch self {
        case .lineStart, .lineEnd, .documentStart, .documentEnd, .selectToLineEnd: true
        default: false
        }
    }

    static func zoomChange(_ amount: String) -> Shortcut? {
        switch amount.before("a bit", "a little", "a notch", "one step", "one level", "a little more", "once") ?? amount {
        case "in": .zoomIn
        case "out": .zoomOut
        default: nil
        }
    }

    static func parse(_ phrase: String, after previous: Command? = nil) -> Shortcut? {
        let phrase = phrase.after("immediately") ?? phrase
        // Resolve “it” only against the operation that just supplied it.
        switch (previous, phrase) {
        case (.key(.undo), "redo it"), (.key(.undo), "redo the edit"): return .redo
        case (.key(.redo), "undo it"): return .undo
        case (.key(.copy), "paste it back in"), (.key(.cut), "paste it back in"): return .paste
        case (.key(.closeTab), "reopen it"), (.key(.closeTab), "restore it"),
             (.key(.closeTab), "bring it back"), (.key(.closeTab), "reopen that tab"): return .reopenTab
        case (.key(.back), "forward again"), (.key(.back), "go forward again"): return .forward
        case (.key(.forward), "back again"), (.key(.forward), "go back again"): return .back
        default: break
        }
        if let edit = phrase.after("undo", "redo"), ["that", "that last edit", "the change", "my last edit", "my last change",
            "the last change", "the last edit", "the last action", "my last action"].contains(edit) {
            return phrase.hasPrefix("undo ") ? .undo : .redo
        }
        if let tab = phrase.after("go over", "move over", "go", "move", "switch"), let side = tab.after("one tab to the", "a tab to the") {
            if side == "right" { return .nextTab }
            if side == "left" { return .previousTab }
        }
        if let amount = phrase.after("zoom"), let key = zoomChange(amount) { return key }
        if let movement = phrase.after("go", "move", "navigate")?.before("in the browser", "in history", "in my history",
                                                                        "in browsing history", "in my browsing history") {
            let direction = movement.before("again") ?? movement
            if direction == "back" { return .back }
            if direction == "forward" { return .forward }
        }
        if let page = phrase.after("reload", "refresh") ?? phrase.after("load")?.before("again"),
           page.wholeMatch(of: /(?:(?:this|the|the current|my current|current) )?(?:page|tab)/) != nil { return .reload }
        if let address = phrase.after("select", "focus", "go to", "put the cursor in"),
           address.wholeMatch(of: /(?:the )?(?:(?:web address|url) in the )?(?:address|location|url) bar/) != nil { return .address }
        return switch phrase {
        case "undo", "command z": .undo
        case "redo", "command shift z": .redo
        case "copy", "copy it", "copy it too", "copy that", "copy this", "copy the selection", "copy selection", "copy the selected text",
             "copy selected text", "copy the highlighted text", "command c": .copy
        case "cut", "command x": .cut
        case "paste", "paste it", "paste that", "paste that in", "paste what i copied", "paste my clipboard",
             "paste the clipboard", "paste in the clipboard", "paste from the clipboard", "command v": .paste
        case "select all", "select everything", "select everything here", "select all text", "select all the text",
             "select the entire document", "select the whole document", "command a": .selectAll
        case "save", "save this file", "save the file", "save this document", "save the document", "command s": .save
        case "print", "command p": .print
        case "find", "open find", "open the find box", "command f": .find
        case "find next", "use find next", "next match", "go to the next match", "command g": .findNext
        case "find previous", "use find previous", "previous match", "go to the previous match", "command shift g", "shift command g": .findPrevious
        case "minimize", "minimize window", "minimize this window", "minimize the window", "command m": .minimize
        case "reopen closed tab", "reopen the last tab", "reopen the last closed tab", "reopen tab", "reopen the tab i just closed",
             "bring back the last closed tab", "bring back the tab i just closed", "restore the tab i just closed",
             "command shift t", "shift command t": .reopenTab
        case "command left", "command left arrow": .lineStart
        case "command right", "command right arrow": .lineEnd
        case "command up", "command up arrow": .documentStart
        case "command down", "command down arrow": .documentEnd
        case "command shift right", "command shift right arrow": .selectToLineEnd
        case "new", "new document", "command n": .new
        case "close", "close window", "close this window", "close the window", "command w": .close
        case "duplicate", "command d": .duplicate
        case "bookmark this page", "bookmark the current page", "add this page to bookmarks": .bookmark
        case "new tab", "open a new tab", "open another tab", "open a fresh tab", "open new tab", "command t": .newTab
        case "close tab", "close this tab", "close the tab", "close the current tab": .closeTab
        case "next tab", "switch to next tab", "go to the next tab", "switch to the next tab": .nextTab
        case "previous tab", "switch to previous tab", "go to the previous tab", "switch back to the previous tab", "switch to the previous tab": .previousTab
        case "reload", "refresh", "command r": .reload
        case "back", "go back", "go back a page", "go back one page", "back one page",
             "take me back a page", "take me back one page", "move back a page", "move back one page",
             "take me to the previous page", "take me to the page i was just on", "return to the previous page": .back
        case "forward", "go forward", "go forward a page", "go forward one page", "forward one page",
             "take me forward a page", "take me forward one page", "move forward a page", "move forward one page": .forward
        case "address bar", "location bar", "command l": .address
        case "actual size", "reset zoom", "reset the zoom": .resetZoom
        case "return", "enter": .enter
        case "escape", "esc": .escape
        case "tab": .tab
        case "shift tab": .shiftTab
        case "space", "space bar": .space
        case "up", "up arrow": .up
        case "down", "down arrow": .down
        case "left", "left arrow": .left
        case "right", "right arrow": .right
        case "delete", "backspace": .delete
        default: cursorMovement(phrase)
        }
    }

    private static func cursorMovement(_ phrase: String) -> Shortcut? {
        let selection = phrase.after("select to", "select through", "highlight to")
        guard let target = selection ?? phrase.after("move the cursor to", "move to", "jump to", "put the cursor at",
                                                     "put the insertion point at", "go to", "move the insertion point to") else { return nil }
        let words = target.split(separator: " ").filter { !["the", "this", "current", "of"].contains($0) }.joined(separator: " ")
        if selection != nil { return words == "end line" ? .selectToLineEnd : nil }
        return switch words {
        case "start line", "beginning line": .lineStart
        case "end line": .lineEnd
        case "start document", "beginning document", "top document": .documentStart
        case "end document", "bottom document": .documentEnd
        default: nil
        }
    }
}
