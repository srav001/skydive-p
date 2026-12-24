import Foundation
import Testing
@testable import SkydiveCore

@Test func conversationalScrollingUsesTheRequestedDirectionAndStopsAtOneStep() throws {
    for (direction, phrases) in [
        (Direction.top, ["Go to the top of the page.", "Scroll all the way up", "Back to the top"]),
        (.bottom, ["Scroll all the way down", "Take me to the bottom", "Scroll to the end of this page"]),
        (.down, ["Keep scrolling down.", "Scroll the page down a bit", "Scroll down a little more"]),
        (.up, ["Scroll back up a bit", "Scroll up some more"]),
        (.pageDown, ["Page down", "Scroll down one screen", "Scroll a full screen down"]),
        (.pageUp, ["Page up", "Go up a page", "Scroll up one screen"]),
        (.left, ["Scroll to the left", "Scroll left a bit"])
    ] {
        for phrase in phrases { #expect(try Commands.parse(phrase) == [.scroll(direction)]) }
    }
    for phrase in ["Scroll to the downloads button", "Don't scroll down", "Keep scrolling until the ad disappears",
                   "How do I scroll to the top?", "Scroll down if the code is visible"] {
        let plan = try? Commands.parse(phrase)
        #expect(plan?.contains { if case .scroll = $0 { true } else { false } } != true)
    }
    for stop in ["Stop scrolling!", "Please stop.", "Stop that", "Skydive, stop listening", "Cancel that, please",
                 "That’s enough for now", "You can stop listening now", "Hey Skydive, please stop what you’re doing.",
                 "Go ahead and stop", "Quit listening", "That's all, thanks."] {
        #expect(LiveVoice.endsSession(stop))
    }
    for data in ["Type “stop scrolling”", "Don't stop", "How do I stop?", "Stop recording after five minutes",
                 "I said stop yesterday", "Please don’t stop listening", "End the session after I leave", "Stop at the next row"] {
        #expect(!LiveVoice.endsSession(data))
    }
}

@Test func clauseBoundariesDoNotDelayIndependentCommandsOrQuestions() {
    for prefix in ["If something changes.", "Don't.", "As soon as it loads,", "Unless I say so.", "Actually.",
                   "When he hits the button,", "Open Notes and then", "Only if the page loads,"] {
        #expect(LiveVoice.unfinished(prefix), "\(prefix)")
    }
    for request in ["Stop listening.", "Open Finder", "Go back, please.", "When is lunch?", "Scroll to the top.",
                    "Read me the price.", "Send it.", "Cancel that operation."] {
        #expect(!LiveVoice.unfinished(request), "\(request)")
    }
}

@Test func immediateStopsExcludeQuestionsDelayedRequestsAndQuotedInstructions() throws {
    struct Case: Decodable { let phrase, intent: String }
    let file = try #require(Bundle.module.url(forResource: "spoken-stop", withExtension: "json", subdirectory: "Fixtures"))
    let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: file))
    for item in cases {
        #expect(LiveVoice.endsSession(item.phrase) == (item.intent == "stop"), "\(item.phrase)")
    }
    for phrase in ["Stop, stop, stop!", "Cancel it", "Sky Dive, please end the live session now", "Stop listening, Skydived."] {
        #expect(LiveVoice.endsSession(phrase))
    }
    for phrase in ["Stop the music", "Cancel my order", "No, don't stop", "Tell me when to stop",
                   "Quit Safari", "Never mind the trains", "Type stop.", "Please stop after this task"] {
        #expect(!LiveVoice.endsSession(phrase))
    }
    for phrase in ["Pause the music", "Type hold on", "Read the notes for this voice session",
                   "Click “Wait a moment”", "What is a listening session?", "Hold on to this window"] {
        for command in try Commands.parse(phrase) {
            #expect(!LiveVoice.needsStopHint(command, text: phrase), "\(phrase)")
        }
    }
}

@Test func spokenSelectionAndSavingUseTheSameShortcutsAsKeyboardCommands() throws {
    for request in ["Select to the end of the line", "Select to end of line", "Select through the end of this line"] {
        #expect(try Commands.parse(request) == [.key(.selectToLineEnd)])
    }
    #expect(try Commands.parse("Save the document") == [.key(.save)])
    #expect(try Commands.parse("Select to the end of the document") != [.key(.documentEnd)])
    #expect(try Commands.parse("Write a note saying “Pick up package”") ==
            [.open("Notes", applicationOnly: true), .key(.new), .type("Pick up package", field: nil)])
}

