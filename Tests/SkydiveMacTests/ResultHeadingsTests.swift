import Foundation
import Testing
@testable import SkydiveMac

@Test func resultHeadingRequiresAVisibleHeadingOnTheExactWebAreaChain() {
    typealias Node = ResultHeadings.Node<Int>
    let page = Node(role: "AXWebArea")
    let link = Node(role: "AXLink", parent: 2)
    let group = Node(role: "AXGroup", parent: 3)
    func qualifies(_ parent: Node, _ children: [Int] = [], child: Node? = nil, area: Int = 3) -> Bool {
        var nodes = [1: link, 2: parent, 3: page, 5: page]
        nodes[4] = child
        return ResultHeadings.qualifies(1, in: area, read: { nodes[$0] }, children: { _ in children })
    }
    #expect(qualifies(Node(role: "AXHeading", parent: 3)))
    #expect(qualifies(group, [4], child: Node(role: "AXHeading", parent: 1)))
    #expect(!qualifies(group))
    #expect(!qualifies(group, [4], child: Node(role: "AXHeading", parent: 2)))
    #expect(!qualifies(group, [4], child: Node(role: "AXHeading", parent: 1, unavailable: true)))
    #expect(!qualifies(Node(role: "AXHeading", parent: 5))) // unrelated WebArea
    #expect(!qualifies(Node(role: "AXHeading", parent: 2))) // stale cyclic parent
    #expect(!qualifies(Node(role: "AXHeading")))
    #expect(!qualifies(Node(role: "AXHeading", parent: 3, metadata: ["uEierd"])))

    for role in ["AXTabGroup", "AXNavigation", "AXHeader", "AXFooter", "AXFrame", "AXWebArea"] {
        #expect(!qualifies(Node(role: role, parent: 3), [4], child: Node(role: "AXHeading", parent: 1)))
    }
    for marker in ["AXLandmarkNavigation", "AXLandmarkComplementary", "AXTabPanel", "b_ad", "result--ad", "sponsored-results", "tads"] {
        #expect(!qualifies(Node(role: "AXGroup", parent: 3, metadata: [marker]), [4], child: Node(role: "AXHeading", parent: 1)))
    }
}

@Test func resultHeadingDestinationRequiresAnUnwrappedPublicWebAddress() throws {
    let page = try #require(URL(string: "https://www.google.com/search?q=oranges"))
    let direct = try #require(URL(string: "https://example.com/articles/Oranges?q=nutrition#intro"))
    #expect(ResultHeadings.direct(direct, from: page) == direct)
    let unsafe = [
        "javascript:alert(1)", "file:///Users/me/report", "mailto:me@example.com", "//example.com/page",
        "https://x:y@example.com/page", "https://user@example.com/page", "https://example.com:81/page",
        "https://127.0.0.1/page", "https://[::1]/page", "https://router.local/page", "https://example.com./page",
        "https://accounts.google.com/", "https://www.google.co.uk/url?q=https://example.com",
        "https://www.googleadservices.com/pagead/aclk", "https://www.example.com/redirect?to=https://other.org",
        "https://example.com/oranges?gclid=abc", "https://example.com/%64ownload/oranges",
        "https://example.com/archive.ZIP", "https://example.com/oranges?download=1"
    ]
    for address in unsafe {
        let url = try #require(URL(string: address))
        #expect(ResultHeadings.direct(url, from: page) == nil, "\(address)")
    }
}
