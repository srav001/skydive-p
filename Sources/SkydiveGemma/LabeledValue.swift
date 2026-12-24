import Foundation

/// The only fast path for a label question is a single, complete "Label:
/// value" line. Never assemble a label and an unrelated nearby token.
package struct LabeledValue: Codable, Equatable, Sendable {
    private let label: String
    private enum Format: String, Codable { case any, time, date, when, count, numeric, percentage }
    private let format: Format

    package init?(_ question: String) {
        guard question.utf8.count <= 96 else { return nil }
        // Only discard references to the current view, never an owner,
        // date, selection or other qualifier that could alter the answer.
        let words = question.lowercased().trimmingCharacters(in: .whitespaces)
            .replacing(/^(?:hey, )?(?:(?:can|could|would) you )?(?:please )?/, with: "")
            .replacing(/(?:,? (?:please|again|for me|would you|could you))?[?.!]?\z/, with: "")
            .replacing(/[ ](?:(?:shown|listed|displayed) )?(?:here|there|on this one|(?:on|in|from) this (?:window|screen|page))\z/, with: "")
        let name: Substring
        var expected: Format = .any
        if let query = words.wholeMatch(of: /(?:tell me )?what (?:the )?(.+) is/) {
            name = query.1
        } else if let query = words.wholeMatch(of: /what does (?:the )?(.+) (?:say|show|read)/) {
            name = query.1
        } else if let query = words.wholeMatch(of: /(?:what|which) (.+) is (?:shown|listed|displayed)/) {
            name = query.1
        } else if let query = words.wholeMatch(of: /how many (.+) (?:are|are shown|are listed)/) {
            name = query.1
            expected = .count
        } else if let query = words.wholeMatch(of: /(?:tell me )?(what(?: time| date| percentage)?|when|how much)(?: is|['’]s| does it (?:say|show) for) (?:(?:listed|shown) as )?(?:the )?(.+)/) {
            name = query.2
            expected = switch query.1 {
            case "what time": .time
            case "what date": .date
            case "when": .when
            case "how much": .numeric
            case "what percentage": .percentage
            default: .any
            }
        } else if let query = words.wholeMatch(of: /read(?: me| out| out loud)? (?:the )?(.+?)(?: to me)?/) {
            name = query.1
        } else if let query = words.wholeMatch(of: /(?:tell me|give me|can i get) (?:the )?(?:value of (?:the )?)?(.+)/) {
            name = query.1
        } else { return nil }
        let excluded: Set<Substring> = ["on", "in", "from", "of", "and", "or", "this", "that", "here", "there", "my", "for",
                                        "which", "what", "is", "if", "not", "selected", "highlighted", "switch",
                                        "toggle", "row", "button"]
        let sensitive: Set<Substring> = ["pin", "secret", "token", "key", "recovery", "otp", "password", "passcode",
                                         "security", "verification", "authentication", "cvv"]
        guard name.wholeMatch(of: /[a-z][a-z0-9]*(?:[ -][a-z][a-z0-9]*){0,3}/) != nil,
              excluded.isDisjoint(with: name.split(separator: " ")),
              sensitive.isDisjoint(with: name.split(whereSeparator: { $0 == " " || $0 == "-" })) else { return nil }
        label = String(name)
        format = expected
    }

    /// Return the printed text unchanged. Never calculate a value or
    /// accept a free-form sentence as a price, time, date or measurement.
    private func compact(_ value: String) -> Bool {
        guard value.utf8.count <= 24 else { return false }
        let text = value.lowercased()
        if format == .any, value.wholeMatch(of: /[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*%?/) != nil { return true }
        if format == .count { return text.wholeMatch(of: /[0-9]+(?:,[0-9]{3})*/) != nil }
        if format == .percentage { return text.wholeMatch(of: /[-+]?[0-9]+(?:\.[0-9]+)? ?%/) != nil }
        if format == .any || format == .numeric,
           text.wholeMatch(of: /(?:(?:usd|eur|gbp|cad|aud|inr) |\p{Sc} ?)?[-+]?[0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?(?: ?(?:%|°[cf]|mm|cm|km|m|ft|kg|g|lb|lbs|ml|l|ms|s|min|hours?|days?|gb|mb|usd|eur|gbp))?/) != nil { return true }
        if format == .numeric { return false }
        if format != .date,
           text.wholeMatch(of: /(?:(?:[01]?[0-9]|2[0-3]):[0-5][0-9](?::[0-5][0-9])?|(?:0?[1-9]|1[0-2])(?::[0-5][0-9](?::[0-5][0-9])?)? ?[ap]m)(?: (?:[ecmp][ds]?t|gmt|utc))?/) != nil {
            return true
        }
        guard format != .time else { return false }
        if format == .when, text.wholeMatch(of: /today|tomorrow|monday|tuesday|wednesday|thursday|friday|saturday|sunday/) != nil { return true }
        if text.wholeMatch(of: /[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])/) != nil { return true }
        if let m = text.wholeMatch(of: /([0-9]{1,2})\/([0-9]{1,2})\/[0-9]{4}/), let a = Int(m.1), let b = Int(m.2) {
            return (1...12).contains(min(a, b)) && (1...31).contains(max(a, b))
        }
        guard let date = text.wholeMatch(of: /(?:([a-z]+)\.? ([0-9]{1,2})|([0-9]{1,2}) ([a-z]+)\.?)(?:,? [0-9]{4})?/),
              let name = date.1 ?? date.4, let number = date.2 ?? date.3, let day = Int(number),
              (1...31).contains(day) else { return false }
        return name.wholeMatch(of: /jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?/) != nil
    }

    package func read(_ lines: [(String, Float)], onDuplicate: String? = nil) -> String? {
        var match: (Substring, Float)?
        var fields = Set<String>(), conflict = false
        for (line, confidence) in lines {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let field = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() else { continue }
            if field != label {
                // A misheard name can otherwise make the model guess among
                // several values. A one-letter difference may only prevent
                // a guess, never select a value or override an exact label.
                if match == nil, !conflict, onDuplicate != nil, parts.count == 2,
                   field.utf8.count >= 4, abs(field.utf8.count - label.utf8.count) <= 1,
                   !fields.insert(field).inserted {
                    conflict = field.difference(from: label).count <= (field.count == label.count ? 2 : 1)
                }
                continue
            }
            // A second match is ambiguous even if one line was less legible.
            guard match == nil else { return onDuplicate }
            match = (parts.count == 2 ? parts[1] : "", confidence)
        }
        guard let (raw, confidence) = match else { return conflict ? onDuplicate : nil }
        guard confidence >= 0.9 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        return compact(value) ? value : nil
    }
}