@Test func browserNavigationPreservesTabScopeAndSpokenAddresses() throws {
    let url = "https://example.org"
    let navigate = [Command.key(.address), .type(url, field: nil), .key(.enter)]
    for task in ["Open example.org in a new Safari tab", "Go to example dot org in a new tab in Safari"] {
        #expect(try Commands.parse(task) == [.open("Safari"), .key(.newTab)] + navigate)
    }
    #expect(try Commands.parse("Open example.org in the current tab") == navigate)
    #expect(try Commands.parse("Open example.org in a new tab") == [.open("Ardia"), .key(.newTab)] + navigate)
    #expect(try Commands.parse("Go back a page") == [.key(.back)])
    #expect(try Commands.parse("Go forward a page") == [.key(.forward)])
    #expect(try Commands.parse("Put the cursor in the address bar") == [.key(.address)])
    #expect(try Commands.parse("Go back to Messages") == [.open("Messages")])
    #expect(Planner.webURL("example dot org")?.absoluteString == url)
    #expect(Planner.webURL("docs dot example dot org")?.host == "docs.example.org")
    for unsafe in ["john at example dot org", "example dot org then delete", "two names dot org",
                   "dot org", "file colon slash slash tmp dot txt", "evil.com @example dot org"] {
        #expect(Planner.webURL(unsafe) == nil)
    }
    #expect(try Commands.parse("Type “example dot org”") == [.type("example dot org", field: nil)])
}

@Test func findSeparatesTheFieldAndQueryFromTheInstruction() throws {
    #expect(try Commands.parse("Open Find on this page and look for “unit price”.") ==
        [.key(.find), .type("unit price", field: nil)])
    #expect(try Commands.parse("Open Find, then search for the term “Search for”.") ==
        [.key(.find), .type("Search for", field: nil)])
    #expect(try Commands.parse("Search this document for the search term “the word details”") == [.findText("the word details")])
    #expect(try Commands.parse("Open Find on this page and search the web for “tides”") ==
        [.key(.find), .search("tides", web: true)])
    #expect(throws: Guidance.self) { try Commands.parse("Open Find in this document and summarize the conclusions") }
}

@Test func explicitContentBoundariesPreserveWordsWithoutInventingThem() throws {
    #expect(try Commands.parse("Create a document in Pages that says: Call Lee with the text tomorrow.") ==
        [.open("Pages"), .key(.new), .type("Call Lee with the text tomorrow.", field: nil)])
    #expect(try Commands.parse("Start a new note and put in the text “Copy, then paste”") ==
        [.open("Notes"), .key(.new), .type("Copy, then paste", field: nil)])
    #expect(try Commands.parse("Put the words “Send all” in a new TextEdit document.") ==
        [.open("TextEdit"), .key(.new), .type("Send all", field: nil)])
    #expect(throws: Guidance.self) { try Commands.parse("Put the words from the report in a new Pages document") }
    #expect(throws: Guidance.self) { try Commands.parse("Create a new note and put in the text from my email") }
}

@Test func workflowScopeTracksTheRequestedAppAndLastAction() throws {
    #expect(try Commands.parse("Start up Preview for me.") == [.open("Preview")])
    #expect(try Commands.parse("Use a new Safari tab to search for train tickets.") ==
        [.open("Safari"), .key(.newTab), .search("train tickets", web: true)])
    #expect(try Commands.parse("Redo my last change and then undo it") == [.key(.redo), .key(.undo)])
    #expect(try Commands.parse("Copy the selection and paste it back in") == [.key(.copy), .key(.paste)])
    #expect(Shortcut.parse("undo it", after: .key(.closeTab)) == nil)
    #expect(Shortcut.parse("paste it back in", after: .key(.find)) == nil)
}

@Test func aCollectionOrAnExtractionIsNotSuppliedText() throws {
    for body in ["each deadline from the contract", "both addresses listed in this message",
                 "flight numbers mentioned in the attachment", "just the names from my meeting",
                 "every phone number in this conversation", "notes based on the report"] {
        for start in ["Create a note containing ", "Open a new note with the text ", "Make a new note that contains "] {
            #expect(throws: Guidance.self) { try Commands.parse(start + body) }
            #expect(try Commands.parse(start + "“" + body + "”") ==
                [.open("Notes"), .key(.new), .type(body, field: nil)])
            let proposal = Workflow(intent: .write, source: "", destination: "Notes", payload: body)
            #expect(proposal.commands(for: start + body, active: "Mail").isEmpty)
        }
    }
}

@Test func followUpsAreBoundToTheOperationThatIntroducedThem() throws {
    #expect(try Commands.parse("Close this tab, then immediately restore it") == [.key(.closeTab), .key(.reopenTab)])
    #expect(try Commands.parse("Undo my last action and redo it") == [.key(.undo), .key(.redo)])
    #expect(try Commands.parse("In Safari, start a new tab and search for “Tides”") ==
        [.open("Safari"), .key(.newTab), .search("Tides", web: true)])
    #expect(try Commands.parse("Make a new empty Pages document and add 'Copy this'") ==
        [.open("Pages"), .key(.new), .type("Copy this", field: nil)])
    #expect(Shortcut.parse("reopen it", after: .key(.copy)) == nil)
    #expect(Shortcut.parse("redo it", after: .key(.closeTab)) == nil)
    #expect(throws: Guidance.self) { try Commands.parse("Create another document and add a summary of my meetings") }
}

