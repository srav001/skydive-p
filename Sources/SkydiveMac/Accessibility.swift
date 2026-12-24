import ApplicationServices
import Foundation
import SkydiveCore

/// Synchronous Accessibility calls. Only used on the desktop's serial executor.
enum AX {
    /// A positive preflight is advisory. A denial on a real read or
    /// write must stop the action, never trigger a mouse/key fallback.
    static func checked(_ status: AXError, in app: App) throws -> AXError {
        if status == .apiDisabled {
            try Safety.checkApp(app)
            throw Access.denied(app)
        }
        return status
    }

    static func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
        return result
    }

    static func settable(_ item: AXUIElement, _ key: String, in app: App) throws -> Bool {
        var writable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(item, key as CFString, &writable)
        return try checked(status, in: app) == .success && writable.boolValue
    }

    static func set(_ item: AXUIElement, _ key: String, _ value: CFTypeRef, in app: App) throws -> AXError {
        try checked(AXUIElementSetAttributeValue(item, key as CFString, value), in: app)
    }

    static func element(_ item: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(item, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// A detached WebKit reference is neither a secure field nor evidence
    /// that there is no focused control. Never use it to authorize input.
    static func focus(_ root: AXUIElement, in app: App) throws -> (element: AXUIElement, node: Node)? {
        var value: CFTypeRef?
        let status = try checked(AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value), in: app)
        if status == .noValue || status == .attributeUnsupported { return nil }
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { throw NativeScreen.changed }
        let element = value as! AXUIElement
        guard let node = Node(element) else { throw NativeScreen.changed }
        return (element, node)
    }

    static func focusedWindow(_ root: AXUIElement, in app: App) throws -> AXUIElement? {
        func read(_ item: AXUIElement, _ key: String) throws -> AXUIElement? {
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, key as CFString, &result)
            guard try checked(status, in: app) == .success, let result, CFGetTypeID(result) == AXUIElementGetTypeID()
            else { return nil }
            return (result as! AXUIElement)
        }
        return try read(root, kAXFocusedWindowAttribute) ??
            read(root, kAXFocusedUIElementAttribute).flatMap { try read($0, kAXWindowAttribute) } ??
            read(root, kAXMainWindowAttribute)
    }

    /// Absence of children and failure to inspect a subtree are different:
    /// only the former is a complete privacy scan.
    static func children(_ item: AXUIElement, limit: Int) -> [AXUIElement]? {
        var elements: CFArray?
        guard limit > 0 else { return nil }
        switch AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, limit, &elements) {
        case .success: return elements as? [AXUIElement]
        case .attributeUnsupported, .noValue: return []
        case .illegalArgument:
            // AppKit can reject index zero on an empty array. A bad range
            // or a malformed attribute isn't proof that a subtree is empty.
            var count = 0
            guard AXUIElementGetAttributeValueCount(item, kAXChildrenAttribute as CFString, &count) == .success,
                  count == 0 else { return nil }
            return []
        default: return nil
        }
    }

    static func read<T>(_ value: CFTypeRef?, as type: AXValueType, fallback: T) -> T {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return fallback }
        let boxed = value as! AXValue
        guard AXValueGetType(boxed) == type else { return fallback }
        var extracted = fallback
        return withUnsafeMutablePointer(to: &extracted) { AXValueGetValue(boxed, type, $0) } ? extracted : fallback
    }

    static func frame(_ item: AXUIElement) -> CGRect {
        CGRect(origin: read(attribute(item, kAXPositionAttribute), as: .cgPoint, fallback: CGPoint.zero),
               size: read(attribute(item, kAXSizeAttribute), as: .cgSize, fallback: CGSize.zero))
    }

    static func hit(at point: CGPoint) -> AXUIElement? {
        var target: AXUIElement?
        AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &target)
        return target
    }

    static func matches(_ hit: AXUIElement, orAncestor item: AXUIElement) -> Bool {
        var next: AXUIElement? = hit
        for _ in 0..<32 {
            guard let current = next else { break }
            if CFEqual(current, item) { return true }
            next = element(current, kAXParentAttribute)
        }
        return false
    }

    /// Unknown ancestry proves neither a web editor nor browser chrome.
    static func insideWebPage(_ item: AXUIElement) -> Bool? {
        var next: AXUIElement? = item
        for _ in 0..<32 {
            guard let current = next, let role = attribute(current, kAXRoleAttribute) as? String else { return nil }
            if role == "AXWebArea" { return true }
            if role == "AXWindow" || role == "AXApplication" { return false }
            next = element(current, kAXParentAttribute)
        }
        return nil
    }

    static func isSecure(_ item: AXUIElement) -> Bool {
        let role = attribute(item, kAXSubroleAttribute) as? String
        return role?.lowercased().contains("secure") == true || attribute(item, "AXProtectedContent") as? Bool == true
    }

    /// Don't ask for the value of editable fields when building a prompt. Pull
    /// a value separately only for roles whose visible label or state lives there.
    struct Node {
        static let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
            kAXFocusedAttribute, "AXProtectedContent", "AXHidden", kAXIdentifierAttribute
        ]
        let role: String
        let identifier: String?
        let label: String
        let frame: CGRect
        let enabled: Bool
        let hidden: Bool
        let focused: Bool
        let secure: Bool
        let isOn: Bool?
        let selectedRow: Bool

        init?(_ element: AXUIElement) {
            var response: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, [], &response) == .success,
                  let response = response as? [CFTypeRef], response.count == Self.attributes.count,
                  let rawRole = response[0] as? String else { return nil }
            let subtype = (response[1] as? String) ?? ""
            role = subtype == "AXSearchField" ? subtype : rawRole
            identifier = response[11] as? String
            hidden = response[10] as? Bool == true
            enabled = !hidden && response[7] as? Bool != false
            focused = response[8] as? Bool == true
            secure = subtype.lowercased().contains("secure") || response[9] as? Bool == true
            frame = CGRect(origin: read(response[5], as: .cgPoint, fallback: CGPoint.zero),
                           size: read(response[6], as: .cgSize, fallback: CGSize.zero))
            let toggle = Control.toggleRole(role)
            // A sidebar is usually an outline. Don't confuse its current
            // section with a selected item in the main table.
            selectedRow = role == "AXRow" && attribute(element, kAXSelectedAttribute) as? Bool == true &&
                AX.element(element, kAXParentAttribute).flatMap { attribute($0, kAXRoleAttribute) as? String } == "AXTable"
            let raw = !secure && (toggle || role == "AXStaticText") ? attribute(element, kAXValueAttribute) : nil
            isOn = toggle ? Self.state(raw as? NSNumber) : nil
            let text = [response[2], response[3], response[4], raw].lazy.compactMap { ($0 as? String)?.trimmed }
                .first { !$0.isEmpty }
            var caption = text
            if caption == nil, toggle, !secure, let title = AX.element(element, kAXTitleUIElementAttribute),
               attribute(title, kAXRoleAttribute) as? String == "AXStaticText", !AX.isSecure(title) {
                caption = (attribute(title, kAXValueAttribute) as? String)?.trimmed
            }
            // A prefix is not an exact caption. Keep the real identity of
            // actionable nodes; don't retain whole pages of static text.
            let value = caption ?? ""
            if value.utf8.count > 4096 && role != "AXStaticText" { return nil }
            label = secure || (role == "AXStaticText" && value.utf8.count > 1024) ? "" : value
        }

        // A mixed checkbox is neither checked nor unchecked. NSNumber.boolValue
        // would treat every nonzero state (including mixed) as checked.
        static func state(_ number: NSNumber?) -> Bool? {
            switch number?.doubleValue {
            case 0: false
            case 1: true
            default: nil
            }
        }

        func control(_ id: Int, source: Control.Source = .accessibility, owners: [Control.Owner] = [],
                     inSelectedRow: Bool? = nil, isFocus: Bool = false) -> Control {
            Control(id, role: role, label: label, rect: frame, source: source, isOn: isOn, focused: isFocus || focused,
                    selectedRow: selectedRow, inSelectedRow: inSelectedRow, owners: owners, identifier: identifier)
        }

        var protectedInput: Bool { secure || control(0).editable && Safety.sensitiveLabel(label) }
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
