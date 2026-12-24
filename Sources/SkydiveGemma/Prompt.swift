// Decision and grounding prompts adapted from Skyfall (Kamil Pyc), MIT,
// commit 660335cb9220cb9ad1d5fc0aaf26fb249a54098d.
import Foundation

enum Prompt {
    static let ids = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmopqrstuvwxyz".map(String.init)
    static func prefix(_ options: [GemmaOption], app: String? = nil, synonyms: Bool = false) -> String {
        let lines = zip(ids, options).map { id, option in
            let role = literal(option.role), title = literal(option.label)
            return app == nil ? "\(id) \(role) \"\(title)\"" : "\(id): \(title) [\(role)]"
        }.joined(separator: "\n")
        if let app {
            return "<|turn>system\nIdentify which control in \(literal(app)) best matches the user's intended target. Match the meaning even if the wording is different. A different item, location, setting or operation is not a match. Reply with only the letter, or none if the target is missing.\n\(lines)<turn|>\n<|turn>user\n"
        }
        let missing = synonyms
            ? "A control may use synonyms, short names, icons or a related action. Match by function, not exact wording. If the specific target or action is missing, answer none."
            : "If no listed element fits the task, answer none."
        return "<|turn>system\nYou pick the UI element for the next step of a task. Elements of the frontmost screen, one per line as id role \"label\":\n\(lines)\n\(missing)\nReply with only the element id (a single letter), or none.<turn|>\n<|turn>user\n"
    }

    static func suffix(_ task: String) -> String {
        "\(task.replacingOccurrences(of: "<", with: "‹"))<turn|>\n<|turn>model\n"
    }

    // Preserve trained prompt rows while preventing embedded line/turn markup
    // from changing the number or role of options.
    private static func literal(_ value: String) -> String {
        value.replacingOccurrences(of: "<", with: "‹")
            .replacingOccurrences(of: "\"", with: "”")
            .components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
    }

    static func best(_ scores: [Double]) throws -> (Int, Double) {
        guard let peak = scores.max(), peak.isFinite, scores.allSatisfy(\.isFinite),
              let best = scores.firstIndex(of: peak) else { throw GemmaError("Invalid candidate scores") }
        return (best, 1 / scores.reduce(0) { $0 + exp($1 - peak) })
    }

    static func message(image: Data?, question: String) throws -> String {
        var content: [[String: String]] = []
        if let image { content.append(["type": "image", "blob": image.base64EncodedString()]) }
        content.append(["type": "text", "text": question])
        let data = try JSONSerialization.data(withJSONObject: ["role": "user", "content": content], options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func response(_ json: String) throws -> String {
        guard let decoded = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let object = decoded as? [String: Any] else {
            throw GemmaError("Invalid conversation response")
        }
        if let text = object["content"] as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let parts = object["content"] as? [[String: Any]] {
            return parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
                .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw GemmaError("No text in conversation response")
    }

    static func point(_ raw: String) throws -> GemmaPoint {
        // A single [y,x] pair on a 0–1000 grid. Never extract a coordinate
        // from an explanation, a refusal, or a list of alternatives.
        let bytes = Data(raw.utf8), decoder = JSONDecoder()
        let pair: [Int]?
        if let object = try? decoder.decode([String: [Int]].self, from: bytes), object.count == 1 {
            pair = object["point"]
        } else { pair = try? decoder.decode([Int].self, from: bytes) }
        guard let pair, pair.count == 2, pair.allSatisfy({ (0...1000).contains($0) }) else {
            throw GemmaError("I couldn’t identify a single location in this window.")
        }
        return GemmaPoint(x: Double(pair[1]) / 1000, y: Double(pair[0]) / 1000)
    }
}