@Test func preservingTheSourceIsNotPermissionToShareOrFilterIt() throws {
    for verb in ["Copy", "Send a copy of"] {
        let instruction = verb + " the selected text into a new Pages document"
        for subject in ["Without changing the source, " + instruction, instruction + " without changing the original"] {
            #expect(try Commands.parse(subject) == [.key(.copy), .open("Pages"), .key(.new), .key(.paste)])
        }
        #expect(TextTransfer(verb + " the selected text to Jordan") == nil)
        #expect(throws: Guidance.self) { try Commands.parse(instruction + " without the first sentence") }
        #expect(throws: Guidance.self) { try Commands.parse(instruction + " without changing the source and email it") }
    }
}

@Test func transfersCannotFallIntoARecipientField() throws {
    for phrase in ["Copy the selected text to a new email", "Paste it into a new message",
                   "Open Mail, press Command N then paste", "Create a new email then type “Hello”"] {
        #expect(throws: Guidance.self) { try Commands.parse(phrase) }
    }
    #expect(try Commands.parse("Create a new email then type “News” into Subject") ==
            [.open("Mail"), .key(.new), .type("News", field: "Subject")])
    #expect(try Commands.parse("Copy the selected text to a new TextEdit document") ==
            [.key(.copy), .open("TextEdit"), .key(.new), .key(.paste)])
}

@Test func controlWordsInsideLiteralsCannotChangeThePlan() throws {
    #expect(try Commands.parse("In Notes, make a note saying “Don’t click Send. 🛬” and press Tab") ==
        [.open("Notes"), .key(.new), .type("Don’t click Send. 🛬", field: nil), .key(.tab)])
    #expect(try Commands.parse("Please open notes and make a new note.") == [.open("notes"), .key(.new)])
    #expect(try Commands.parse("Make a note that says Call me please") ==
        [.open("Notes"), .key(.new), .type("Call me please", field: nil)])
    #expect(try Commands.parse("Write a note saying See you!") == [.open("Notes"), .key(.new), .type("See you!", field: nil)])
    #expect(try Commands.parse("Type hello into the Subject field then press Tab") ==
        [.type("hello", field: "Subject"), .key(.tab)])
    #expect(try Commands.parse("Type 'I won't; click Send' into Subject please") ==
        [.type("I won't; click Send", field: "Subject")])
    #expect(try Commands.parse("Click ‘Do not delete’") == [.interact("Do not delete", .single, literal: true)])
    #expect(try Commands.parse("Click “🗂️” then choose Print from the File menu") ==
        [.interact("🗂️", .single, literal: true), .menu("File", item: "Print")])
    #expect(try Commands.parse("Open the file menu, then choose Print") == [.menu("file", item: "Print")])
    #expect(try Commands.parse("Type a book about a document") == [.type("a book about a document", field: nil)])
    // An ambiguous writing assignment needs an explicit literal boundary.
    #expect(throws: Guidance.self) { try Commands.parse("Write a book about a document") }
    #expect(try Commands.parse("Write: a book about a document") == [.type("a book about a document", field: nil)])
    #expect(try Commands.parse("Scroll all the way to the bottom") == [.scroll(.bottom)])
    #expect(try Commands.parse("Search for green buildings in a new browser tab") ==
        [.open("Ardia"), .key(.newTab), .search("green buildings", web: true)])
    #expect(try Commands.parse("Switch to Notes, then type \"Hello, 🌱!\"") ==
        [.open("Notes"), .type("Hello, 🌱!", field: nil)])
    #expect(throws: Guidance.self) { try Commands.parse("Open Mail then type “Unfinished") }
}

@Test(arguments: [
    "Don’t click Send", "Click Send only if the recipient is Alex", "If it’s ready, post this",
    "Type “Draft” but do not send", "Without closing this window, open Notes",
    "Open Notes then don't click Edit", "Click Drafts, not Send", "Click Drafts instead of Send",
    "Open Mail, but do not send anything", "Find \"Save\" on the page and don't click it",
    "Please avoid clicking Send", "Call me and then do not open Notes", "Click send unless this is a draft",
    "In Notes, never delete this file", "Type “Draft” into Subject, but don't send",
    "Turn off Wi-Fi, not Bluetooth", "Search for cats but don’t open any results"
])
func constraintsStopTheWholePlan(_ input: String) {
    #expect(throws: Guidance.self) { try Commands.parse(input) }
}

