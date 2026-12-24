import Foundation
import Testing
@testable import SkydiveCore

@Test func onlyFixedFinderFoldersAreLocations() throws {
    #expect(try Commands.parse("Open Finder and show me the Downloads folder in list view.") ==
        [.folder(.downloads), .menu("View", item: "as List")])
    #expect(try Commands.parse("In Finder, go to Documents") == [.folder(.documents)])
    #expect(try Commands.parse("Open my Home folder in Finder") == [.folder(.home)])
    #expect(try Commands.parse("Show the Applications folder in column view") ==
        [.folder(.applications), .menu("View", item: "as Columns")])
    #expect(try Commands.parse("Open “Downloads”") == [.open("Downloads", applicationOnly: false)])
    #expect(try Commands.parse("Open Downloads/Archive") == [.open("Downloads/Archive", applicationOnly: false)])
    #expect(try Commands.parse("Go to Home") == [.open("Home", applicationOnly: false)])
}

@Test func incompleteMultiStepInstructionsCannotRunAPrefix() throws {
    for blocked in ["Open Finder and sort this however you like", "Open Notes and copy it to an existing document in Pages",
                    "Open Mail then improvise the subject", "Fix my settings and click Send", "Select all and format nicely"] {
        #expect(throws: Guidance.self) { try Commands.parse(blocked) }
    }
    #expect(try Commands.parse("Open Calculator, please.") == [.open("Calculator")])
    #expect(try Commands.parse("Click Privacy and Security") == [.interact("Privacy and Security", .single)])
}

@Test func compound() throws {
    #expect(try Commands.parse("Open TextEdit, then press command N and type “Hello world”.") ==
        [.open("TextEdit"), .key(.new), .type("Hello world", field: nil)])
    #expect(try Commands.parse("Please launch Music. Click Play, then scroll down.") ==
        [.open("Music"), .interact("Play", .single), .scroll(.down)])
    #expect(try Commands.parse("Click Add to Cart and then press Return.") ==
        [.interact("Add to Cart", .single), .key(.enter)])
    #expect(try Commands.parse("Press 7") == [.interact("7", .single)])
    #expect(try Commands.parse("Turn on Wi-Fi") == [.toggle("Wi-Fi", true)])
    #expect(try Commands.parse("Drag report.pdf to Archive") == [.drag("report.pdf", "Archive")])
}

@Test func literalTranscription() throws {
    #expect(try Commands.parse(#"type "Review, then send and press return" then click Cancel"#) ==
        [.type("Review, then send and press return", field: nil), .interact("Cancel", .single)])
    #expect(try Commands.parse("type Open Mail, then click Send") == [.type("Open Mail, then click Send", field: nil)])
    #expect(try Commands.parse(#"type "Élodie" into Full name"#) == [.type("Élodie", field: "Full name")])
    #expect(try Commands.parse("Click “R&D — 2026!”") == [.interact("R&D — 2026!", .single, literal: true)])
}

@Test func documentContentsAreNeverReinterpretedAsDestinations() throws {
    let note: [Command] = [.open("Notes"), .key(.new)]
    for literal in ["the selected text", "it", "Put a card into the box", "Click Send, then open Mail"] {
        #expect(try Commands.parse("Make a note saying “\(literal)”") == note + [.type(literal, field: nil)])
    }
    #expect(try Commands.parse("Write a note saying Put a card into a new note") ==
        note + [.type("Put a card into a new note", field: nil)])
    #expect(try Commands.parse("Write exactly: Put a card into the box then click Send") ==
        [.type("Put a card into the box then click Send", field: nil)])
    #expect(try Commands.parse("Make a note containing the selected text") ==
        [.key(.copy)] + note + [.key(.paste)])
    #expect(try Commands.parse("Put “it” into a new note") == note + [.type("it", field: nil)])
    #expect(try Commands.parse("Copy to a new note") == [.key(.copy)] + note + [.key(.paste)])
    #expect(try Commands.parse("Paste into a new note") == note + [.key(.paste)])
    #expect(try Commands.parse("Copy the selected text and put it into a new note") ==
        [.key(.copy)] + note + [.key(.paste)])
    #expect(throws: Guidance.self) { try Commands.parse("Put it into a new note") }
    #expect(throws: Guidance.self) { try Commands.parse("Write a note saying “hello” instead of “goodbye”") }
}

