import AppKit

enum SplitDropSide: Equatable {
    case left
    case right
}

enum PageDropTarget: Equatable {
    case littleWindow(UInt64)
    case split(tabID: UInt64, side: SplitDropSide)

    var tabID: UInt64 {
        switch self {
        case .littleWindow(let id): id
        case .split(let id, _): id
        }
    }
}

struct SplitPaneDescriptor {
    let tab: TabInfo
    let view: MBWebView
    let focused: Bool
    let pinned: Bool
}

@MainActor
final class SplitController {
    private unowned let store: BrowserStore
    var pageDrop: PageDropTarget?
    var fullscreenTabID: UInt64?
    private var keptAwakePanes: Set<UInt64> = []
    private var mouseMonitor: Any?

    private static let all = NSMapTable<BrowserStore, SplitController>.weakToStrongObjects()

    static func of(_ store: BrowserStore) -> SplitController {
        if let controller = all.object(forKey: store) { return controller }
        let controller = SplitController(store: store)
        all.setObject(controller, forKey: store)
        return controller
    }

    private init(store: BrowserStore) {
        self.store = store
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouseDown(event) }
            return event
        }
    }

    func tearDown() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        keepAwakePanes([])
    }

    func keepsAwake(_ id: UInt64) -> Bool {
        keptAwakePanes.contains(id)
    }

    func keepAwakePanes(_ next: Set<UInt64>) {
        guard next != keptAwakePanes else { return }
        let removed = keptAwakePanes.subtracting(next)
        let added = next.subtracting(keptAwakePanes)
        keptAwakePanes = next
        for id in removed {
            let heldElsewhere = BrowserStore.open.allObjects.contains {
                $0.isInLittleWindow(id) || ($0 !== store && $0.splits.keepsAwake(id))
            }
            if !heldElsewhere { store.core.setShownElsewhere(id: id, shown: false) }
        }
        for id in added { store.core.setShownElsewhere(id: id, shown: true) }
    }

    private func handleMouseDown(_ event: NSEvent) {
        guard let window = store.window, event.window === window,
              store.commandBar == nil, store.visiblePaneIDs.count > 1,
              let hit = window.contentView?.hitTest(event.locationInWindow),
              hit.isDescendant(of: store.webContainer),
              !Self.isInsideButton(hit, stoppingAt: store.webContainer) else { return }
        let point = store.webContainer.convert(event.locationInWindow, from: nil)
        guard let tabID = store.webContainer.splitPaneID(at: point), tabID != store.visibleTabID else { return }
        store.focusPane(tabID)
    }

    private static func isInsideButton(_ view: NSView, stoppingAt container: NSView) -> Bool {
        var current: NSView? = view
        while let node = current, node !== container {
            if node is SymbolButton || node is NSButton { return true }
            current = node.superview
        }
        return false
    }
}

extension BrowserStore {
    static let maxSplitPanes = 3

    var splits: SplitController { SplitController.of(self) }

    var pageDropTarget: PageDropTarget? { splits.pageDrop }

    var activeSplit: SplitInfo? {
        guard let id = visibleTabID else { return nil }
        return split(for: id, in: activeSpace)
    }

    var visiblePaneIDs: [UInt64] {
        if contentFullscreen, let full = splits.fullscreenTabID, views[full] != nil { return [full] }
        if let split = activeSplit { return split.tabs }
        return visibleTabID.map { [$0] } ?? []
    }

    var canAddSplitPane: Bool {
        visibleTabID != nil && (activeSplit?.tabs.count ?? 1) < Self.maxSplitPanes
    }

    func split(for tabID: UInt64, in space: SpaceInfo? = nil) -> SplitInfo? {
        (space ?? activeSpace).splits.first { $0.tabs.contains(tabID) }
    }

    func isInSplit(_ tabID: UInt64, in space: SpaceInfo? = nil) -> Bool {
        split(for: tabID, in: space) != nil
    }

    func isVisiblePane(_ tabID: UInt64) -> Bool {
        visiblePaneIDs.contains(tabID)
    }

    func focusPane(_ tabID: UInt64) {
        guard tabID != visibleTabID, visiblePaneIDs.contains(tabID) else { return }
        select(tabID, in: activeSpace.id)
    }

    func focusAdjacentPane(_ offset: Int) {
        let panes = visiblePaneIDs
        guard panes.count > 1, let current = visibleTabID, let index = panes.firstIndex(of: current) else { return }
        let next = panes[(index + offset + panes.count) % panes.count]
        focusPane(next)
    }

    func canSplitWithActive(_ tabID: UInt64) -> Bool {
        guard let active = visibleTabID, active != tabID else { return false }
        let inSpace = isFavorite(tabID, in: activeSpace) || isPinned(tabID, in: activeSpace)
            || activeSpace.today.contains { $0.id == tabID }
        guard inSpace else { return false }
        if let split = activeSplit {
            return split.tabs.contains(tabID) || split.tabs.count < Self.maxSplitPanes
        }
        return true
    }

    func splitTab(_ incomingID: UInt64, side: SplitDropSide = .right) {
        guard let anchor = visibleTabID, anchor != incomingID else { return }
        if isInLittleWindow(incomingID) { putBackLittleWindow(incomingID) }
        let insertIndex: UInt32? = side == .left ? 0 : nil
        guard core.splitTabs(spaceId: activeSpace.id, anchorId: anchor, incomingId: incomingID,
                             insertIndex: insertIndex) != nil else { return }
        refresh()
        focusVisibleContent()
    }

