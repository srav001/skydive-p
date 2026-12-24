import Foundation
import Testing
@testable import SkydiveMac

@Suite struct LineTests {
    @Test func exactLineBoundaries() throws {
        let line = NSRange(location: 8, length: 6)
        let middle = NSRange(location: 11, length: 0)
        let start = try #require(LineSelection(key: .lineStart, before: middle, line: line))
        let end = try #require(LineSelection(key: .lineEnd, before: middle, line: line))
        #expect(start.matches(CFRange(location: 8, length: 0)))
        #expect(!start.matches(CFRange(location: 10, length: 0)))
        #expect(!start.matches(CFRange(location: 0, length: 0)))
        #expect(end.matches(CFRange(location: 14, length: 0)))
        #expect(!end.matches(CFRange(location: 14, length: 1)))
        #expect(!end.matches(nil))
        #expect(LineSelection(key: .lineStart, before: start.expected, line: line)?.matches(CFRange(location: 8, length: 0)) == true)
        #expect(LineSelection(key: .lineEnd, before: end.expected, line: line)?.matches(CFRange(location: 14, length: 0)) == true)
    }

    @Test func exactSelectionToEnd() throws {
        let line = NSRange(location: 8, length: 6)
        let selected = try #require(LineSelection(key: .selectToLineEnd, before: NSRange(location: 10, length: 0), line: line))
        #expect(selected.matches(CFRange(location: 10, length: 4)))
        #expect(!selected.matches(CFRange(location: 8, length: 6)))
        #expect(!selected.matches(CFRange(location: 10, length: 1)))
        #expect(LineSelection(key: .selectToLineEnd, before: NSRange(location: 14, length: 0), line: line)?.matches(CFRange(location: 14, length: 0)) == true)
        #expect(LineSelection(key: .selectToLineEnd, before: NSRange(location: 10, length: 2), line: line) == nil)
        #expect(LineSelection(key: .lineEnd, before: NSRange(location: 7, length: 0), line: line) == nil)
    }

    @Test func hardLinesUseUTF16AndExcludeTerminators() {
        let text = "你好🌱\r\nsecond\n" as NSString
        #expect(LineSelection.hardLine(in: text, at: 2) == NSRange(location: 0, length: 4))
        #expect(LineSelection.hardLine(in: text, at: 4) == NSRange(location: 0, length: 4))
        #expect(LineSelection.hardLine(in: text, at: 5) == nil)
        #expect(LineSelection.hardLine(in: text, at: 6) == NSRange(location: 6, length: 6))
        #expect(LineSelection.hardLine(in: text, at: 13) == NSRange(location: 13, length: 0))
        #expect(LineSelection.hardLine(in: "", at: 0) == NSRange(location: 0, length: 0))
        #expect(LineSelection.hardLine(in: text, at: -1) == nil)
    }

    @Test func parameterizedLineRangeMustAgreeWithContents() {
        #expect(LineSelection.contents(of: NSRange(location: 7, length: 5), text: "🌱é\r\n") == NSRange(location: 7, length: 3))
        #expect(LineSelection.contents(of: NSRange(location: 7, length: 4), text: "🌱é\n") == NSRange(location: 7, length: 3))
        #expect(LineSelection.contents(of: NSRange(location: 7, length: 3), text: "🌱é") == NSRange(location: 7, length: 3))
        #expect(LineSelection.contents(of: NSRange(location: 7, length: 3), text: "a\nb") == nil)
        #expect(LineSelection.contents(of: NSRange(location: 7, length: 2), text: "🌱é") == nil)
    }
}
