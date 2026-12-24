import ApplicationServices
import Foundation
import SkydiveCore

/// Command-D acts on the whole selection, including offscreen items. A
/// visible row or a focus-change notification can't prove which file that is.
struct FinderSelection {
    let container: AXUIElement
    let item: AXUIElement
    let count: Int
    let label: String

    init?(container: AXUIElement, selected: [AXUIElement], count: Int, label: String) {
        guard selected.count == 1, let item = selected.first, count > 0 else { return nil }
        self.container = container
        self.item = item
        self.count = count
        self.label = label
    }

    func matches(_ other: Self?) -> Bool {
        guard let other else { return false }
        return CFEqual(container, other.container) && count == other.count &&
            CFEqual(item, other.item) && label == other.label
    }

    func hasCopy(in other: Self?) -> Bool {
        guard let other else { return false }
        return CFEqual(container, other.container) && other.count == count + 1 && !CFEqual(item, other.item)
    }

    static func capture(_ screen: NativeScreen) -> Self? {
        guard screen.app.bundle == "com.apple.finder", let window = screen.window else { return nil }
        var next = AX.element(screen.root, kAXFocusedUIElementAttribute)
        for _ in 0..<12 {
            guard let list = next, !CFEqual(list, window), let node = AX.Node(list), !node.protectedInput,
                  !node.control(0).editable, AX.attribute(list, kAXSubroleAttribute) as? String != "AXSourceList" else { return nil }
            next = AX.element(list, kAXParentAttribute)
            for (selection, rows) in [(kAXSelectedRowsAttribute, kAXRowsAttribute), (kAXSelectedChildrenAttribute, kAXChildrenAttribute)] {
                var items: CFArray?
                // Reading two is enough to reject any multi-selection.
                guard AXUIElementCopyAttributeValues(list, selection as CFString, 0, 2, &items) == .success,
                      let selected = items as? [AXUIElement] else { continue }
                var count = 0
                guard selected.count == 1, let item = selected.first, let row = AX.Node(item),
                      ["AXRow", "AXIcon", "AXCell", "AXBrowserCell"].contains(row.role),
                      NativeScreen.same(AX.element(item, kAXWindowAttribute), window),
                      AXUIElementGetAttributeValueCount(list, rows as CFString, &count) == .success else { return nil }
                return Self(container: list, selected: selected, count: count, label: row.label)
            }
        }
        return nil
    }
}
