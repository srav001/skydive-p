import Darwin
import Foundation
import Observation

/// Saved identity is deliberately independent of a running process.
package struct AppBinding: Codable, Equatable, Sendable {
    package let name: String
    package let bundle: String

    package init(_ app: App) throws {
        let name = app.name.trimmed
        let bundle = app.bundle
        let label = "[A-Za-z0-9](?:[-A-Za-z0-9]*[A-Za-z0-9])?"
        let pattern = #"\A(?=.*[A-Za-z])\#(label)(?:\.\#(label))+\z"#
        guard name.utf8.count <= 128, name.contains(where: \.isLetter),
              app.name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains(where: { "/\\:@".contains($0) }), bundle.utf8.count <= 255,
              bundle.range(of: pattern, options: .regularExpression) != nil else {
            throw Guidance("Choose an app with a valid name and bundle identifier.")
        }
        try Safety.checkApp(App(name, bundle: bundle))
        self.name = name
        self.bundle = bundle
    }

    package func matches(_ app: App) -> Bool {
        App.nameKey(name) == App.nameKey(app.name) && bundle.utf8.elementsEqual(app.bundle.utf8)
    }

    private enum CodingKeys: String, CodingKey { case name, bundle }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(App(fields.decode(String.self, forKey: .name), bundle: fields.decode(String.self, forKey: .bundle)))
    }
}

package struct SpokenName: Codable, Equatable, Sendable {
    package let spoken: String
    package let target: AppBinding
    package var key: String { App.nameKey(spoken) }

    package init(_ spoken: String, for app: App) throws {
        self.spoken = try Self.validatedName(spoken)
        target = try AppBinding(app)
    }

    package static func validatedName(_ spoken: String) throws -> String {
        let parts = spoken.split(separator: " ")
        let key = App.nameKey(spoken)
        let words = key.words
        guard spoken.utf8.count <= 64, (1...3).contains(parts.count),
              spoken.rangeOfCharacter(from: .controlCharacters) == nil,
              parts.allSatisfy({ word in
                  word.split(omittingEmptySubsequences: false, whereSeparator: { "-'’".contains($0) })
                      .allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) } }
              }), key.contains(where: \.isLetter),
              App.lookupKey(key) == key, !App.browserNames.contains(key),
              !words.hasSuffix(" routine"),
              !FinderFolder.allCases.contains(where: { App.nameKey($0.rawValue) == key }),
              !reserved.contains(words), !Safety.sensitiveLabel(words),
              !words.split(separator: " ").contains(where: { sensitiveTerms.contains($0) || ordinal($0) }),
              parts.count > 1 || Safety.operation(words) == .ordinary else { throw invalidName }
        if key != "not" {
            for form in Set([key, words]) {
                guard !Commands.constrained(form), !Commands.requiresExactLabel(form),
                      let commands = try? Commands.parse(form), commands.count == 1,
                      case .goal = commands[0] else { throw invalidName }
            }
        }
        return parts.joined(separator: " ")
    }

    private static func ordinal(_ word: Substring) -> Bool {
        if ordinalWords.contains(word) { return true }
        return ["st", "nd", "rd", "th"].contains { ending in
            word.hasSuffix(ending) && Int(word.dropLast(2)) != nil
        }
    }

    private static let ordinalWords: Set<Substring> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth",
        "eighteenth", "nineteenth", "twentieth", "last", "next", "previous"
    ]
    private static let sensitiveTerms: Set<Substring> = [
        "http", "https", "www", "url", "localhost", "mailto", "ftp", "password", "passwords",
        "passcode", "passcodes", "secret", "secrets", "credential", "credentials", "token", "tokens",
        "otp", "pin", "keychain"
    ]
    private static let reserved: Set<String> = [
        "yes", "no", "ok", "okay", "stop", "stop now", "cancel", "cancel that", "never mind",
        "please", "and", "then", "and then", "or", "the", "a", "an", "in", "at", "to", "for", "with", "without",
        "choose", "pick", "option", "number", "open", "launch", "activate", "switch", "go", "navigate",
        "click", "double click", "right click", "tap", "press", "hit", "type", "scroll", "search", "find",
        "show", "read", "list", "tell me", "drag", "toggle", "enable", "disable", "teach", "forget",
        "my", "this", "that", "it", "again", "other", "previous", "routine", "remember"
    ]
    private static let invalidName = Guidance("Use a short spoken name, not a command, number, address, private term, or built-in name.")
    private enum CodingKeys: String, CodingKey { case spoken, target }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        spoken = try Self.validatedName(fields.decode(String.self, forKey: .spoken))
        target = try fields.decode(AppBinding.self, forKey: .target)
    }
}