    func openInSplitView(_ url: String, side: SplitDropSide = .right) {
        commandBar = nil
        guard !url.isEmpty else { return }
        if MBEngine.isExtensionsPage(url) {
            showExtensions(url: url)
            return
        }
        guard let anchor = visibleTabID, canAddSplitPane else {
            _ = core.openTab(spaceId: activeSpace.id, url: url, activate: true)
            refresh()
            focusVisibleContent()
            return
        }
        let insertIndex: UInt32? = side == .left ? 0 : nil
        if core.openSplitTab(spaceId: activeSpace.id, anchorId: anchor, url: url, insertIndex: insertIndex) == nil {
            _ = core.openTab(spaceId: activeSpace.id, url: url, activate: true)
        }
        refresh()
        focusVisibleContent()
    }

    func unsplitTab(_ tabID: UInt64) {
        guard core.unsplitTab(spaceId: activeSpace.id, tabId: tabID) else { return }
        refresh()
        focusVisibleContent()
    }

    func swapSplitPane(_ tabID: UInt64, offset: Int = 1) {
        guard let split = activeSplit, split.tabs.count > 1,
              let index = split.tabs.firstIndex(of: tabID) else { return }
        let other = split.tabs[(index + offset + split.tabs.count) % split.tabs.count]
        guard core.swapSplitTabs(spaceId: activeSpace.id, first: tabID, second: other) else { return }
        refresh()
    }

    func setSplitRatios(_ ratios: [Float]) {
        guard let split = activeSplit else { return }
        core.setSplitRatios(splitId: split.id, ratios: ratios)
        refresh()
    }

    func warmSpaceTabs(_ space: SpaceInfo) {
        guard let active = space.activeTab else { return }
        let ids = space.splits.first { $0.tabs.contains(active) }?.tabs ?? [active]
        for id in ids { warmTab(id) }
    }

    func paneIDs(in snap: Snapshot) -> [UInt64] {
        if contentFullscreen, let full = splits.fullscreenTabID, views[full] != nil { return [full] }
        let space = snap.spaces.first { $0.id == snap.activeSpace } ?? snap.spaces[0]
        guard let id = space.activeTab else { return [] }
        if let split = space.splits.first(where: { $0.tabs.contains(id) }) { return split.tabs }
        return [id]
    }

    func ensureVisibleViews(in snap: Snapshot) {
        for id in paneIDs(in: snap) {
            if views[id] == nil, let tab = core.tab(id: id) {
                if let holder = Self.holder(of: id) {
                    if isFront || !holder.isShowing(id) { adopt(id, from: holder) }
                } else {
                    createView(for: tab, foreground: true, notify: false)
                }
            }
            if core.thaw(id: id) { views[id]?.setFrozen(false) }
        }
    }

    func syncSplitViews(switchedSpace: Bool) -> Bool {
        let panes = visiblePaneIDs
        for id in panes {
            if views[id] == nil, let tab = core.tab(id: id) {
                if let holder = Self.holder(of: id) {
                    if isFront || !holder.isShowing(id) { adopt(id, from: holder) }
                } else {
                    createView(for: tab, foreground: true)
                }
            }
            if core.thaw(id: id) { views[id]?.setFrozen(false) }
        }
        let backgroundPanes: Set<UInt64> = isFront || window?.isVisible != true
            ? []
            : Set(panes.filter { views[$0] != nil })
        splits.keepAwakePanes(backgroundPanes)
        let descriptors: [SplitPaneDescriptor] = panes.compactMap { id in
            guard !isInLittleWindow(id), let tab = core.tab(id: id), let view = views[id],
                  view.superview === webContainer else { return nil }
            let pinned = tab.pinnedUrl != nil || isFavorite(id, in: activeSpace)
            return SplitPaneDescriptor(tab: tab, view: view, focused: id == visibleTabID, pinned: pinned)
        }
        let ratios = activeSplit?.ratios.map(CGFloat.init) ?? []
        webContainer.showPanes(descriptors, ratios: ratios, store: self, crossfade: switchedSpace)
        return visibleTabID.map { views[$0] == nil && Self.holder(of: $0) != nil } ?? false
    }

    func updatePageDrop(for tabID: UInt64, at point: NSPoint) -> PageDropTarget? {
        guard core.tab(id: tabID) != nil, let page = pageFrameOnScreen, page.contains(point),
              sidebarFrameOnScreen?.contains(point) != true else {
            splits.pageDrop = nil
            return nil
        }
        let next: PageDropTarget
        if canSplitWithActive(tabID), page.width > 0 {
            let fraction = (point.x - page.minX) / page.width
            if fraction < 0.32 {
                next = .split(tabID: tabID, side: .left)
            } else if fraction > 0.68 {
                next = .split(tabID: tabID, side: .right)
            } else {
                next = .littleWindow(tabID)
            }
        } else {
            next = .littleWindow(tabID)
        }
        splits.pageDrop = next
        return next
    }

    func finishPageDrop(tabID: UInt64, accepted: Bool, at point: NSPoint) {
        let drop = splits.pageDrop
        splits.pageDrop = nil
        guard !accepted, let drop, core.tab(id: tabID) != nil else { return }
        switch drop {
        case .littleWindow:
            openInLittleWindow(tabID, near: point)
        case .split(_, let side):
            splitTab(tabID, side: side)
        }
    }

    nonisolated func webView(_ view: MBWebView, requestsSplitTabWithURL url: String) {
        MainActor.assumeIsolated {
            guard canOpenTab(url, from: view) else { return }
            let spaceID = space(owning: view.tabID)?.id ?? activeSpace.id
            if isInLittleWindow(view.tabID) { putBackLittleWindow(view.tabID) }
            if spaceID != activeSpace.id || view.tabID != visibleTabID {
                select(view.tabID, in: spaceID)
            }
            openInSplitView(url, side: .right)
        }
    }
}