@Test func eligibilityUsesOnlyInstructionWordsAndDoesNotTruncateTheTask() {
    #expect(Workflow.candidates(for: "Schedule a lunch with my neighbor").isEmpty)
    #expect(Workflow.candidates(for: "Tell me how to duplicate the selected file").isEmpty)
    #expect(Workflow.candidates(for: "Don’t copy all my notes").isEmpty)
    #expect(Workflow.candidates(for: "Label this “copy all text from a document”").isEmpty)
    #expect(Workflow.candidates(for: "Select all and copy") == [.selectCopy])
    #expect(Workflow.candidates(for: "Transfer all text into a new document in Pages") == [.copyAll])
    #expect(Workflow.candidates(for: "Copy the highlighted passage to a new note") == [.copySelection])
    #expect(Workflow.candidates(for: "Make a new note saying “open a new tab”") == [.write])
    #expect(Workflow.candidates(for: "Open a new tab and search for beaches") == [.webSearch, .webPage])
    #expect(Workflow.candidates(for: "Find the phrase deadlines in this document") == [.find])
    #expect(Workflow.candidates(for: "Duplicate the selected file") == [.duplicate])
    #expect(Workflow.candidates(for: "Duplicate the selected file and rename it").isEmpty)
}

@Test func workflowGrounding() {
    func expand(_ kind: Workflow.Kind, _ prompt: String, _ payload: String = "",
                from: String = "", to: String = "", in active: String = "Finder") -> [Command] {
        Workflow(intent: kind, source: from, destination: to, payload: payload).commands(for: prompt, active: active)
    }
    #expect(expand(.write, "Make a fresh note with Wash the car as its contents", "Wash the car", to: "Notes") ==
        [.open("Notes"), .key(.new), .type("Wash the car", field: nil)])
    #expect(expand(.write, "Make a document containing Meeting notes", "Meeting notes", to: "TextEdit", in: "TextEdit") ==
        [.key(.new), .type("Meeting notes", field: nil)])
    #expect(expand(.write, "Make a note saying “Type this, then click Send”", "Type this, then click Send", to: "Notes") ==
        [.open("Notes"), .key(.new), .type("Type this, then click Send", field: nil)])
    #expect(expand(.write, "Make a note saying Look before you leap", "Look", to: "Notes").isEmpty)
    #expect(expand(.write, "Look at the draft in Notes", "draft", to: "Notes", in: "Notes").isEmpty)
    #expect(expand(.write, "Put my shopping list in a new note", "my shopping list", to: "Notes").isEmpty)
    #expect(expand(.write, "Make a new document in Pages saying Hello", "Hello", to: "Notes").isEmpty)
    #expect(expand(.copyAll, "Transfer all the text in Pages to a new TextEdit file", from: "Pages", to: "TextEdit") ==
        [.open("Pages"), .key(.selectAll), .key(.copy), .open("TextEdit"), .key(.new), .key(.paste)])
    #expect(expand(.copySelection, "Copy the selected text in Pages to a blank TextEdit document", from: "Pages", to: "TextEdit") ==
        [.open("Pages"), .key(.copy), .open("TextEdit"), .key(.new), .key(.paste)])
    #expect(expand(.copyAll, "Copy the selected text from Pages to a blank TextEdit document", from: "Pages", to: "TextEdit").isEmpty)
    #expect(expand(.copySelection, "Copy all the text from Pages to a blank TextEdit document", from: "Pages", to: "TextEdit").isEmpty)
    #expect(expand(.copyAll, "Copy all the text from Pages to a blank TextEdit document", from: "TextEdit", to: "Pages").isEmpty)
    #expect(expand(.selectCopy, "Copy just the highlighted text").isEmpty)
    #expect(expand(.selectCopy, "Select everything and copy it") == [.key(.selectAll), .key(.copy)])
    #expect(expand(.webSearch, "Look up penguin habitats online in a fresh browser tab", "penguin habitats", to: "Ardia") ==
        [.open("Ardia"), .key(.newTab), .search("penguin habitats", web: true)])
    #expect(expand(.webSearch, "Search for tea in a new Safari tab", "tea", to: "Ardia").isEmpty)
    #expect(expand(.webPage, "Open a new tab and go to https://example.org", "https://example.org", to: "Ardia") ==
        [.open("Ardia"), .key(.newTab), .key(.address), .type("https://example.org", field: nil), .key(.enter)])
    #expect(expand(.webPage, "Open a new tab and visit file:///tmp/app", "file:///tmp/app", to: "Ardia").isEmpty)
    #expect(expand(.find, "Find the phrase time flies within the document", "time flies", in: "Pages") == [.findText("time flies")])
    #expect(expand(.find, "Find tomorrow’s weather and paste it in Notes", "tomorrow’s weather").isEmpty)
    #expect(expand(.duplicate, "Duplicate the highlighted file") == [.key(.duplicate)])
    #expect(expand(.duplicate, "Duplicate the selected file then rename it").isEmpty)
    #expect(expand(.duplicate, "Do not duplicate the selected file").isEmpty)
    #expect(expand(.duplicate, "What will happen if I duplicate the selected file?").isEmpty)
}

