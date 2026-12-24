import Testing
@testable import SkydiveCore

@Test func routineLanguageMatchesCompleteInstructionsAndPreservesNames() {
    let cases: [(String, RoutineRequest)] = [
        ("Could we put what you just finished into a routine named Café Check-in?", .save("Café Check-in")),
        ("Save those last three steps in a routine titled Spring Cleanup.", .save("Spring Cleanup", stepCount: 3)),
        ("Turn the last action into a routine called Quick Reset.", .save("Quick Reset", stepCount: 1)),
        ("Make a routine titled Walk in the Park from what we just completed.", .save("Walk in the Park")),
        ("Save what we just ran as a routine called Stop for Me.", .save("Stop for Me")),
        ("Remember this as Rain Check Routine.", .save("Rain Check Routine")),
        ("Run my ‘O’Malley’s Check-in’ routine.", .run("O’Malley’s Check-in")),
        ("Launch the saved routine named ‘Right Now’, thank you.", .run("Right Now")),
        ("Start my Studio Time routine when you’re ready.", .run("Studio Time"))
    ]
    for (input, expected) in cases {
        #expect(RoutineRequest(input) == expected, "\(input)")
    }
}

@Test(arguments: [
    "Don’t run the saved routine Studio Time.",
    "Could you not turn that into a routine called Studio Time?",
    "Type ‘Launch the saved routine Studio Time’.",
    "Save these records to my routine folder.",
    "Save this document as a PDF.",
    "Save this as PDF in Downloads.",
    "Save that as ~/Documents/Studio Time.txt.",
    "Start the reading timer."
]) func routineLanguageLeavesOtherRequestsAlone(_ input: String) {
    #expect(RoutineRequest(input) == nil)
}

@Test(arguments: [
    "Save that as a new routine named.",
    "Save that as a new routine named ‘ ’.",
    "Run the saved routine called.",
    "Save that as a routine named ‘Studio Time’ and open Notes.",
    "Save that as a routine named Studio Time and run the other routine.",
    "Start my 'Studio Time' routine only if Finder is active.",
    "Run my ‘Studio Time’ routine, not the other one.",
    "Run my ‘Studio Time routine."
]) func routineLanguageDoesNotSalvageMalformedInstructions(_ input: String) {
    let request = RoutineRequest(input)
    #expect(request == .invalid || request == nil)
}
