import ApplicationServices
import Testing
@testable import SkydiveMac

@Test func reviewedFileIsBoundToOneUnchangedItemAndContainer() throws {
    // Opaque handles only. Never resolve, read or post to an application.
    let list = AXUIElementCreateApplication(1_000_001)
    let original = AXUIElementCreateApplication(1_000_002)
    let other = AXUIElementCreateApplication(1_000_003)
    func selection(_ items: [AXUIElement], _ count: Int = 9, label: String = "Draft", parent: AXUIElement = list) -> FinderSelection? {
        FinderSelection(container: parent, selected: items, count: count, label: label)
    }
    let reviewed = try #require(selection([original]))
    #expect(selection([]) == nil)
    #expect(selection([original, other]) == nil)
    #expect(reviewed.matches(selection([original])))
    for changed in [nil, selection([other]), selection([original], 8), selection([original], label: "Renamed"),
                    selection([original], parent: other)] {
        #expect(!reviewed.matches(changed))
        #expect(!reviewed.hasCopy(in: changed))
    }
    #expect(!reviewed.hasCopy(in: selection([original], 10)))
    #expect(!reviewed.hasCopy(in: selection([other], 11)))
    #expect(!reviewed.hasCopy(in: selection([other], 10, parent: original)))
    #expect(reviewed.hasCopy(in: selection([other], 10, label: "Draft copy")))
}
