import AppKit

@MainActor
final class SplitMenuTarget: NSObject, NSMenuItemValidation {
    static let shared = SplitMenuTarget()

    private var store: BrowserStore? { BrowserStore.front }

    @objc func addSplitView(_ sender: Any?) {
        guard let store, store.canAddSplitPane else { return }
        store.commandBar = .newSplit
    }

    @objc func swapSplitPanes(_ sender: Any?) {
        guard let store, let id = store.visibleTabID else { return }
        store.swapSplitPane(id)
    }

    @objc func separateSplitPane(_ sender: Any?) {
        guard let store, let id = store.visibleTabID else { return }
        store.unsplitTab(id)
    }

    @objc func nextSplitPane(_ sender: Any?) {
        store?.focusAdjacentPane(1)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let store else { return false }
        switch item.action {
        case #selector(addSplitView(_:)):
            return store.canAddSplitPane
        case #selector(swapSplitPanes(_:)), #selector(separateSplitPane(_:)), #selector(nextSplitPane(_:)):
            return store.activeSplit != nil
        default:
            return true
        }
    }
}

@MainActor
extension NSMenu {
    func addingSplitItems() -> NSMenu {
        guard let tabs = items.first(where: { $0.title == "Tabs" })?.submenu,
              let pin = tabs.items.firstIndex(where: { $0.title == "Pin/Unpin Tab" }) else { return self }
        struct Entry {
            let title: String
            let action: Selector
            let key: String
            let modifiers: NSEvent.ModifierFlags
        }
        let entries = [
            Entry(title: "Add Split View…", action: #selector(SplitMenuTarget.addSplitView(_:)), key: "s", modifiers: [.command, .option]),
            Entry(title: "Swap Split Panes", action: #selector(SplitMenuTarget.swapSplitPanes(_:)),
                  key: "s", modifiers: [.command, .option, .shift]),
            Entry(title: "Separate from Split View", action: #selector(SplitMenuTarget.separateSplitPane(_:)), key: "", modifiers: []),
            Entry(title: "Switch Split Pane", action: #selector(SplitMenuTarget.nextSplitPane(_:)),
                  key: "]", modifiers: [.command, .option]),
        ]
        var at = pin + 1
        tabs.insertItem(.separator(), at: at)
        at += 1
        for entry in entries {
            let item = NSMenuItem(title: entry.title, action: entry.action, keyEquivalent: entry.key)
            item.keyEquivalentModifierMask = entry.modifiers
            item.target = SplitMenuTarget.shared
            tabs.insertItem(item, at: at)
            at += 1
        }
        return self
    }
}

@MainActor
extension CommandAction {
    static func splitActions(for store: BrowserStore) -> [Self] {
        var list: [Self] = []
        if store.canAddSplitPane {
            list.append(Self(id: "add-split", title: "Add Split View…", symbol: "rectangle.split.2x1",
                             shortcut: "⌥⌘S", keywords: ["split", "pane", "side", "by", "view"]) {
                    store.commandBar = .newSplit
                })
        }
        if let id = store.visibleTabID, store.activeSplit != nil {
            list += [
                Self(id: "swap-split", title: "Swap Split Panes", symbol: "arrow.left.arrow.right",
                     shortcut: "⇧⌥⌘S", keywords: ["split", "pane", "flip"]) { store.swapSplitPane(id) },
                Self(id: "unsplit", title: "Separate from Split View", symbol: "arrow.up.left.and.arrow.down.right",
                     keywords: ["split", "unsplit", "pane", "exit"]) { store.unsplitTab(id) },
                Self(id: "next-split", title: "Switch Split Pane", symbol: "rectangle.split.2x1",
                     shortcut: "⌥⌘]", keywords: ["split", "pane", "focus"]) { store.focusAdjacentPane(1) },
            ]
        }
        return list
    }
}