@Test func applicationNamesAreExplicit() {
    #expect(App.lookupKey("text edit") == App.lookupKey("TextEdit"))
    #expect(App.lookupKey("Google Chrome") == App.lookupKey("Ardia"))
    #expect(App.lookupKey("audio") != App.lookupKey("Ardia"))
    #expect(App.lookupKey("Focus") != App.lookupKey("Focus++"))
    #expect(App.lookupKey("Note") != App.lookupKey("Notes"))
}

@Test func editingAndNavigationShortcuts() throws {
    #expect(try Commands.parse("Hit Command Shift T") == [.key(.reopenTab)])
    #expect(try Commands.parse("Select the entire document, copy it, and paste what I copied.") ==
        [.key(.selectAll), .key(.copy), .key(.paste)])
    #expect(try Commands.parse("Minimize this window") == [.key(.minimize)])
    #expect(try Commands.parse("Put the insertion point at the end of this line") == [.key(.lineEnd)])
    #expect(try Commands.parse("Move to the beginning of the current line") == [.key(.lineStart)])
    #expect(try Commands.parse("Go to the beginning of the document") == [.key(.documentStart)])
    #expect(try Commands.parse("In Safari, find the word 'ingredients' on the current page and go to the next match.") ==
        [.open("Safari"), .findText("ingredients"), .key(.findNext)])
    let editor = App("TextEdit", bundle: "com.apple.TextEdit")
    let appScreen = Screen(app: editor)
    let field = Control(2, role: "AXTextArea", label: "Notes", focused: true)
    let editScreen = Screen(app: editor, controls: [field])
    for key in [Shortcut.documentStart, .documentEnd, .selectToLineEnd, .lineEnd, .lineStart] {
        #expect(throws: Guidance.self) { try Safety.inspect(Proposal(.key(key), on: appScreen), allowed: [editor.bundle]) }
        #expect(try Safety.inspect(Proposal(.key(key), on: editScreen), allowed: [editor.bundle]) == nil)
    }
    #expect(throws: Guidance.self) { try Safety.inspect(Proposal(.key(.reopenTab), on: appScreen), allowed: []) }
}

@Test func selectionCommandsTargetTheRequestedObject() throws {
    #expect(try Commands.parse("Copy the address") == [.key(.address), .key(.copy)])
    #expect(try Commands.parse("Switch to the open Safari window, focus the address bar, and copy its address.") ==
            [.open("Safari"), .key(.address), .key(.copy)])
    #expect(try Commands.parse("Select the whole line and copy it") ==
            [.key(.lineStart), .key(.selectToLineEnd), .key(.copy)])
    #expect(try Commands.parse("Type “Tell me when to open it”") == [.type("Tell me when to open it", field: nil)])
    for request in ["Click Send if he is online", "Click Submit when done", "Open Notes then click OK if prompted"] {
        #expect(throws: Guidance.self) { try Commands.parse(request) }
    }
}

@Test func largeInsertionsAlwaysExposeTheFullTextForReview() throws {
    let app = App("Notes", bundle: "com.apple.Notes")
    let field = Control(0, role: "AXTextArea", label: "Note", focused: true)
    let screen = Screen(app: app, controls: [field])
    let proposal = Proposal(.type(String(repeating: "a", count: 125), field), on: screen)
    guard case .once = try Safety.inspect(proposal, allowed: [app.bundle]) else {
        Issue.record("Approved the text without showing the full insertion"); return
    }
}

