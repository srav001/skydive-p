import Testing
@testable import SkydiveCore

@Test(arguments: [
    ("Hang on, could I have the 12th item?", nil, 11),
    ("I'd rather try the link immediately before that one instead, thanks.", 5, 4),
    ("Give me the row three places below the second row.", nil, 4),
    ("Let's take the one just after the third-to-last option.", nil, 11),
    ("Could we pick the button two steps up from here?", 9, 7),
    ("The sixth choice, not the second, please.", 1, 5),
    ("Not that item; the seventh one.", 1, 6)
] as [(String, Int?, Int)])
func choicePhrasesCompose(_ sample: (String, Int?, Int)) {
    let (request, current, expected) = sample
    guard case .pick(let pick) = FollowUp(request) else {
        Issue.record("Not a choice: \(request)")
        return
    }
    let role = request.contains("row") ? "AXRow" : request.contains("button") ? "AXButton" : "AXLink"
    #expect(pick.index(count: 13, current: current, roleAt: { _ in role }) == expected)
}

@Test(arguments: [
    "The option just before it.",
    "The row one place down from here.",
    "The button three places below that one.",
    "Not that option; select the fifth choice.",
    "Select the second choice, not the third."
])
func relativeChoicesAndCorrectionsRequireAPriorChoice(_ request: String) {
    guard case .pick(let pick) = FollowUp(request) else {
        Issue.record("Not a choice: \(request)")
        return
    }
    #expect(pick.index(count: 6, current: nil, roleAt: { _ in "AXRow" }) == nil)
}

@Test(arguments: [
    "No second button.",
    "Not this",
    "Open. The second link.",
    "Open the second result, or the third.",
    "Please, don't choose the second one.",
    "The option two spots below this or that one.",
    "The result above these two links.",
    "The third link from the bottom from the top.",
    "Not that link; the second one or the third.",
    "Option five, not one, unless that changed.",
    "Select the third item if it loads.",
    "Please take whichever result is fastest.",
    "Select the top option two to last."
])
func ambiguousChoicePhrasesAreNeverPicks(_ request: String) {
    if case .pick = FollowUp(request) { Issue.record("Ambiguous choice: \(request)") }
}

@Test(arguments: [
    "Open Notes",
    "Click ‘Second’",
    "Click the first draft",
    "Can I open tab 2?",
    "Move up two links",
    "Click the button above Save",
    "Can you type option three?"
])
func ordinaryCommandsAreNotContextualChoices(_ request: String) {
    #expect(FollowUp(request) == nil)
}

@Test func offsetsCannotRescueMissingOrOutOfBoundsAnchors() {
    guard case .pick(let before) = FollowUp("The result one before the sixth one."),
          case .pick(let after) = FollowUp("The option one after that."),
          case .pick(let corrected) = FollowUp("Not that choice; the second choice."),
          case .pick(let qualified) = FollowUp("Pick the third one in the results.") else {
        Issue.record("Expected contextual picks")
        return
    }
    #expect(before.index(count: 5, current: nil, roleAt: { _ in nil }) == nil)
    #expect(after.index(count: 5, current: 4, roleAt: { _ in nil }) == nil)
    #expect(after.index(count: 5, current: -1, roleAt: { _ in nil }) == nil)
    #expect(corrected.index(count: 5, current: 1, roleAt: { _ in nil }) == nil)
    #expect(qualified.resultsOnly)
}

@Test func aChoiceChecksRoleAtEachNamedPosition() throws {
    let roles = ["AXRow", "AXButton", "AXRow", "AXButton"]
    func index(_ text: String, current: Int? = nil) throws -> Int? {
        guard case .pick(let pick) = FollowUp(text) else { throw Guidance("Not a choice: \(text)") }
        return pick.index(count: roles.count, current: current) { roles[$0] }
    }
    #expect(try index("The row just after the second button.") == 2)
    #expect(try index("The row just after the second row.") == nil)
    #expect(try index("The button just after the second button.") == nil)
    #expect(try index("The row just after that button.", current: 1) == 2)
    #expect(try index("The row just before that row.", current: 3) == nil)
    #expect(try index("Not that row; the fourth button.", current: 0) == 3)
    #expect(try index("Not that row; the fourth button.", current: 1) == nil)
}
