import Foundation

extension App {
    /// The unified desktop app and standalone Codex have shared an identifier.
    /// Neither the bundle ID nor an app's display name alone identifies a chat.
    package var isChatGPT: Bool {
        Self.nameKey(name) == "chatgpt" &&
            ["com.openai.chat", "com.openai.chatgpt", "com.openai.codex"].contains(bundle.lowercased())
    }
}

/// A message is not a generic Type followed by Return. Only the native
/// composer and its Send button are eligible, never a search, task or menu.
package enum ChatComposer {
    static let missing = Guidance("Open a ChatGPT conversation with an empty message box, then try again.")
    static let noSend = Guidance("I left the draft in ChatGPT. I couldn’t verify one Send button.")

    private static func check(_ screen: Screen) throws {
        guard screen.app.isChatGPT, WindowProof(screen) != nil, screen.scanComplete else { throw missing }
        guard !screen.controls.contains(where: { control in
            guard control.role == "AXButton" else { return false }
            let label = control.label.words
            return ["remove attachment", "remove file", "remove image", "remove upload"].contains {
                label == $0 || label.hasPrefix($0 + " ")
            }
        }) else { throw Guidance("Remove the attachments first. I can only verify the message text.") }
    }

    package static func placeholder(_ text: String) -> Bool {
        ["ask anything", "ask chatgpt", "ask chatgpt anything", "message chatgpt", "chatgpt message"].contains(text.words)
    }

    /// Only an empty, otherwise unidentified native editor may need OCR.
    /// A placeholder elsewhere in the transcript is not evidence for it.
    package static func unnamedEditor(on screen: Screen) throws -> Control {
        try check(screen)
        let editors = screen.controls.filter { $0.editable && !$0.isSearchField && $0.source == .accessibility }
        guard editors.count == 1, let field = editors.first,
              ["AXTextArea", "AXTextField", "AXEditableText"].contains(field.role),
              field.label.trimmed.isEmpty, field.identifier != "prompt-textarea",
              !field.rect.isEmpty, screen.bounds.contains(field.rect) else { throw missing }
        return field
    }

    package static func field(on screen: Screen, afterInsertion: Bool = false, byPlaceholder: Bool = false) throws -> Control {
        if byPlaceholder {
            guard !afterInsertion else { throw missing }
            return try unnamedEditor(on: screen)
        }
        try check(screen)
        let fields = screen.controls.filter { field in
            guard field.source == .accessibility, ["AXTextArea", "AXTextField", "AXEditableText"].contains(field.role),
                  !field.isSearchField else { return false }
            let name = field.label.words
            if placeholder(name) || field.identifier == "prompt-textarea" { return true }
            // A placeholder can vanish once an edit is made. The executor
            // must still match the exact AX element and verified insertion.
            if afterInsertion && field.focused && name.isEmpty { return true }
            guard screen.app.bundle.lowercased() != "com.openai.codex" else { return false }
            return ["message", "message input", "type a message", "chat input"].contains(name)
        }
        guard fields.count == 1, !afterInsertion || fields[0].focused else { throw missing }
        return fields[0]
    }

    package static func send(_ text: String, on screen: Screen) throws -> Action {
        let field = try field(on: screen, afterInsertion: true)
        let buttons = screen.controls.filter {
            $0.source == .accessibility && $0.role == "AXButton" &&
                ["send", "send message", "send prompt"].contains($0.label.words)
        }
        guard buttons.count == 1 else { throw noSend }
        return .sendMessage(text, field: field, button: buttons[0])
    }
}
