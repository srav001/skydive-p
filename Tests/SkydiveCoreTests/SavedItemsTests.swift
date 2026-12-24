import Darwin
import Foundation
import Testing
@testable import SkydiveCore

private let savedApp = App("Notes", bundle: "com.test.Notes", pid: 20)

private func temporaryStoreDirectory() throws -> URL {
    let directory = URL.temporaryDirectory.appending(path: "skydive-saved-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@Test @MainActor func spokenNamesRoundTripWithoutPersistingProcessOrWritingOnRead() throws {
    let directory = try temporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appending(path: "private")
    let url = parent.appending(path: "Saved.json")
    let store = SavedItems(url: url)
    let name = try SpokenName("  Project  Desk ", for: savedApp)
    #expect(name.spoken == "Project Desk")
    #expect(store.issue == nil)
    try store.checkCurrent()
    #expect(!FileManager.default.fileExists(atPath: parent.path))

    try store.add(name)
    try store.checkCurrent()
    let data = try Data(contentsOf: url)
    #expect(!String(decoding: data, as: UTF8.self).contains("pid"))
    for (path, permissions) in [(url.path, 0o600), (parent.path, 0o700)] {
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == permissions)
    }

    let reopened = SavedItems(url: url)
    #expect(reopened.issue == nil)
    #expect(reopened.names == [name])
    #expect(name.target.matches(App("nOTES", bundle: savedApp.bundle, pid: 995)))
    #expect(!name.target.matches(App("Notes", bundle: "com.test.notes", pid: savedApp.pid)))
    #expect(!name.target.matches(App("Notes Pro", bundle: savedApp.bundle, pid: savedApp.pid)))
    #expect(try Data(contentsOf: url) == data)

    try reopened.remove(name)
    #expect(SavedItems(url: url).names.isEmpty)
    #expect(throws: Guidance.self) { try store.checkCurrent() }
    #expect(store.issue != nil)
}

@Test func spokenNameAndIdentityValidation() throws {
    for valid in ["Audio", "RDR", "Not", "Nodes", "Ardea", "Artia", "Café-Rosa", "Casey’s Studio", "M2 Desk"] {
        #expect(try SpokenName(valid, for: savedApp).key == App.nameKey(valid))
    }
    for invalid in [
        "", "a name with four", String(repeating: "a", count: 65), "normal\nname", "a..b", "a/b",
        "a@site", "open notes", "copy", "stop", "do not", "not now", "random and then go",
        "second", "2nd", "2", "chrome", "web browser", "system preferences", "downloads",
        "password", "api-key", "secret", "https", "url"
    ] {
        #expect(throws: Guidance.self, "Name \(invalid.debugDescription)") { try SpokenName(invalid, for: savedApp) }
    }
    for bundle in ["", "Notes", "test..Notes", "9.123", "test.not/allowed", "test._notes", "COM.APPLE.TERMINAL"] {
        #expect(throws: Guidance.self) { try AppBinding(App("Notes", bundle: bundle)) }
    }
    #expect(try AppBinding(App("System Settings", bundle: "com.apple.systempreferences")).name == "System Settings")
    #expect(try AppBinding(App("Audio & MIDI Setup", bundle: "test.Audio")).name == "Audio & MIDI Setup")
    #expect(throws: Guidance.self) { try AppBinding(App("bad\n", bundle: "test.Notes")) }
}

@Test @MainActor func savedNamesDoNotOverwriteAConflictOrExceedTheLimit() throws {
    let first = try SpokenName("Writing Desk", for: savedApp)
    let conflict = try SpokenName("writing desk", for: App("Pages", bundle: "com.test.Pages"))
    let store = SavedItems()
    try store.add(first)
    #expect(throws: Guidance.self) { try store.add(conflict) }
    #expect(throws: Guidance.self) { try store.remove(conflict) }
    #expect(store.names == [first])
    #expect(store.issue == nil)
    for i in 1..<128 { try store.add(SpokenName("Notebook\(i)", for: savedApp)) }
    #expect(throws: Guidance.self) { try store.add(SpokenName("Overflow", for: savedApp)) }
    #expect(store.names.count == 128)
}

@Test @MainActor func malformedSavedFilesStayUnchanged() throws {
    let directory = try temporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Saved.json")
    let name = try SpokenName("Desk", for: savedApp)
    try SavedItems(url: url).add(name)
    let valid = String(decoding: try Data(contentsOf: url), as: UTF8.self)
    let duplicateRecord = try #require(valid.range(of: #"(?s)\{\s*"spoken".*?\n    \}"#, options: .regularExpression))
    let fixtures = [
        "",
        valid.replacingOccurrences(of: #""version" : 1"#, with: #""version" : 2"#),
        valid.replacingOccurrences(of: #""version" : 1"#, with: #""version" : 1, "v\u0065rsion" : 1"#),
        valid.replacingOccurrences(of: #""name" : "Notes""#, with: #""name" : "Notes", "pid" : 1"#),
        valid.replacingOccurrences(of: #""spoken" : "Desk""#, with: #""spoken" : "/tmp/synthetic""#),
        valid.replacingOccurrences(of: savedApp.bundle, with: "com.apple.Terminal"),
        valid.replacingCharacters(in: duplicateRecord, with: valid[duplicateRecord] + "," + valid[duplicateRecord]),
        String(repeating: " ", count: 128 * 1_024 + 1)
    ]
    for contents in fixtures {
        let bytes = Data(contents.utf8)
        try bytes.write(to: url)
        let store = SavedItems(url: url)
        #expect(store.names.isEmpty)
        #expect(store.issue != nil)
        #expect(store.issue?.contains("synthetic") == false)
        #expect(throws: Guidance.self) { try store.add(name) }
        #expect(throws: Guidance.self) { try store.checkCurrent() }
        #expect(try Data(contentsOf: url) == bytes)
    }
}

@Test @MainActor func savedStoreRejectsIndirectOrNonregularPaths() throws {
    let directory = try temporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fs = FileManager.default
    let real = directory.appending(path: "Private.json")
    let name = try SpokenName("Desk", for: savedApp)
    try SavedItems(url: real).add(name)
    let original = try Data(contentsOf: real)
    let link = directory.appending(path: "Link.json")
    try fs.createSymbolicLink(at: link, withDestinationURL: real)
    let folderLink = directory.appending(path: "FolderLink")
    try fs.createSymbolicLink(at: folderLink, withDestinationURL: directory)
    let fifo = directory.appending(path: "Pipe.json")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    let hardLink = directory.appending(path: "HardLink.json")
    try fs.linkItem(at: real, to: hardLink)
    for url in [link, folderLink.appending(path: "Private.json"), fifo, hardLink, directory.appending(path: ".", directoryHint: .notDirectory)] {
        let store = SavedItems(url: url)
        #expect(store.issue != nil)
        #expect(throws: Guidance.self) { try store.add(name) }
    }
    #expect(try Data(contentsOf: real) == original)
}

@Test @MainActor func staleStoreDoesNotReplaceAnExternallyChangedFile() throws {
    let directory = try temporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Saved.json")
    let store = SavedItems(url: url)
    let original = try SpokenName("Desk", for: savedApp)
    try store.add(original)
    let external = Data("external edit".utf8)
    try external.write(to: url, options: .atomic)
    #expect(throws: Guidance.self) { try store.remove(original) }
    #expect(throws: Guidance.self) { try store.add(SpokenName("Notebook", for: savedApp)) }
    #expect(store.names == [original])
    #expect(try Data(contentsOf: url) == external)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Saved.json"])
}