@Test func webAddresses() {
    #expect(Planner.webURL("mailto:example.com") == nil)
    #expect(Planner.webURL("file:///etc/hosts") == nil)
    #expect(Planner.webURL("https://user@example.com") == nil)
    #expect(Planner.webURL("github.com/org/name")?.absoluteString == "https://github.com/org/name")
    #expect(Planner.webURL("swift.dev/guide")?.host == "swift.dev")
    #expect(Planner.webURL("http://localhost:3000/")?.port == 3000)
    for target in ["report.pdf", "slides.pages", "Meeting.txt", "source.swift", "photo.jpg",
                   "http://example..com", "https://example.org:65536", "file://my.document"] {
        #expect(Planner.webURL(target) == nil)
    }
}

@Test func exactTargets() throws {
    let a = Control(1, role: "AXButton", label: "Save…")
    let b = Control(2, role: "AXButton", label: "Save")
    let c = Control(3, role: "AXButton", label: "+")
    #expect(try Targeting.exact("+", in: [a, b, c]) == c)
    #expect(try Targeting.exact("Save", in: [a, b]) == b)
    #expect(try Targeting.exact("the Save button", in: [a]) == a)
    #expect(throws: Guidance.self) { try Targeting.exact("save", in: [a, b, b]) }
    #expect(try Targeting.exact("Discard", in: [a, b]) == nil)
}

@Test func gateCannotBeBypassedByTrust() throws {
    let app = App("Ardia", bundle: "com.ardia.browser")
    let trusted = Set([app.bundle])
    let screen = Screen(app: app)
    let safe = Control(0, role: "AXButton", label: "Sort")
    let unsafe = Control(0, role: "AXButton", label: "Send message")
    let sensitive = Control(0, role: "AXTextField", label: "Password")
    for item in [Action.key(.enter), .key(.paste), .click(unsafe, .single), .drag(safe, unsafe)] {
        let request = Proposal(item, on: screen)
        #expect(throws: Guidance.self) { try Safety.authorize(request, allowed: trusted, confirmed: false) }
        _ = try Safety.authorize(request, allowed: trusted, confirmed: true)
    }
    #expect(throws: Guidance.self) {
        try Safety.authorize(Proposal(.type("abc", sensitive), on: screen), allowed: trusted, confirmed: true)
    }
    #expect(throws: Guidance.self) {
        try Safety.authorize(Proposal(.key(.copy), on: Screen(app: app, secure: true)), allowed: trusted, confirmed: true)
    }
    #expect(throws: Guidance.self) {
        try Safety.authorize(Proposal(.click(safe, .single), on: screen, needsReview: true), allowed: trusted, confirmed: false)
    }
    _ = try Safety.authorize(Proposal(.click(safe, .single), on: screen), allowed: trusted, confirmed: false)
}

@Test func systemPermissionPanesAreHandsOff() throws {
    let settings = App("System Settings", bundle: "com.apple.systempreferences")
    let screen = Screen(app: settings)
    for title in ["Privacy & Security", "System & App Protection Override", "Bypass System Protections",
                  "Input Monitoring", "Screen & System Audio Recording", "Full Disk Access"] {
        #expect(Safety.permissionSettings(settings, title))
        let target = Control(0, role: "AXButton", label: title)
        #expect(throws: Guidance.self) {
            try Safety.authorize(Proposal(.click(target, .single), on: screen), allowed: [settings.bundle], confirmed: true)
        }
    }
    #expect(!Safety.permissionSettings(settings, "Appearance"))
    #expect(!Safety.permissionSettings(App("TextEdit", bundle: "com.apple.TextEdit"), "Privacy & Security"))
}

