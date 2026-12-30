import AppKit

enum PiPSettings {
    static let autoPiPKey = "autoPictureInPicture"

    static var autoPiP: Bool {
        get {
            guard UserDefaults.standard.object(forKey: autoPiPKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: autoPiPKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoPiPKey)
        }
    }
}

@MainActor
enum PiPState {
    static var pipTabs: Set<UInt64> = []
    static var autoPiPTab: UInt64?
    static var autoPiPFromAppDeactivate = false
    static var documentWindow: PiPWindow?
    private static var observingApp = false

    static func observeAppActivation() {
        guard !observingApp else { return }
        observingApp = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { handleAppResignActive() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { handleAppBecomeActive() }
        }
    }

    private static func handleAppResignActive() {
        guard PiPSettings.autoPiP, !MBEngine.isQuitting, autoPiPTab == nil else { return }
        let hasManualPiP = !pipTabs.isEmpty
        guard !hasManualPiP else { return }
        let stores = ([BrowserStore.front].compactMap(\.self) + BrowserStore.windows.filter { $0 !== BrowserStore.front })
            .filter { $0.window?.isVisible == true && $0.window?.isMiniaturized == false }
        var candidates: [(BrowserStore, UInt64, MBWebView)] = []
        var seen = Set<UInt64>()
        for store in stores {
            for id in store.visiblePaneIDs where seen.insert(id).inserted {
                guard !store.isInLittleWindow(id),
                      !store.isInPictureInPicture(id),
                      store.core.tab(id: id)?.muted != true,
                      let view = store.views[id]
                else { continue }
                candidates.append((store, id, view))
            }
        }
        tryEnterAppDeactivatePiP(candidates, index: 0)
    }

    private static func tryEnterAppDeactivatePiP(_ candidates: [(BrowserStore, UInt64, MBWebView)], index: Int) {
        guard index < candidates.count, !NSApp.isActive, !MBEngine.isQuitting, pipTabs.isEmpty else { return }
        let (store, id, view) = candidates[index]
        view.enterPictureInPictureAutomatically { entered in
            MainActor.assumeIsolated {
                if entered {
                    if NSApp.isActive, store.isVisiblePane(id) {
                        view.exitPictureInPicture()
                    } else {
                        autoPiPTab = id
                        autoPiPFromAppDeactivate = true
                    }
                } else {
                    tryEnterAppDeactivatePiP(candidates, index: index + 1)
                }
            }
        }
    }

    private static func handleAppBecomeActive() {
        guard autoPiPFromAppDeactivate, let autoID = autoPiPTab else { return }
        let visible = BrowserStore.windows.contains { $0.window?.isVisible == true && $0.isVisiblePane(autoID) }
        guard visible else {
            autoPiPFromAppDeactivate = false
            return
        }
        autoPiPTab = nil
        autoPiPFromAppDeactivate = false
        BrowserStore.holder(of: autoID)?.views[autoID]?.exitPictureInPicture()
    }

    static func clearAutoPiP() {
        autoPiPTab = nil
        autoPiPFromAppDeactivate = false
    }

    static func notifyAll() {
        for store in BrowserStore.windows {
            store.changed(.media)
        }
    }

    static func closeDocumentWindow(for tabID: UInt64? = nil) {
        guard let window = documentWindow else { return }
        if let tabID, window.openerTabID != tabID { return }
        documentWindow = nil
        window.dismiss()
    }

    static func exitAllVideoPiP(except keeping: UInt64? = nil) {
        for id in Array(pipTabs) where id != keeping {
            BrowserStore.holder(of: id)?.views[id]?.exitPictureInPicture()
        }
    }
}

extension BrowserStore {
    func isInPictureInPicture(_ tabID: UInt64) -> Bool {
        PiPState.pipTabs.contains(tabID)
    }

    var activePictureInPictureTab: UInt64? {
        if let id = visibleTabID, isInPictureInPicture(id) { return id }
        return PiPState.pipTabs.first
    }

    func togglePictureInPicture(_ tabID: UInt64? = nil) {
        if let id = tabID {
            togglePictureInPictureForTab(id, fallbackToActive: false)
            return
        }
        if let id = visibleTabID {
            togglePictureInPictureForTab(id, fallbackToActive: true)
        } else if let pipID = PiPState.pipTabs.first {
            exitPictureInPicture(for: pipID)
        }
    }

