import Foundation

/// Answer from actual control states first. A visual group of unknown
/// size can only be described as the subset we could read.
package struct SettingQuestion {
    private let name: String?
    private let count: Int?
    private let wanted: Bool
    package let canReadSwitches: Bool

    package init?(_ question: String) {
        let trimmed = question.trimmingCharacters(in: CharacterSet(charactersIn: "?.!"))
        let words = trimmed.words
        guard let state = words.split(separator: " ").last, ["on", "off", "checked", "unchecked"].contains(state)
        else { return nil }
        wanted = state == "on" || state == "checked"
        let switches = ["switches", "switch", "toggle", "toggles"]
        if let text = words.after("which of the", "which", "what"),
           let subject = text.before("are " + state, "is " + state) {
            let terms = subject.split(separator: " ")
            guard let last = terms.last else { return nil }
            let noun = String(last)
            guard switches.contains(noun) || ["checkbox", "checkboxes"].contains(noun) else { return nil }
            name = nil
            if terms.count > 1 {
                let numbers = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
                guard terms.count == 2, let n = Int(terms[0]) ?? numbers.firstIndex(of: String(terms[0])), n > 0 else { return nil }
                count = n
            } else { count = nil }
            canReadSwitches = switches.contains(noun)
        } else {
            guard let text = trimmed.after("is"), let label = text.before(String(state)) else { return nil }
            name = label.unquoted
            count = nil
            canReadSwitches = ["switch", "toggle"].contains(SpokenLabel(label).role)
        }
    }

    package func visualAnswer(_ values: [String: Bool]) throws -> String? {
        guard canReadSwitches else { return nil }
        let switches = values.keys.sorted().map {
            Control(-1, role: "AXSwitch", label: $0, source: .vision, isOn: values[$0])
        }
        guard let result = try answer(in: switches, complete: true) else { return nil }
        if name != nil || count != nil { return result }
        return "Of the \(switches.count) switches I could read:\n" + result
    }

    package func answer(in controls: [Control], complete: Bool) throws -> String? {
        if let name {
            guard let item = try Targeting.exact(name, in: controls) else { return nil }
            guard let on = item.isOn else { return "I can’t verify whether \(item.title) is on or off." }
            return "\(on == wanted ? "Yes" : "No"). \(item.title) is \(on ? "on" : "off")."
        }
        let items = controls.filter { $0.role == "AXCheckBox" || $0.role == "AXSwitch" }
        guard complete, !items.isEmpty, count == nil || count == items.count,
              items.allSatisfy({ $0.isOn != nil && !$0.label.isEmpty }),
              Set(items.map { $0.label.lowercased() }).count == items.count else { return nil }
        let names = items.filter { $0.isOn == wanted }.map(\.label)
        if !names.isEmpty { return (wanted ? "On: " : "Off: ") + names.joined(separator: ", ") }
        return "None of the switches I can read are \(wanted ? "on" : "off")."
    }
}
