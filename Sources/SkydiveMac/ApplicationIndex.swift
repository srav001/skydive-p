import AppKit
import Darwin
import SkydiveCore

/// Resolve only installed, regular applications. No arbitrary paths, URL handlers or AppleScript.
actor ApplicationIndex {
    private struct Signature: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds, modifiedNanos, changedSeconds, changedNanos: Int

        init?(_ path: String) {
            var status = stat()
            guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
            device = status.st_dev
            inode = status.st_ino
            size = status.st_size
            (modifiedSeconds, modifiedNanos) = (status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec)
            (changedSeconds, changedNanos) = (status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec)
        }
    }

    private struct Entry {
        let app: App
        let keys: Set<String>
    }

    private let directories: [URL]
    private var installed: [String: [App]]?
    private var metadata: [String: (Signature, Entry)] = [:]
    private var duplicateIDs: Set<String> = []

    init(roots: [URL] = FileManager.default.urls(for: .applicationDirectory,
                                                in: [.userDomainMask, .localDomainMask, .systemDomainMask])) {
        directories = roots.flatMap { [$0, $0.appendingPathComponent("Utilities", isDirectory: true)] }
    }

    /// A personal binding cannot depend on whichever copy happens to be
    /// running. Re-read installed identities only when using a saved item.
    func resolveCurrent(_ names: [String]) throws -> [App?] {
        let now = index()
        installed = now
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(Self.app)
        return try names.map { name in
            let key = App.lookupKey(name)
            let apps = now[key] ?? []
            let active = running.filter { App.nameKey($0.name) == key }
            guard apps.count <= 1, Set((active + apps).map(\.bundle)).count <= 1,
                  !apps.contains(where: { duplicateIDs.contains($0.bundle) }) else {
                throw Guidance("More than one app matches \(name). Check the app in Saved.")
            }
            if !active.isEmpty && apps.isEmpty {
                throw Guidance("I couldn’t verify the installed copy of \(name).")
            }
            return apps.first
        }
    }

    func choices() -> [App] {
        let now = index()
        installed = now
        return now.compactMap { key, apps in
            guard apps.count == 1, let app = apps.first, App.lookupKey(app.name) == key,
                  !duplicateIDs.contains(app.bundle),
                  (try? AppBinding(app)) != nil else { return nil }
            return app
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func resolve(_ requested: String) throws -> App? {
        let key = App.lookupKey(requested)
        guard !key.isEmpty else { return nil }
        let active = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.localizedName.map(App.nameKey) == key
        }.compactMap(Self.app)
        if active.count == 1 { return active[0] }
        if installed == nil { installed = index() }
        let matches = installed?[key] ?? []
        guard matches.count <= 1 else { throw Guidance("More than one app is called \(requested). Open the one you want first.") }
        return matches.first
    }

    static func app(_ running: NSRunningApplication) -> App? {
        guard let id = running.bundleIdentifier, let name = running.localizedName else { return nil }
        return App(name, bundle: id, pid: running.processIdentifier)
    }

    private func index() -> [String: [App]] {
        var result: [String: [App]] = [:]
        var fresh: [String: (Signature, Entry)] = [:]
        var ids: [String: String] = [:]
        duplicateIDs.removeAll(keepingCapacity: true)
        // Discover every candidate again. Only unchanged plist metadata is reused.
        for directory in directories {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                         options: .skipsHiddenFiles) else { continue }
            let prefix = directory.path + "/"
            for url in urls {
                let file = url.lastPathComponent
                guard file.hasSuffix(".app") else { continue }
                let path = prefix + file
                // Core Foundation prefers the macOS-specific plist over the generic one.
                // Leave other bundle layouts to Core Foundation without caching them.
                let signature = Signature(path + "/Contents/Info-macos.plist") ?? Signature(path + "/Contents/Info.plist")
                let entry: Entry
                if let signature, let known = metadata[path], signature == known.0 {
                    entry = known.1
                } else {
                    guard let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any],
                          let id = info["CFBundleIdentifier"] as? String,
                          id != Bundle.main.bundleIdentifier else { continue }
                    let name = String(file.dropLast(4))
                    let keys = Set([name, info["CFBundleDisplayName"] as? String].compactMap { $0.map(App.nameKey) })
                    entry = Entry(app: App(name, bundle: id), keys: keys)
                }
                if let signature { fresh[path] = (signature, entry) }
                if let earlier = ids.updateValue(path, forKey: entry.app.bundle),
                   !Self.sameDirectory(earlier, path) {
                    duplicateIDs.insert(entry.app.bundle)
                }
                for key in entry.keys where result[key]?.contains(entry.app) != true {
                    result[key, default: []].append(entry.app)
                }
            }
        }
        metadata = fresh
        return result
    }

    private static func sameDirectory(_ left: String, _ right: String) -> Bool {
        var a = stat(), b = stat()
        return stat(left, &a) == 0 && stat(right, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }
}