    private func togglePictureInPictureForTab(_ tabID: UInt64, fallbackToActive: Bool) {
        if isInPictureInPicture(tabID) {
            exitPictureInPicture(for: tabID)
            return
        }
        guard let view = Self.holder(of: tabID)?.views[tabID] ?? views[tabID] else {
            if fallbackToActive, let pipID = PiPState.pipTabs.first {
                exitPictureInPicture(for: pipID)
            }
            return
        }
        view.togglePictureInPicture { [weak self] active in
            MainActor.assumeIsolated {
                guard let self else { return }
                if active {
                    PiPState.clearAutoPiP()
                    PiPState.closeDocumentWindow()
                } else if fallbackToActive, let pipID = PiPState.pipTabs.first {
                    self.exitPictureInPicture(for: pipID)
                } else if !self.isInPictureInPicture(tabID) {
                    self.showToast(Toast(message: "No video on this page", symbol: "pip"), duration: 2)
                }
            }
        }
    }

    func exitPictureInPicture(for tabID: UInt64) {
        if PiPState.autoPiPTab == tabID { PiPState.clearAutoPiP() }
        PiPState.closeDocumentWindow(for: tabID)
        (Self.holder(of: tabID)?.views[tabID] ?? views[tabID])?.exitPictureInPicture()
    }

    func handleTabSwitchForPiP(from previous: UInt64?, to current: UInt64?) {
        if let previous {
            views[previous]?.probeMedia()
        }
        if let autoID = PiPState.autoPiPTab, isVisiblePane(autoID) {
            PiPState.autoPiPTab = nil
            PiPState.autoPiPFromAppDeactivate = false
            (Self.holder(of: autoID)?.views[autoID] ?? views[autoID])?.exitPictureInPicture()
        }
        guard PiPSettings.autoPiP,
              let previous,
              previous != current,
              !isVisiblePane(previous),
              !isInLittleWindow(previous),
              !isInPictureInPicture(previous),
              core.tab(id: previous)?.muted != true,
              let view = views[previous]
        else { return }
        let hasManualPiP = !PiPState.pipTabs.isEmpty && PiPState.pipTabs != Set([PiPState.autoPiPTab].compactMap(\.self))
        guard !hasManualPiP else { return }
        view.enterPictureInPictureAutomatically { [weak self] entered in
            MainActor.assumeIsolated {
                guard let self, entered else { return }
                if self.isVisiblePane(previous) {
                    self.views[previous]?.exitPictureInPicture()
                } else {
                    PiPState.autoPiPTab = previous
                    PiPState.autoPiPFromAppDeactivate = false
                }
            }
        }
    }

    func tearDownView(_ view: MBWebView, id: UInt64) {
        cleanupPictureInPicture(for: id, view: view)
        webContainer.stopDrawing(view)
        view.close()
    }

    func cleanupPictureInPicture(for tabID: UInt64, view: MBWebView? = nil) {
        if PiPState.autoPiPTab == tabID { PiPState.clearAutoPiP() }
        PiPState.closeDocumentWindow(for: tabID)
        if PiPState.pipTabs.remove(tabID) != nil {
            (view ?? views[tabID])?.exitPictureInPicture()
            PiPState.notifyAll()
        }
    }

    func returnFromPictureInPicture(_ tabID: UInt64) {
        if PiPState.autoPiPTab == tabID { PiPState.clearAutoPiP() }
        let targetStore = Self.holder(of: tabID) ?? self
        let space = targetStore.spaceID(of: tabID) ?? targetStore.activeSpace.id
        targetStore.select(tabID, in: space)
        if let window = targetStore.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }

    @objc(webView:didChangePictureInPicture:)
    nonisolated func webView(_ view: MBWebView, didChangePictureInPicture active: Bool) {
        MainActor.assumeIsolated {
            let id = view.tabID
            guard id != 0 else { return }
            if active {
                PiPState.pipTabs.insert(id)
                if PiPState.documentWindow?.openerTabID != id {
                    PiPState.closeDocumentWindow()
                }
            } else {
                PiPState.pipTabs.remove(id)
                if PiPState.autoPiPTab == id {
                    PiPState.autoPiPTab = nil
                    PiPState.autoPiPFromAppDeactivate = false
                }
            }
            PiPState.notifyAll()
        }
    }