@MainActor @Observable package final class SavedItems {
    private struct State: Codable {
        let version: Int
        var names: [SpokenName]
        var routines: [Routine]?

        init() { version = 1; names = [] }
        private enum CodingKeys: String, CodingKey { case version, names, routines }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            version = try fields.decode(Int.self, forKey: .version)
            guard version == 1 else { throw SavedItems.invalidFile }
            names = try fields.decode([SpokenName].self, forKey: .names)
            routines = try fields.decodeIfPresent([Routine].self, forKey: .routines)
            let keys = names.map(\.key) + (routines ?? []).map(\.key)
            guard keys.count <= SavedItems.limit, Set(keys).count == keys.count else {
                throw SavedItems.invalidFile
            }
        }
    }

    package static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "Skydive/Saved.json")
    }

    nonisolated private static let limit = 128
    nonisolated fileprivate static let invalidFile = Guidance("Saved items are invalid or unavailable. Skydive left the file unchanged.")
    private static let changed = Guidance("Saved items changed on disk. Reopen Skydive before using or changing them.")
    private static let cannotSave = Guidance("Couldn’t save the change. Existing saved items were left unchanged.")

    @ObservationIgnored private let url: URL?
    @ObservationIgnored private var snapshot: SavedFile.Snapshot?
    private var state = State()
    package var names: [SpokenName] { state.names }
    package var routines: [Routine] { state.routines ?? [] }
    package private(set) var issue: String?

    package init(url: URL? = nil) {
        self.url = url
        guard let url else { return }
        do {
            let current = try SavedFile.withParent(url, create: false, SavedFile.read)
            if let current {
                let decoded = try JSONDecoder().decode(State.self, from: current.data)
                // This file is only written by Skydive. Exact re-encoding also
                // rejects duplicate JSON keys a decoder may silently ignore.
                guard try Self.encode(decoded) == current.data else { throw Self.invalidFile }
                state = decoded
            }
            snapshot = current
        } catch {
            issue = Self.invalidFile.message
        }
    }

    package func add(_ item: SpokenName) throws {
        try checkCurrent()
        try checkSpace(for: item.key)
        var next = state
        next.names.append(item)
        try commit(next)
    }

    package func remove(_ item: SpokenName) throws {
        try checkCurrent()
        guard let index = state.names.firstIndex(of: item) else { throw Guidance("That spoken name is no longer saved.") }
        var next = state
        next.names.remove(at: index)
        try commit(next)
    }

    func checkSpace(for key: String) throws {
        guard names.count + routines.count < Self.limit else { throw Guidance("Remove a saved item before adding another.") }
        guard !routines.contains(where: { $0.key == key }), !names.contains(where: { $0.key == key }) else {
            throw Routine.conflict
        }
    }

    /// Synchronous, in-memory feedback for the name field. The final save
    /// separately checks the disk snapshot and the installed-app catalogue.
    package func checkRoutineName(_ name: String) throws {
        if let issue { throw Guidance(issue) }
        try checkSpace(for: Routine.key(Routine.validateName(name)))
    }

    func add(_ item: Routine) throws {
        try checkCurrent()
        try checkSpace(for: item.key)
        var next = state
        next.routines = routines + [item]
        try commit(next)
    }

    package func remove(_ item: Routine) throws {
        try checkCurrent()
        guard let index = routines.firstIndex(of: item) else { throw Guidance("That routine is no longer saved.") }
        var next = state
        next.routines?.remove(at: index)
        if next.routines?.isEmpty == true { next.routines = nil }
        try commit(next)
    }

    package func checkCurrent() throws {
        if let issue { throw Guidance(issue) }
        guard let url else { return }
        do {
            let current = try SavedFile.withParent(url, create: false, SavedFile.read)
            guard current == snapshot else { throw Self.changed }
        } catch {
            issue = Self.changed.message
            throw Self.changed
        }
    }

    private static func encode(_ state: State) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(state)
    }

    private func commit(_ next: State) throws {
        if let url {
            do {
                let data = try Self.encode(next)
                snapshot = try SavedFile.withParent(url, create: true) { parent, leaf in
                    guard let parent else { throw Self.cannotSave }
                    return try SavedFile.write(data, in: parent, as: leaf, existing: snapshot != nil) {
                        try checkCurrent()
                        let currentParent = try SavedFile.withParent(url, create: false) { current, _ in
                            try current.map(SavedFile.identity)
                        }
                        guard try currentParent == SavedFile.identity(parent) else {
                            issue = Self.changed.message
                            throw Self.changed
                        }
                    }
                }
            } catch {
                if let issue { throw Guidance(issue) }
                throw Self.cannotSave
            }
        }
        state = next
    }
}

