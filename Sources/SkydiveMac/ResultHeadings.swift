import ApplicationServices
import Foundation

/// AX supplies evidence of a result heading, not arbitrary page text. Unknown
/// structure, embedded documents and known non-organic surfaces fail closed.
enum ResultHeadings {
    struct Node<ID: Equatable> {
        let role: String
        var parent: ID? = nil
        var metadata: [String] = []
        var unavailable = false

        var excluded: Bool {
            unavailable || metadata.contains { value in
                let words = value.lowercased().split { !$0.isLetter && !$0.isNumber }
                return words.contains { exclusions.contains($0) }
            }
        }
    }

    private static let exclusions: Set<Substring> = [
        "ad", "ads", "advertisement", "advertisements", "advertising", "sponsored",
        "tads", "tadsb", "bottomads", "topads", "ueierd", "commercial", "promoted",
        "iframe", "frame", "navigation", "navbar", "header", "footer", "sidebar",
        "tabs", "tablist", "axframe", "axlandmarknavigation", "axlandmarkbanner",
        "axlandmarkcomplementary", "axlandmarkcontentinfo", "axlandmarksearch",
        "axlandmarkregion", "axlandmarkform", "axlandmarkapplication", "axtabpanel"
    ]
    private static let containers: Set<String> = [
        "AXHeading", "AXGroup", "AXGenericContainer", "AXList", "AXListItem", "AXArticle",
        "AXMain", "AXLandmarkMain", "AXSection", "AXLayoutArea", "AXLayoutItem"
    ]

    static func qualifies<ID: Equatable>(
        _ link: ID, in webArea: ID,
        read: (ID) -> Node<ID>?, children: (ID) -> [ID]?
    ) -> Bool {
        guard link != webArea, let node = read(link), node.role == "AXLink", !node.excluded,
              let parent = node.parent, let immediate = read(parent), !immediate.excluded,
              parent == webArea ? immediate.role == "AXWebArea" : containers.contains(immediate.role) else { return false }
        // Check immediate heading evidence before following the rest of the
        // ancestry. Ordinary sitelinks and snippets do not merit the walk.
        guard immediate.role == "AXHeading" || children(link)?.contains(where: {
            guard let child = read($0) else { return false }
            return child.parent == link && child.role == "AXHeading" && !child.excluded
        }) == true else { return false }
        if parent == webArea { return true }

        var next = immediate.parent
        for _ in 0..<15 {
            guard let current = next, let ancestor = read(current), !ancestor.excluded else { return false }
            if current == webArea { return ancestor.role == "AXWebArea" }
            guard containers.contains(ancestor.role) else { return false }
            next = ancestor.parent
        }
        return false
    }

    static func destination(of link: AXUIElement, in webArea: AXUIElement) -> URL? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(25))
        guard qualifies(link, in: webArea, read: {
            ContinuousClock.now < deadline ? read($0) : nil
        }, children: {
            guard ContinuousClock.now < deadline, let children = AX.children($0, limit: 8), children.count < 8
            else { return nil }
            return children
        }), ContinuousClock.now < deadline,
           let page = address(AX.attribute(webArea, kAXURLAttribute)),
           let url = address(AX.attribute(link, kAXURLAttribute)) else { return nil }
        return direct(url, from: page)
    }

    private static let attributes = [
        kAXRoleAttribute, kAXParentAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
        "AXDOMIdentifier", "AXDOMClassList", "AXHidden", kAXEnabledAttribute, "AXDownload"
    ]

    private static func read(_ element: AXUIElement) -> Node<AXUIElement>? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
              let values = values as? [CFTypeRef], values.count == attributes.count,
              let role = values[0] as? String else { return nil }
        let metadata = values[2...5].flatMap { value -> [String] in
            if let string = value as? String { return [string] }
            return value as? [String] ?? []
        }
        return Node(role: role, parent: CFGetTypeID(values[1]) == AXUIElementGetTypeID() ? (values[1] as! AXUIElement) : nil,
                    metadata: metadata, unavailable: values[6] as? Bool == true || values[7] as? Bool == false ||
                        values[8] as? Bool == true || values[8] is String)
    }

    private static func address(_ value: CFTypeRef?) -> URL? {
        if let url = value as? URL { return url }
        guard let string = value as? String else { return nil }
        return URL(string: string, encodingInvalidCharacters: false)
    }

    private static let localSuffixes: Set<String> = [
        "localhost", "local", "internal", "home", "lan", "test", "invalid", "example", "onion", "arpa"
    ]
    private static let intermediaries = [
        "googleadservices.com", "doubleclick.net", "googlesyndication.com", "bingj.com",
        "r.msn.com", "bit.ly", "t.co", "tinyurl.com"
    ]
    private static let redirectOrDownload: Set<String> = [
        "redirect", "redir", "url", "aclk", "ck", "l", "download", "downloads"
    ]
    private static let downloadExtensions: Set<String> = [
        "zip", "gz", "bz2", "xz", "tar", "rar", "7z", "dmg", "pkg", "iso", "exe", "msi",
        "apk", "deb", "rpm", "appimage", "crx", "torrent"
    ]
    private static let clickOrDownloadKeys: Set<String> = [
        "adurl", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "gad_source", "uddg", "download"
    ]

    static func direct(_ url: URL, from page: URL) -> URL? {
        guard url.baseURL == nil, url.absoluteString.utf8.count <= 8192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == (scheme == "https" ? 443 : 80),
              let host = parts.encodedHost?.lowercased(), let pageHost = page.host()?.lowercased()
        else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last, suffix.first?.isASCII == true,
              suffix.first?.isLetter == true, !localSuffixes.contains(String(suffix)),
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        func within(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        let engine = pageHost.hasPrefix("www.") ? String(pageHost.dropFirst(4)) : pageHost
        guard !within(engine), !intermediaries.contains(where: within),
              !(pageHost.contains("google.") && labels.contains("google")) else { return nil }
        let path = parts.path.lowercased()
        let segments = path.split(separator: "/")
        let last = segments.last ?? ""
        guard !path.contains("\\"), !path.contains("%"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !segments.contains(where: { redirectOrDownload.contains(String($0)) }),
              !downloadExtensions.contains(String(last.split(separator: ".").last ?? "")),
              parts.queryItems?.contains(where: { clickOrDownloadKeys.contains($0.name.lowercased()) }) != true
        else { return nil }
        return url
    }
}
