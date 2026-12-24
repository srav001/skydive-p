import Foundation

struct MessageRequest: Equatable, Sendable {
    let text: String?
    let send: Bool

    private static let field = #"(?:chat\s+input|input\s+chat|chat|message|prompt|text|input|compose)(?:\s+(?:input|text))?\s+(?:box|field|area|control)|input|composer"#
    private static let app = #"(?:the\s+)?chat\s*(?:g\s*p\s*t|gee\s+pee\s+tee)(?:\s+(?:desktop\s+)?(?:app|application))?\b"# +
        #"(?:(?:['’]s)?\s+(?:"# + field + #")\b)?"#
    private static let destination = #"(?:to|in|into|on|using|with|via)\s+"# + app
    private static let end = #"[\s.!?]*+\z"#
    private static let divider = #"[\s,;:.!?]*+"#
    private static let join = #"(?:and\s+then|and|then)\s+"#
    private static let location = #"(?:in|into|at)\s+(?:the\s+)?(?:"# + field + #")\b"#
    private static let scope = rx(#"(?:(?:open|launch|switch to|go to)\s+"# + app + divider + join
        + #"|use\s+"# + app + #"\s+(?:to\s+|for this[.,:]\s*)|(?:(?:in|on|using)\s+)?"# + app + divider + #"(?:[—–]\s*)?)"#)
    private static let place = rx(location + divider)
    private static let politeness = rx(#"(?:(?:could|can|would|will)\s+you|to|please,?|just|kindly)\s++"#)
    private static let verb = rx(#"\b(?:(?:type|write|enter) and send|send|ask|message|tell|prompt|submit|post|type|write|draft only|draft|enter|compose|put|paste|fill|set up)\b"#)
    private static let sendVerbs: Set<String> = ["send", "ask", "message", "tell", "prompt", "submit", "post"]
    private static let object = #"(?:it\s+)?(?:an?|the|this|my|new)\s+(?:(?:new|following|literal|chat)\s+)?(?:message|prompt|question|draft|text)"#
    private static let bodyFollows = #"(?=\s+(?:"# + destination
        + #"|saying\b|that says\b|with (?:the )?text\b|colon\b)|\s*[:;,])"#
    private static let wrapper = rx("(?:" + object + #"|this|something|message)"# + bodyFollows + "|" + object + "(?=" + end + ")")
    private static let prefixTarget = rx(destination + divider)
    private static let addressee = rx(app + divider)
    private static let instructionTarget = rx(app + #"\s+to\s+"#)
    private static let directVerbs: Set<String> = ["send", "ask", "message", "tell", "prompt", "fill"]
    private static let suffixTarget = rx(#"(?<!\s)\s++(?:"# + location + #"\s+)?"# + destination + end)
    private static let anyTarget = rx(#"\b"# + destination)
    private static let anyAddressee = rx(#"\b(?:send|ask|tell|message|prompt)\s+"# + app)
    private static let separator = rx(#"\s*+(?:[:;,]|colon\b)?\s*+"#)
    private static let introducer = rx(#"(?:saying|that says|exactly(?=\s*:)|with (?:the )?text|with the following(?: text)?)\b"#)
    private static let fillWith = rx(#"with\s+"#)
    private static let standaloneCourtesy = rx(#"for me"# + end)
    private static let recipient = rx(#"(?:me|us|him|her|them)\b"#)
    private static let draftOnly = #"(?:draft only|without (?:sending(?: it)?|hitting send|pressing send)|(?:but\s+)?leave it unsent|(?:then )?wait for me|(?:(?:and|but)\s+)?(?:do not|don['’]t) (?:send|submit|post)(?: it)?(?: yet)?)"#
    private static let draftClause = rx(draftOnly + #"(?=[.,:;]|\s*$)"# + divider)
    private static let incompleteField = rx(#"(?:in|into)\s+(?:the\s+)?(?:chat|message|input|prompt)\b[^,;:]*?…?\s*$"#)
    private static let draftTail = rx(#"(?<!\s)(?:\s*+[,;]\s*+|\s++)"# + draftOnly + end)
    private static let quotedDraftTail = rx(#"[,;\s]*"# + draftOnly + end)
    private static let courtesy = rx(#"[,;\s]+(?:please|for me)"# + end)
    private static let submission = #"(?:(?:send|submit|post)(?:\s+it|\s+the message)?|(?:click|press|hit|tap)\s+(?:the\s+)?send(?:\s+button)?)(?:\s+now)?"# + end
    private static let sendTail = rx(#"[,;\s]*(?:"# + join + #")?"# + submission)
    private static let ambiguousSend = rx(#"\b"# + join + submission)
    private static let empty = rx(end)
    private static let unresolved = rx(#"(?:it|this|that|(?:my|the|this|that|current|existing|previous|selected|copied|highlighted|above)(?:\s+(?:current|existing|previous|selected|copied|highlighted|above))?\s+(?:message|draft|text|selection|prompt|question|clipboard|contents)|(?:the\s+)?clipboard(?:\s+contents)?|whatever(?:'s| is) (?:there|in (?:the )?clipboard)|what(?:'s| is) (?:already\s+)?(?:there|in (?:the )?clipboard))"# + end)
    private static let unsafeStart = rx(#"(?:don['’]t|do not|never|if|when|unless|only if|wait until)\b"#)
    private static let unsafeRemainder = rx(
        #"(?:(?:^|[,;]|\b(?:and|then|but)\s+)\s*(?:provided|once|wait)|\b(?:only after|(?:once|after)\s+I\s+(?:confirm|approve|say)))\b"#)
    private static let destinationLike = try! NSRegularExpression(
        pattern: #"\b(?:in|into|to|on)\s+(?:the\s+)?[\p{Lu}][\p{L}\p{N}]*\b"#)
    private static let appSupport = rx(#"support\b"#)

    private static func rx(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    // Preparing an editor and dictating into it are different operations.
    // Bind deictic phrases ("this chat", "here") to the verified foreground
    // composer. Never pass positioning words to the free-text payload parser.
    private static let cursor = #"(?:the |my )?(?:cursor|caret|insertion point|typing cursor|text cursor)"#
    private static let chat = #"(?:this |the |my )?(?:chat\s*(?:g\s*p\s*t|gee pee tee)(?: (?:app|window|chat|conversation))?|(?:current )?(?:chat|conversation))"#
    private static let atChat = #"(?:(?: here)? (?:in|on|into) "# + chat + #"| here)"#
    private static let focus = rx(#"\A(?:in "# + chat + #",? )?(?:(?:put|move|place) "# + cursor +
        #" (?:in|into)|(?:click|tap) (?:in|inside)|focus(?: on)?) (?:the )?(?:"# +
        chat + #"(?:['’]s)? )?(?:"# + field + #")(?:"# + atChat + #")?\z"#)
    private static let start = rx(#"\A(?:(?:(?:let me |get me ready to )(?:start )?(?:typing|writing|dictating|type|write|dictate|compose|draft)|start(?: typing| writing| dictating)?)(?: (?:a |my |the )?(?:new )?(?:message|prompt))?"#
        + atChat + #"|get "# + chat + #" ready for (?:dictation|typing))\z"#)
    private static let position = rx(cursor + #"\b"#)

    static func setup(_ input: String) -> Command.ChatTarget? {
        guard input.utf8.count <= 220,
              ["chat", "conversation", "message", "prompt", "composer"].contains(where: { input.localizedCaseInsensitiveContains($0) })
        else { return nil }
        let range = NSRange(input.startIndex..., in: input)
        if focus.firstMatch(in: input, range: range) != nil { return .focus }
        if start.firstMatch(in: input, range: range) != nil { return .here }
        return nil
    }

    /// Without an app name, only a verified foreground chat is eligible.
    /// Never infer a recipient or split a payload into commands.
    static func here(_ input: String) throws -> Self? {
        let payload: String
        let send = input.after("send") != nil
        if let object = input.after("write", "draft", "compose", "send") {
            if ["a message", "a new message", "a chat message"].contains(Commands.phrase(object).lowercased()) {
                return Self(text: nil, send: send)
            }
            guard let message = object.after("a message", "a new message", "a chat message"),
                  let body = message.after("saying", "that says", "with the text") else { return nil }
            payload = body
        } else if let put = input.after("put"),
                  let box = Commands.phrase(put).before("message box", "chat box", "message field"),
                  let body = box.before("in the", "into the", "in", "into") {
            payload = body
        } else { return nil }
        let clarify = Guidance("Put the exact message in quotes, or name the app and the field.")
        guard let scan = Commands.scan(payload) else { throw clarify }
        if let quote = scan.first {
            guard quote.lowerBound == payload.startIndex,
                  Commands.phrase(String(payload[quote.upperBound...])).isEmpty else { throw clarify }
            let text = String(payload[quote]).unquoted
            guard !text.trimmed.isEmpty else { throw clarify }
            return Self(text: text, send: send)
        }
        let range = NSRange(payload.startIndex..., in: payload)
        guard position.firstMatch(in: payload, options: .anchored, range: range) == nil,
              unresolved.firstMatch(in: payload, options: .anchored, range: range) == nil,
              ambiguousSend.firstMatch(in: payload, range: range) == nil,
              destinationLike.firstMatch(in: payload, range: range) == nil,
              !Commands.constrained(payload), !Commands.needsDictationReview(payload) else { throw clarify }
        return Self(text: payload, send: send)
    }

    static func parse(_ input: String) throws -> Self? {
        guard input.range(of: "chat", options: .caseInsensitive) != nil else { return nil }
        let input = Commands.body(input.trimmed)
        let scan = Commands.scan(input)
        let raw = input as NSString
        let visible = scan?.visible ?? input
        let quote = scan?.first.map { NSRange($0, in: input) }
        var start = 0, stop = raw.length

        func match(_ pattern: NSRegularExpression, anchored: Bool = true) -> NSRange? {
            pattern.firstMatch(in: visible, options: anchored ? .anchored : [],
                               range: NSRange(start..<stop))?.range
        }

        @discardableResult func take(_ pattern: NSRegularExpression) -> Bool {
            guard let range = match(pattern) else { return false }
            start = NSMaxRange(range)
            return true
        }

        let clarify = Guidance("Give one ChatGPT message. Put the message in quotes and say whether to draft or send it.")
        let onlyDraft = take(draftClause)
        while take(politeness) {}
        let front = take(scope)
        if front, match(incompleteField) != nil, match(verb, anchored: false) == nil {
            return Self(text: nil, send: false)
        }
        if front { take(place); while take(politeness) {} }
        let actionStart = start
        guard take(verb) else {
            if match(unsafeStart) != nil,
               front || match(anyTarget, anchored: false) != nil || match(anyAddressee, anchored: false) != nil {
                throw clarify
            }
            return nil
        }
        let action = raw.substring(with: NSRange(actionStart..<start)).lowercased()
        var send = sendVerbs.contains(action) || action.hasSuffix(" and send")
        take(separator)
        if !front && directVerbs.contains(action) && match(recipient) != nil { return nil }
        if take(wrapper) {
            take(separator)
            if take(introducer) { take(separator) }
        }
        let directed = !front && (action == "ask" || action == "tell") && take(instructionTarget)
        let target = directed || take(prefixTarget) || (!front && directVerbs.contains(action) && take(addressee))
        if front && target { throw clarify }
        if front || target {
            if target && match(appSupport) != nil { return nil }
            if !take(place), match(destinationLike) != nil { throw clarify }
            if take(draftClause), send { throw clarify }
            if action == "fill" { take(fillWith) }
            let wrapped = take(wrapper)
            if wrapped { take(separator) }
            if (wrapped || target) && take(introducer) { take(separator) }
        }

        // A terminal app name can identify the destination only when no
        // leading scope has already established where the text goes.
        if !front && !target {
            if let suffix = match(suffixTarget, anchored: false) {
                // Another apparent destination makes a trailing scope ambiguous.
                if quote == nil, destinationLike.firstMatch(in: visible, range: NSRange(start..<suffix.location)) != nil {
                    throw clarify
                }
                stop = suffix.location
            } else if let quote, quote.location == start, match(anyTarget, anchored: false) != nil {
                start = NSMaxRange(quote)
                take(separator)
                guard take(prefixTarget) else { throw clarify }
                return try finishQuoted(raw.substring(with: quote).unquoted)
            } else {
                if match(anyTarget, anchored: false) != nil { throw clarify }
                return nil
            }
        }
        func finishQuoted(_ text: String) throws -> Self {
            if !take(empty) && !take(courtesy) {
                if take(quotedDraftTail) { guard !send else { throw clarify } }
                else if !onlyDraft && take(sendTail) { send = true }
                else { throw clarify }
            }
            guard !onlyDraft || !send else { throw clarify }
            return Self(text: text.trimmed.isEmpty ? nil : text, send: send)
        }

        guard scan != nil, !onlyDraft || !send else { throw clarify }
        if let quote, quote.location == start {
            start = NSMaxRange(quote)
            return try finishQuoted(raw.substring(with: quote).unquoted)
        }

        // Unquoted words can request draft-only, but can never add a send
        // action. Treat the rest as literal text, not a command sequence.
        if let draft = match(draftTail, anchored: false) {
            guard !send else { throw clarify }
            stop = draft.location
        }
        if match(empty) != nil || match(standaloneCourtesy) != nil { return Self(text: nil, send: send) }
        let text = raw.substring(with: NSRange(start..<stop)).trimmed
        if action == "put" && match(position) != nil || match(unresolved) != nil ||
            (send && (match(unsafeRemainder, anchored: false) != nil || Commands.constrained(text))) {
            throw clarify
        }
        return Self(text: text, send: send)
    }
}