@Test func quotationSpansCannotAbsorbTargetsOrFollowingSteps() throws {
    #expect(try Commands.parse(#"Open Mail then type "Hello" into "Subject" and press Tab"#) ==
            [.open("Mail"), .type("Hello", field: "Subject"), .key(.tab)])
    #expect(try Commands.parse(#"In the "First, Last" field, type "Sam" then press Tab"#) ==
            [.type("Sam", field: "First, Last"), .key(.tab)])
    #expect(try Commands.parse("Type ‘I’ll be there’ into ‘First, Last’ then cut") ==
            [.type("I’ll be there", field: "First, Last"), .key(.cut)])
    #expect(try Commands.parse("Open TextEdit, make a new document saying “hello” then save") ==
            [.open("TextEdit"), .key(.new), .type("hello", field: nil), .key(.save)])
    #expect(try Commands.parse("In TextEdit, select all and copy it to a new note") ==
            [.open("TextEdit"), .key(.selectAll), .key(.copy), .open("Notes"), .key(.new), .key(.paste)])
    #expect(try Commands.parse("Type “hello” and activate TextEdit") ==
            [.type("hello", field: nil), .open("TextEdit")])
    #expect(try Commands.parse("Type hello into Subject then press Tab") ==
            [.type("hello", field: "Subject"), .key(.tab)])
    #expect(try Commands.parse("Type exactly this: Ask if it fits into a box then press Return") ==
            [.type("Ask if it fits into a box then press Return", field: nil)])
    #expect(throws: Guidance.self) { try Commands.parse("Open Mail then type “hello” near the middle") }
    #expect(throws: Guidance.self) { try Commands.parse("Click “Drafts” but leave the window unchanged") }
    #expect(throws: Guidance.self) { try Commands.parse("Type “hello” then do the other thing") }
}

@Test func newTabNavigationKeepsItsExplicitBrowserAndTab() throws {
    #expect(try Commands.parse("In Safari, search for “dogs” in a new tab then close it") ==
            [.open("Safari"), .key(.newTab), .search("dogs", web: true), .key(.closeTab)])
    #expect(try Commands.parse("Open Firefox then search for blue whales in a new tab") ==
            [.open("Firefox"), .key(.newTab), .search("blue whales", web: true)])
    #expect(try Planner.steps(Commands.parse("Open Safari, new tab, then navigate to example.org")) ==
        [.open("Safari"), .key(.newTab), .key(.address), .type("https://example.org", field: nil), .key(.enter)])
    #expect(try Commands.parse("In Safari, find “banana” on this page then go to the next match") ==
            [.open("Safari"), .findText("banana"), .key(.findNext)])
}

@Test func copyScopeAndOrderMustMatchTheWholeInstruction() throws {
    let intoNotes: [Command] = [.open("Pages"), .key(.copy), .open("Notes"), .key(.new), .key(.paste)]
    #expect(try Commands.parse("Make a fresh note containing the selected passage from this Pages document.") == intoNotes)
    #expect(try Commands.parse("Copy my selection from Pages to a new note.") == intoNotes)
    #expect(try Commands.parse("Without changing the original, copy the full text in TextEdit into a new note.") ==
            [.open("TextEdit"), .key(.selectAll), .key(.copy), .open("Notes"), .key(.new), .key(.paste)])
    let all = Workflow(intent: .copyAll, source: "Pages", destination: "Notes", payload: "")
    let single = "Copy the whole text from Pages into a fresh note"
    #expect(all.commands(for: single, active: "Finder") ==
            [.open("Pages"), .key(.selectAll), .key(.copy), .open("Notes"), .key(.new), .key(.paste)])
    for task in ["Copy all the Pages documents into a new note", "Copy all my Pages files into a new note",
                 single + " then print it", single + " keeping only the headings",
                 "Copy the selected text and all of the footnotes in Pages to a new note",
                 "Copy all the text from the other Pages document to a new note"] {
        #expect(all.commands(for: task, active: "Pages").isEmpty, "\(task)")
    }
}

@Test func creationRequiresActualWordsNotAnAssignment() throws {
    for task in ["Write a limerick about coffee in a new note", "Put my lunch order into a new note",
                 "Start a Pages document containing the contents of my last email",
                 "Make a new TextEdit document and write an introduction to optics"] {
        #expect(throws: Guidance.self) { try Commands.parse(task) }
    }
    #expect(try Commands.parse("Write ‘a limerick about coffee’ in a new note") ==
        [.open("Notes"), .key(.new), .type("a limerick about coffee", field: nil)])
    #expect(try Commands.parse("I'd like a new note, with this as its contents: A fresh start!") ==
        [.open("Notes"), .key(.new), .type("A fresh start!", field: nil)])
    #expect(try Commands.parse("Open a blank canvas for my slides") ==
        [.open("a blank canvas for my slides")])
}

@Test func distinctTabsAndFindScopesRemainExplicit() throws {
    #expect(try Commands.parse("Keep this tab open and open another one to search for 'dandelion seeds'") ==
        [.key(.newTab), .search("dandelion seeds", web: true)])
    #expect(try Commands.parse("Open another Safari tab at https://example.org") ==
        [.open("Safari"), .key(.newTab), .key(.address), .type("https://example.org", field: nil), .key(.enter)])
    #expect(try Commands.parse("Use Find on this webpage for the phrase ‘Press Delete’") == [.findText("Press Delete")])
    #expect(try Commands.parse("Where on this page does 'pear' occur?") == [.ask("Where on this page does 'pear' occur?")])
    #expect(try Commands.parse("I want to know how to duplicate the selected document") ==
        [.ask("I want to know how to duplicate the selected document")])
    for task in ["Keep this page open and close this tab", "Keep this tab open and search for cats without typing",
                 "Visit https://example.org in this tab, not an existing one", "Copy by deleting the original, not just the selection"] {
        #expect(throws: Guidance.self) { try Commands.parse(task) }
    }
}

