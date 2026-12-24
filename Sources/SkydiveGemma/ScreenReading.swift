import CoreGraphics
import Foundation

/// The same constrained, read-only lookup for native text and Vision boxes.
/// No geometry or text returned here can identify a control to act on.
package enum ScreenReading: Codable, Sendable {
    case label(LabeledValue)
    case status(String)

    package typealias Line = (text: String, confidence: Float, box: CGRect)
    package static let unclear = "I can’t match that status to a single visible row."
    package static let duplicate = "More than one label matches. Name the row or section."

    package init?(_ question: String) {
        if let label = LabeledValue(question) { self = .label(label); return }
        let question = question.lowercased().hasPrefix("tell me ") ? String(question.dropFirst(8)) : question
        guard question.utf8.count <= 96,
              let match = question.lowercased().trimmingCharacters(in: .whitespaces).wholeMatch(
                of: /which [a-z]+(?: [a-z]+){0,2}? (?:is (?:currently )?|has (?:the )?status )([a-z]+(?: [a-z]+){0,3})[?.!]?/),
              Set(["and", "or", "selected", "highlighted", "focused", "password", "pin", "token", "secret"])
                  .isDisjoint(with: question.lowercased().split { !$0.isLetter }.map(String.init))
        else { return nil }
        self = .status(String(match.1))
    }

    package func read(_ lines: [Line], in bounds: CGRect) -> String? {
        switch self {
        case .label(let label):
            return label.read(lines.compactMap { bounds.contains($0.box) ? ($0.text, $0.confidence) : nil },
                              onDuplicate: Self.duplicate)
        case .status(let state):
            return Self.row(for: state, lines: lines, in: bounds)
        }
    }

    /// Text recognizers often emit columns in reading order, not adjacent
    /// cells. Require two corroborating rows before interpreting a table.
    private static func row(for state: String, lines: [Line], in bounds: CGRect) -> String? {
        var rows: [[Line]] = []
        for item in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let last = rows.last?.first?.box,
               abs(last.midY - item.box.midY) <= min(last.height, item.box.height) * 0.45 {
                rows[rows.count - 1].append(item)
            } else { rows.append([item]) }
        }
        var table: [Int] = []
        for i in rows.indices where rows[i].count == 2 {
            rows[i].sort { $0.box.minX < $1.box.minX }
            guard i > 0, rows[i - 1].count == 2 else { continue }
            let a = rows[i - 1], b = rows[i]
            let h = max(a[0].box.height, b[0].box.height)
            guard b[0].box.midY - a[0].box.midY <= 4 * h,
                  abs(a[0].box.minX - b[0].box.minX) < 0.45 * h,
                  abs(a[1].box.minX - b[1].box.minX) < 0.45 * h,
                  max(a[0].box.maxX, b[0].box.maxX) < min(a[1].box.minX, b[1].box.minX) else { continue }
            if table.last != i - 1 { table.append(i - 1) }
            table.append(i)
        }
        let matches = lines.filter { $0.text.lowercased() == state }
        // A non-table question belongs to the general visual model. Once
        // a table is evident, don't make it guess through missing evidence.
        guard !table.isEmpty else { return nil }
        guard matches.count == 1, let index = table.first(where: { rows[$0][1].text.lowercased() == state }),
              rows[index].allSatisfy({ $0.confidence >= 0.9 && bounds.contains($0.box) }) else { return unclear }
        let name = rows[index][0].text
        guard name.utf8.count <= 48,
              name.wholeMatch(of: /[\p{L}\d]+(?:[ .'-][\p{L}\d]+){0,5}/) != nil,
              name.lowercased().firstMatch(of: /^(?:select|tap|press|click|type|open|send|ignore|run|allow|enter)\s/) == nil,
              table.filter({ rows[$0][0].text.caseInsensitiveCompare(name) == .orderedSame }).count == 1
        else { return unclear }
        return name
    }
}
