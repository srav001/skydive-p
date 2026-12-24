import Foundation
import Testing
@testable import SkydiveCore

private let mail = App("Mail", bundle: "com.apple.mail", pid: 23)
private let finder = App("Finder", bundle: "com.apple.finder", pid: 42)

@Test func namesKeepAccentsInTheirOwnSlots() throws {
    let intent = try #require(ControlIntent.parse("Reply to José about Jose"))
    let cases = [
        Control(1, role: "AXButton", label: "Reply", context: "Jose · From Jose"),
        Control(2, role: "AXButton", label: "Reply", context: "José · From Jose; cc José"),
        Control(3, role: "AXButton", label: "Reply", context: "Jose · From José")
    ]
    #expect(try intent.match(on: Screen(app: mail, controls: cases), menus: false)?.id == 3)
    let sender = try #require(ControlIntent.parse("Reply to the message from Quinn about the timetable"))
    let copied = Control(1, role: "AXButton", label: "Reply", context: "Quinn · timetable message · from Amy")
    #expect(!sender.accepts(copied, on: Screen(app: mail)))
}

@Test func locationIsNotASubstringOrAnExcludedOwner() throws {
    let intent = try #require(ControlIntent.parse("Rename the Budget file in Plans not on its copy under Old Plans"))
    let positive = Control(1, role: "AXButton", label: "Rename", owners: [
        .init("AXGroup", "Tools"), .init("AXRow", "Budget file"), .init("AXGroup", "Plans")
    ])
    let negative = Control(2, role: "AXButton", label: "Rename", context: "Old Plans · Budget file")
    let excluded = Control(3, role: "AXButton", label: "Rename", context: "Budget file · Plans · Old Plans")
    let screen = Screen(app: finder, controls: [negative, positive, excluded])
    #expect(try intent.match(on: screen, menus: false) == positive)
    #expect(positive.context == "Budget file")
    let long = String(repeating: "a", count: 80)
    let row = Control(4, role: "AXButton", label: "Reply", owners: [.init("AXRow", long + " Jr")])
    #expect(!NativeContext(row).names(long))
}

@Test func verbsCannotAddOrLoseDestructiveSteps() throws {
    #expect(ControlIntent.parse("Keep the West tab open") == nil)
    #expect(ControlIntent.parse("Archive this message, open it") == nil)
    #expect(ControlIntent.parse("Archive this message, open that") == nil)
    let mute = try #require(ControlIntent.parse("Silence this conversation"))
    let ignore = try #require(ControlIntent.parse("Ignore this conversation"))
    let item = Control(1, role: "AXMenuItem", label: "Ignore Conversation", context: "Message")
    let alert = Control(2, role: "AXButton", label: "Mute Conversation")
    let scene = Screen(app: mail, controls: [alert, item])
    #expect(try ignore.match(on: scene, menus: false) == item)
    #expect(try mute.match(on: scene, menus: false) == alert)
}

@Test func openingAFinderRowRequiresActivationNotSelection() throws {
    let item = Control(1, role: "AXRow", label: "Taxes", context: "Documents list · folder")
    let scene = Screen(app: finder, controls: [item])
    let open = try #require(ControlIntent.parse("Open the Taxes folder row"))
    let select = try #require(ControlIntent.parse("Select the Taxes folder row"))
    #expect(open.accepts(item, on: scene) && select.accepts(item, on: scene))
    #expect(open.click(for: item, in: finder) == .double)
    #expect(select.click(for: item, in: finder) == .single)
    let wrong = Proposal(.click(item, .single), on: scene, needsReview: true, evidence: .intent(open))
    #expect(throws: Guidance.self) { _ = try Safety.inspect(wrong, allowed: [finder.bundle]) }
}

@Test func incompleteMenusCannotProveUniquenessEvenAfterApproval() throws {
    let item = Control(1, role: "AXMenuItem", label: "Archive", source: .menu, context: "Message")
    let scene = Screen(app: mail, controls: [item], menusComplete: false)
    let intent = try #require(ControlIntent.parse("Archive this message"))
    #expect(try intent.match(on: scene, menus: true) == nil)
    let request = Proposal(.click(item, .single), on: scene)
    #expect(throws: Guidance.self) {
        _ = try Safety.authorize(request, allowed: [mail.bundle], confirmed: true, requestID: UUID(), next: nil)
    }
}

@Test func namedObjectsRequireTheirOwnRoleTitleAndContainer() throws {
    let notes = App("Notes", bundle: "com.apple.Notes")
    let intents: [(String, App, String, String, String, String, String)] = [
        ("Delete the Deposit note", notes, "Delete Note", "AXMenuItem", "Deposit note context menu",
         "AXMenuItem", "Deposit folder context menu"),
        ("Reply button for Marina schedule", mail, "Reply", "AXButton", "Marina schedule · From Alex",
         "AXMenuItem", "Marina schedule · From Alex"),
        ("Open the PDF named Case study in the file list", finder, "Case study.pdf", "AXRow", "File list · Team",
         "AXRow", "Sidebar · Favorites"),
        ("Open the Recipes folder", notes, "Recipes", "AXRow", "Folders", "AXGroup", "Folders"),
        ("Reply to the sender of the Salt message", mail, "Reply", "AXButton", "Salt · From Ola",
         "AXButton", "Salted · From Ola; cc Salt"),
        ("Archive Staff change from Mónica", mail, "Archive", "AXButton", "Staff change · From Mónica",
         "AXButton", "Staff change · From Monica; cc Mónica")
    ]
    for (request, app, label, role, group, other, nearby) in intents {
        let intent = try #require(ControlIntent.parse(request), "\(request)")
        let item = Control(1, role: role, label: label, context: group)
        let wrong = Control(2, role: other, label: label, context: nearby)
        let screen = Screen(app: app, controls: [wrong, item])
        #expect(try intent.match(on: screen, menus: false) == item, "\(request)")
        let proposal = Proposal(.click(wrong, intent.click(for: wrong, in: app)), on: screen,
                                needsReview: true, evidence: .intent(intent))
        #expect(throws: Guidance.self) {
            _ = try Safety.authorize(proposal, allowed: [app.bundle], confirmed: true, requestID: UUID(), next: nil)
        }
    }
}

@Test func aNamedDeleteCannotCrossIntoPermanentRemoval() throws {
    let intent = try #require(ControlIntent.parse("Move the Quote email to Trash"))
    let item = Control(1, role: "AXButton", label: "Delete", context: "Quote · From Vic")
    #expect(intent.accepts(item, on: Screen(app: mail, window: "Inbox")))
    #expect(!intent.accepts(item, on: Screen(app: mail, window: "Trash")))
    #expect(!intent.accepts(item, on: Screen(app: finder)))
}