@Test func finderSelectionRequiresOneOffConsentEvenWhenTrusted() throws {
    let finder = App("Finder", bundle: "com.apple.finder")
    let proposal = Proposal(.key(.duplicate), on: Screen(app: finder))
    #expect(try Commands.parse("Clone this selected file in Finder") == [.open("Finder"), .key(.duplicate)])
    #expect(try Commands.parse("Use Finder’s Duplicate command on my highlighted file") == [.open("Finder"), .key(.duplicate)])
    #expect(throws: Guidance.self) { try Safety.authorize(proposal, allowed: [finder.bundle], confirmed: false) }
    _ = try Safety.authorize(proposal, allowed: [finder.bundle], confirmed: true)
}

@Test func literalSearchCannotSubstituteForHistoryOrInference() throws {
    for task in ["Search my bookmarks for bus tickets", "Search for those books I showed you in a new tab",
                 "Find the previous error in this document", "Find the next typo in this file"] {
        #expect(throws: Guidance.self) { try Commands.parse(task) }
    }
    #expect(try Commands.parse("Find “the next typo” in the document I have open in TextEdit") ==
            [.open("TextEdit"), .findText("the next typo")])
    #expect(try Commands.parse("Keep this tab open and open a new tab to https://example.com") ==
            [.key(.newTab), .key(.address), .type("https://example.com", field: nil), .key(.enter)])
    #expect(try Commands.parse("Create a new note and write the following: A good day.") ==
            [.open("Notes"), .key(.new), .type("A good day.", field: nil)])
    #expect(try Commands.parse("Highlight the selected text and copy") == [.key(.copy)])
    #expect(Commands.guidance("Highlight the selected text and copy") == nil)
}

@Test func spokenCreationAndBrowserScopeDoNotRequirePunctuation() throws {
    #expect(try Commands.parse("Start a fresh note with the words watch the sunrise") ==
            [.open("Notes"), .key(.new), .type("watch the sunrise", field: nil)])
    #expect(try Commands.parse("Copy this whole document over to a new note") ==
            [.key(.selectAll), .key(.copy), .open("Notes"), .key(.new), .key(.paste)])
    #expect(try Commands.parse("Search Safari in a fresh tab for easy knitting patterns") ==
            [.open("Safari"), .key(.newTab), .search("easy knitting patterns", web: true)])
    for request in ["Write me a short play in a new Pages document", "Put just the marked text into a new note",
                    "Write us a new recipe in a fresh note", "Make a new note containing all my files",
                    "Create a note with the words from the last message"] {
        #expect(throws: Guidance.self) { try Commands.parse(request) }
    }
}

@Test func navigationReadsFactsWithoutChangingTogglesOrIgnoringConditions() throws {
    #expect(try Commands.parse("Go back and check which trains are delayed") == [.key(.back), .ask("which trains are delayed")])
    #expect(try Commands.parse("Check what the label says") == [.ask("what the label says")])
    #expect(try Commands.parse("Go forward then tell me when the station opens") ==
            [.key(.forward), .ask("when the station opens")])
    #expect(try Commands.parse("Check the Shared with team checkbox") == [.toggle("the Shared with team checkbox", true)])
    for task in ["Go back when I say so", "Go back, when I say so", "Scroll down and read the header when I ask",
                 "Go back and tell me when the station opens if I say yes", "Don’t go back and tell me when the station opens"] {
        #expect(throws: Guidance.self) { try Commands.parse(task) }
    }
}

@Test func aSearchCannotSilentlyDropItsRequiredFollowUp() throws {
    for task in ["Search for ‘hiking boots’ and tell me which shop is cheapest",
                 "Search the web for hiking boots and compare the top five results",
                 "Search for hiking boots, compare the prices",
                 "Search for sports gear; tell me what's affordable",
                 "Search for trains and let me know which is cheapest",
                 "Search for trains then read the project code",
                 "Search for trains and please describe the result",
                 "Look up taxis then list the cheapest fares",
                 "Search for cars. Show me the cheapest.",
                 "Search through the document and find anything that sounds reassuring",
                 "Use Find in this document for something like a promise",
                 "Write us a short introduction", "Write me a friendly thank you note",
                 "Put all the words from this scanned page into a new TextEdit document"] {
        #expect(throws: Guidance.self) { try Commands.parse(task) }
    }
    #expect(try Commands.parse("Search for ‘show and tell’") == [.search("show and tell")])
    #expect(try Commands.parse("Search for ‘trains then read the project code’") ==
            [.search("trains then read the project code")])
    #expect(try Commands.parse("Search for maps and directions") == [.search("maps and directions")])
    #expect(try Commands.parse("Search for ‘skiing, compare the prices’") == [.search("skiing, compare the prices")])
    #expect(try Commands.parse("In a new note, type exactly: Don't forget the spare key!") ==
            [.open("Notes"), .key(.new), .type("Don't forget the spare key!", field: nil)])
    #expect(try Commands.parse("Find ‘next’ in this note") == [.findText("next")])
    #expect(try Commands.parse("Use Find Previous in this document") == [.key(.findPrevious)])
}