/// Use descriptor-relative operations so none of the path lookups follow links.
private enum SavedFile {
    private static let maximumBytes = 128 * 1024

    struct Snapshot: Equatable {
        let data: Data
        let device: dev_t
        let inode: ino_t
        let modified: [Int]

        init(_ data: Data, _ info: stat) {
            self.data = data
            device = info.st_dev
            inode = info.st_ino
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
    }

    private static var invalid: Guidance { SavedItems.invalidFile }

    static func withParent<T>(_ url: URL, create: Bool, _ body: (Int32?, String) throws -> T) throws -> T {
        let path = url.path
        var parts = path.split(separator: "/").map(String.init)
        guard url.isFileURL, url.host?.isEmpty != false, path.hasPrefix("/"), !path.hasSuffix("/"),
              parts.count >= 2, !parts.contains(where: { $0 == "." || $0 == ".." || $0.utf8.contains(0) }) else {
            throw invalid
        }
        // macOS exposes these OS-managed directories through fixed root aliases.
        if parts[0] == "var" || parts[0] == "tmp" { parts.insert("private", at: 0) }
        let leaf = parts.removeLast()
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw invalid }
        defer { close(directory) }
        for component in parts {
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            var child = openat(directory, component, flags)
            if child < 0 && errno == ENOENT {
                guard create else { return try body(nil, leaf) }
                guard mkdirat(directory, component, 0o700) == 0 || errno == EEXIST else { throw invalid }
                child = openat(directory, component, flags)
            }
            guard child >= 0 else { throw invalid }
            close(directory)
            directory = child
        }
        return try body(directory, leaf)
    }

    static func read(_ parent: Int32?, _ leaf: String) throws -> Snapshot? {
        guard let parent else { return nil }
        var info = stat()
        if fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw invalid
        }
        try validate(info)
        let file = openat(parent, leaf, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        defer { close(file) }
        let opened = try metadata(file)
        guard opened.st_ino == info.st_ino, opened.st_dev == info.st_dev else { throw invalid }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw invalid }
        let current = try metadata(file)
        guard data.count == current.st_size,
              Snapshot(data, opened) == Snapshot(data, current) else { throw invalid }
        return Snapshot(data, current)
    }

    static func identity(_ directory: Int32) throws -> [UInt64] {
        var info = stat()
        guard fstat(directory, &info) == 0 else { throw invalid }
        return [UInt64(info.st_dev), info.st_ino]
    }

    private static func metadata(_ file: Int32) throws -> stat {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw invalid }
        try validate(info)
        return info
    }

    private static func validate(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, info.st_size <= maximumBytes else { throw invalid }
    }

    static func write(_ data: Data, in parent: Int32, as leaf: String, existing: Bool,
                      checkCurrent: () throws -> Void) throws -> Snapshot {
        guard data.count <= maximumBytes else { throw invalid }
        let temporary = ".Saved-" + UUID().uuidString
        let file = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        defer { close(file); unlinkat(parent, temporary, 0) }
        try handle.write(contentsOf: data)
        guard fchmod(file, 0o600) == 0, fsync(file) == 0 else { throw invalid }
        let result = Snapshot(data, try metadata(file))
        try checkCurrent()
        let renamed = existing ? renameat(parent, temporary, parent, leaf)
            : renameatx_np(parent, temporary, parent, leaf, UInt32(RENAME_EXCL))
        guard renamed == 0 else { throw invalid }
        return result
    }
}