    @objc(webViewRequestsFocusFromPictureInPicture:)
    nonisolated func webViewRequestsFocusFromPictureInPicture(_ view: MBWebView) {
        MainActor.assumeIsolated {
            guard view.tabID != 0 else { return }
            returnFromPictureInPicture(view.tabID)
        }
    }

    @objc(webView:hostsPictureInPicture:size:)
    nonisolated func webView(_ view: MBWebView, hostsPictureInPicture pip: MBWebView, size: NSSize) -> Bool {
        MainActor.assumeIsolated {
            guard views[view.tabID] === view else { return false }
            PiPState.closeDocumentWindow()
            PiPState.exitAllVideoPiP()
            PiPState.clearAutoPiP()
            let space = snapshot.spaces.first { s in
                s.today.contains { $0.id == view.tabID } || s.pinned.contains { $0.id == view.tabID }
                    || s.favorites.contains { $0.id == view.tabID }
            }
            let color = RGB(space?.color ?? Theme.spaceColors[0])
            let window = PiPWindow(view: pip, opener: view, store: self, color: color, size: size) {
                PiPState.documentWindow = nil
            }
            PiPState.documentWindow = window
            window.show()
            return true
        }
    }
}

extension TabRowData {
    var badgeIndicator: (symbol: String, tip: String)? {
        if inPictureInPicture { return ("pip.fill", "Playing in Picture in Picture") }
        if inLittleWindow { return ("macwindow", "Open in a little window") }
        if inSplit { return ("rectangle.split.2x1", "Open in Split View") }
        return nil
    }
}

@MainActor
final class PiPMenuTarget: NSObject, NSMenuItemValidation {
    static let shared = PiPMenuTarget()

    private var store: BrowserStore? { BrowserStore.front }

    @objc func togglePictureInPicture(_ sender: Any?) {
        store?.togglePictureInPicture()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let store else { return false }
        let active = store.visibleTabID.map { store.isInPictureInPicture($0) } ?? false
        item.title = active ? "Exit Picture in Picture" : "Picture in Picture"
        return store.visibleTabID != nil || store.activePictureInPictureTab != nil
    }
}

@MainActor
extension NSMenu {
    func addingPiPItems() -> NSMenu {
        PiPState.observeAppActivation()
        guard let view = items.first(where: { $0.title == "View" })?.submenu else { return self }
        let item = NSMenuItem(
            title: "Picture in Picture",
            action: #selector(PiPMenuTarget.togglePictureInPicture(_:)),
            keyEquivalent: "p"
        )
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = PiPMenuTarget.shared
        if let fullscreen = view.items.lastIndex(where: { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }) {
            view.insertItem(item, at: fullscreen)
        } else {
            view.addItem(item)
        }
        return self
    }
}

@MainActor
extension CommandAction {
    static func pipActions(for store: BrowserStore) -> [Self] {
        var list: [Self] = []
        if let id = store.visibleTabID {
            let active = store.isInPictureInPicture(id)
            list.append(Self(
                id: "pip-toggle",
                title: active ? "Exit Picture in Picture" : "Picture in Picture",
                symbol: active ? "pip.exit" : "pip.enter",
                shortcut: "⇧⌘P",
                keywords: ["pip", "picture", "video", "float", "mini", "player"]
            ) { store.togglePictureInPicture(id) })
        } else if let pipID = store.activePictureInPictureTab {
            list.append(Self(
                id: "pip-exit",
                title: "Exit Picture in Picture",
                symbol: "pip.exit",
                shortcut: "⇧⌘P",
                keywords: ["pip", "picture", "video", "float", "mini"]
            ) { store.exitPictureInPicture(for: pipID) })
        }
        let auto = PiPSettings.autoPiP
        list.append(Self(
            id: "pip-auto",
            title: auto ? "Turn Off Automatic Picture in Picture" : "Turn On Automatic Picture in Picture",
            symbol: "pip",
            keywords: ["pip", "auto", "picture", "video", "switch", "tab"]
        ) {
            PiPSettings.autoPiP = !auto
            store.showToast(Toast(message: auto ? "Automatic Picture in Picture off" : "Automatic Picture in Picture on",
                                  symbol: "pip"), duration: 2)
        })
        return list
    }
}