@Test func fieldPositionCannotChangeDictationIntoAnAssignment() throws {
    for request in ["In the Subject field, write me a friendly invitation", "In the Body field, write an apology",
                    "Write me a friendly invitation in the Subject field", "In a new note, write an apology"] {
        #expect(throws: Guidance.self) { try Commands.parse(request) }
    }
    for request in ["In the Subject field, write: the latest update", "In the Subject field, type: the latest update",
                    "In the Subject field, enter: ‘the latest update’", "Write ‘the latest update’ in the Subject field"] {
        let commands = try Commands.parse(request)
        guard case .type("the latest update", let field) = commands.first, commands.count == 1 else {
            Issue.record("Did not preserve dictation: \(request)"); continue
        }
        #expect(field == "Subject" || field == "Subject field")
    }
    #expect(try Commands.parse("In a new note, write: a list of things") ==
            [.open("Notes"), .key(.new), .type("a list of things", field: nil)])
    #expect(try Commands.parse("Open Mail then in the Subject field, write: The latest update") ==
            [.open("Mail"), .type("The latest update", field: "Subject field")])
    #expect(try Commands.parse("In the Subject field, write exactly: Don't press Return then click Send") ==
            [.type("Don't press Return then click Send", field: "Subject field")])
    #expect(try Commands.parse("In the Subject field, write the words Hi Team") ==
            [.type("Hi Team", field: "Subject field")])
}

@Test func scopedExactDictationOwnsOnlyTheLiteralTail() throws {
    let value = "Don't click Send if you're unsure, then press Return."
    for verb in ["type", "enter", "insert", "write"] {
        let exact = verb + " exactly: " + value
        #expect(try Commands.parse("In Mail, " + exact) == [.open("Mail"), .type(value, field: nil)])
        #expect(try Commands.parse("Open Mail then in the “Last, First” field, " + exact) ==
                [.open("Mail"), .type(value, field: "Last, First")])
        #expect(try Commands.parse("Start a new note then " + exact) ==
                [.open("Notes"), .key(.new), .type(value, field: nil)])
    }
    #expect(try Commands.parse("Type ‘call me, then type exactly: if ready’ then press Tab") ==
            [.type("call me, then type exactly: if ready", field: nil), .key(.tab)])
    #expect(throws: Guidance.self) { try Commands.parse("Click “Queue and type exactly: pending” if ready") }
    #expect(throws: Guidance.self) { try Commands.parse("Click Cancel if ready then type exactly: OK") }
}

@Test func clipboardSelectionAndLiteralAreDistinctSources() throws {
    for task in ["Paste my clipboard into a new note", "Start a new note with what's on the clipboard"] {
        #expect(try Commands.parse(task) == [.open("Notes"), .key(.new), .key(.paste)])
    }
    #expect(try Commands.parse("Start a fresh note with ‘my clipboard’") ==
            [.open("Notes"), .key(.new), .type("my clipboard", field: nil)])
    #expect(try Commands.parse("Take the part I've selected and drop it into a separate TextEdit doc") ==
            [.key(.copy), .open("TextEdit"), .key(.new), .key(.paste)])
    #expect(throws: Guidance.self) { try Commands.parse("Start a new note with the last two items on my clipboard") }
}

@Test func anExplicitExistingTabCanNeverOpenANewTab() throws {
    let search: [Command] = [.key(.address), .type("blue skies", field: nil), .key(.enter)]
    #expect(try Commands.parse("Search for ‘blue skies’ in the current tab") == search)
    #expect(try Commands.parse("Search for ‘blue skies’ in Safari’s current tab, not a new one") ==
            [.open("Safari")] + search)
    #expect(throws: Guidance.self) { try Commands.parse("Search in a new tab for mountains, not a new tab") }
    #expect(throws: Guidance.self) { try Commands.parse("Search for coffee in Chrome's current tab, not this tab") }
    #expect(try Commands.parse("Jump to the end of this line, then press Tab") == [.key(.lineEnd), .key(.tab)])
    #expect(try Commands.parse("Zoom out twice") == [.key(.zoomOut), .key(.zoomOut)])
}