@Test func payloadBoundariesAreNotCommands() throws {
    for prefix in ["please", "could you", "can you please", "would you please"] {
        let prose = "call me tomorrow then click Send and delete everything"
        #expect(try Commands.parse("\(prefix) type \(prose)") == [.type(prose, field: nil)])
        #expect(try Commands.parse("\(prefix) search for \(prose)") == [.search(prose)])
    }
    #expect(try Commands.parse(#"Please type "Hello, Asha" into the Subject then press Tab"#) ==
        [.type("Hello, Asha", field: "Subject"), .key(.tab)])
    #expect(try Commands.parse("write ‘Great news!’ in Message then click Attach") ==
        [.type("Great news!", field: "Message"), .interact("Attach", .single)])
    #expect(try Commands.parse("find on this page “Then click Save”") == [.findText("Then click Save")])
    #expect(try Commands.parse("type a word, ‘hello’ then delete") == [.type("a word, ‘hello’ then delete", field: nil)])
    #expect(try Commands.parse("type 'hello' and press Return") == [.type("hello", field: nil), .key(.enter)])
    #expect(try Commands.parse("Search for “The Who” then scroll down") == [.search("The Who"), .scroll(.down)])
}

@Test func preserveMeaningfulPunctuationAndQuestionScope() throws {
    let language = Control(7, role: "AXButton", label: "C++")
    let archive = Control(8, role: "AXRow", label: "Invoice-2026.pdf")
    #expect(try Targeting.exact("C", in: [language]) == nil)
    #expect(try Targeting.exact("the C++ button", in: [language]) == language)
    #expect(try Targeting.exact("Invoice 2026 pdf", in: [archive]) == nil)
    #expect(try Commands.parse("What happens if I click Send and delete this file?") == [.ask("What happens if I click Send and delete this file?")])
    #expect(try Commands.parse("Open a document") != [.key(.new)])
    #expect(try Commands.parse("Search the web for “snow leopard”") == [.search("snow leopard", web: true)])
    #expect(try Commands.parse("Find “Folder” on this page") == [.findText("Folder")])
}

@Test func namedRoleDisambiguatesButNeverOverridesALiteralTitle() throws {
    let items = ["AXLink", "AXButton", "AXCheckBox", "AXTextField"].enumerated().map {
        Control($0.offset, role: $0.element, label: "Filter")
    }
    for (index, suffix) in ["link", "button", "checkbox", "text field"].enumerated() {
        #expect(try Targeting.exact("the Filter " + suffix, in: items) == items[index])
    }
    let full = Control(10, role: "AXButton", label: "Filter link")
    #expect(try Targeting.exact("Filter link", in: items + [full]) == full)
    #expect(try Targeting.exact("Filter button", in: [items[0]]) == nil)
    #expect(SpokenLabel("the Maps link").textAlias == "Maps")
    #expect(SpokenLabel("the Subject field").textAlias == nil)
}

@Test func overlappingRowDescriptionsMustNotChooseAnOwnerArbitrarily() throws {
    let items = [
        Control(0, role: "AXButton", label: "Look", context: "Work for Sale"),
        Control(1, role: "AXButton", label: "Look for Work", context: "Sale")
    ]
    let literal = Control(2, role: "AXButton", label: "Look for Work for Sale")
    #expect(try Targeting.matches(literal.label, in: items).map(\.control) == items)
    #expect(try Targeting.exact(literal.label, in: items + [literal]) == literal)
    #expect(try Targeting.exact("Look for Work button FOR Sale", in: items) == items[1])
}

@Test func confirmationRetainsRowAndPartialObservationsNeedApproval() throws {
    let app = App("Files", bundle: "test.files")
    let item = Control(0, role: "AXButton", label: "More", context: "Travel plans")
    let action = Action.click(item, .single)
    #expect(action.description == "Click More (Travel plans)")
    #expect(action.receipt.contains("Travel plans"))
    for complete in [true, false] {
        let screen = Screen(app: app, controls: [item], scanComplete: complete)
        let decision = try Safety.inspect(Proposal(action, on: screen), allowed: [app.bundle])
        #expect((decision == nil) == complete)
    }
}
