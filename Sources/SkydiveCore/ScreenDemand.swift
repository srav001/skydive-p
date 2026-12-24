import Foundation

/// Only an affirmative visual cue may start a data-free model load. This
/// has no desktop access and never forwards a draft to a model.
package enum ScreenDemand {
    private static let cues: Set<Substring> = [
        "screen", "screenshot", "page", "shown", "visible", "printed", "pictured", "scanned", "banner",
        "image", "picture", "photo", "photograph", "diagram", "illustration", "chart", "graph", "map", "logo",
        "figure", "plot", "scatterplot", "histogram", "dialog", "popup", "mockup",
        "document", "paragraph", "slide", "headline", "caption", "photos", "images", "figures", "photographs", "illustrations",
        "sign", "receipt", "invoice", "poster", "ad", "infographic", "table", "report",
        "sample", "price", "amount", "total", "error", "warning", "color", "colour", "shape", "icon",
        "above", "below", "beside", "corner", "red", "orange", "yellow", "green", "blue", "purple"
    ]

    static func asksForContent(_ text: String) -> Bool {
        let words = text.words
        guard words.after("compare", "look at", "translate", "make out", "extract", "pull out",
                          "the scanned") != nil ||
                (words.after("in the", "in this", "on this", "on the", "from this", "from the") != nil &&
                 [" what ", " when ", " where ", " which ", " how ", " why ", " is ", " are ", " does ", " do "].contains(where: words.contains)) ||
                words.hasPrefix("give me ") && (words.contains(" summary ") || words.contains(" description ")) ||
                words.hasPrefix("walk me through ") && words.contains(" illustrated ") else { return false }
        return !cues.isDisjoint(with: words.split(separator: " "))
    }

    package static func likely(_ draft: String) -> Bool {
        guard (8...960).contains(draft.utf8.count) else { return false }
        let text = Commands.body(draft.trimmed)
        let words = text.words
        let terms = Set(words.split(separator: " "))
        if terms.contains("full"), terms.contains("screen"), ["am", "is"].contains(words.split(separator: " ").first) {
            return false
        }
        guard !terms.isDisjoint(with: cues) || words.contains(" pop up ") || text.after("summarize", "describe") != nil,
              terms.isDisjoint(with: ["usually", "generally", "typically", "hypothetically", "private", "secret", "recovery"]),
              Commands.isQuestion(text), Commands.guidance(text) == nil,
              WindowFact(text) == nil, SettingQuestion(text) == nil, !RowReference.question(text),
              !Safety.sensitiveLabel(text), terms.isDisjoint(with: ["switch", "switches", "toggle", "toggles"]),
              text.after("how do i", "how can i", "where can i", "where do i") == nil else { return false }
        return true
    }
}
