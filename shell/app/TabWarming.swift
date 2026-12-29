import AppKit

@MainActor
protocol HoverAware: AnyObject {
    func setHovering(_ hovering: Bool)
}

@MainActor
final class TabWarmer {
    private unowned let store: BrowserStore
    private var spareView: (view: MBWebView, profile: String)?
    private var spareTimer: Timer?
    private var preconnectTimer: Timer?
    private var hoverWarmTimer: Timer?
    private var hoveredTabID: UInt64?
    private var mouseMonitor: Any?

    private static let all = NSMapTable<BrowserStore, TabWarmer>.weakToStrongObjects()

    static func of(_ store: BrowserStore) -> TabWarmer {
        if let warmer = all.object(forKey: store) { return warmer }
        let warmer = TabWarmer(store: store)
        all.setObject(warmer, forKey: store)
        return warmer
    }

    private init(store: BrowserStore) {
        self.store = store
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouseDown(event) }
            return event
        }
    }

    func tearDown() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        cancelPreconnect()
        cancelHoverWarm()
        discardSpare()
    }

    func commandBarChanged(_ mode: CommandBarMode?) {
        if mode == .newTab || mode == .newSplit {
            warmSpare()
        } else if mode == nil {
            cancelPreconnect()
            if spareView != nil { scheduleSpareCleanup() }
        }
    }

    func warmSpare() {
        guard store.privateSpace == nil, !MBEngine.isQuitting else { return }
        spareTimer?.invalidate()
        spareTimer = nil
        let profile = store.core.profileDir(profileId: store.activeSpace.profileId)
        if let existing = spareView {
            if existing.profile == profile, !existing.view.isClosing { return }
            discardSpare()
        }
        let view = MBWebView(url: "about:blank", profilePath: profile, tabID: 0)
        view.isHidden = true
        spareView = (view, profile)
    }

    func takeSpare(forProfile profile: String) -> MBWebView? {
        guard let spare = spareView, spare.profile == profile, !spare.view.isClosing else { return nil }
        spareView = nil
        spareTimer?.invalidate()
        spareTimer = nil
        return spare.view
    }

    func discardSpare() {
        spareTimer?.invalidate()
        spareTimer = nil
        guard let spare = spareView else { return }
        spareView = nil
        spare.view.delegate = nil
        spare.view.removeFromSuperview()
        spare.view.close()
    }

    func preconnectTop(_ item: CommandBarView.Item?) {
        cancelPreconnect()
        let target: String? = switch item {
        case .go(let url): url
        case .page(let page) where page.sitePrefix: page.url
        default: nil
        }
        guard let target else { return }
        let timer = Timer(timeInterval: 0.08, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.commandBar != nil else { return }
                self.preconnect(target)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        preconnectTimer = timer
    }

    func cancelPreconnect() {
        preconnectTimer?.invalidate()
        preconnectTimer = nil
    }

    func preconnect(_ url: String) {
        guard !url.isEmpty else { return }
        if let spare = spareView, !spare.view.isClosing {
            spare.view.preconnectURL(url)
        } else {
            store.visibleView?.preconnectURL(url)
        }
    }

    func hoverTab(_ tabID: UInt64?, hovering: Bool) {
        cancelHoverWarm()
        guard hovering, let tabID, BrowserStore.holder(of: tabID) == nil else { return }
        hoveredTabID = tabID
        let timer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hoveredTabID == tabID, BrowserStore.holder(of: tabID) == nil else { return }
                self.store.warmTab(tabID)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverWarmTimer = timer
    }

    private func cancelHoverWarm() {
        hoverWarmTimer?.invalidate()
        hoverWarmTimer = nil
        hoveredTabID = nil
    }

    private func scheduleSpareCleanup() {
        spareTimer?.invalidate()
        let timer = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.commandBar == nil else { return }
                self.discardSpare()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        spareTimer = timer
    }

    private func handleMouseDown(_ event: NSEvent) {
        guard let window = store.window, event.window === window,
              store.commandBar == nil,
              var node = window.contentView?.hitTest(event.locationInWindow) else { return }
        while true {
            if let row = node as? SidebarRowView {
                if let tabID = row.sleepingTabID, BrowserStore.holder(of: tabID) == nil {
                    store.warmTab(tabID)
                }
                return
            }
            guard let parent = node.superview else { return }
            node = parent
        }
    }
}

extension BrowserStore {
    var warmer: TabWarmer { TabWarmer.of(self) }

    func makeOrAdoptView(for tab: TabInfo, foreground: Bool, notify: Bool) {
        guard Self.holder(of: tab.id) == nil, let profile = core.profileOfTab(tabId: tab.id) else { return }
        let url = tab.url.isEmpty ? "about:blank" : tab.url
        let profilePath = core.profileDir(profileId: profile)
        let view: MBWebView
        if let spare = warmer.takeSpare(forProfile: profilePath) {
            view = spare
            view.tabID = tab.id
            configure(view, for: tab)
            if foreground { view.isHidden = false }
            if url != "about:blank" { view.navigateFromSpare(toURL: url) }
        } else {
            view = MBWebView(url: url, profilePath: profilePath, tabID: tab.id)
            configure(view, for: tab)
        }
        core.viewCreated(id: tab.id)
        core.setLive(id: tab.id, live: true)
        if notify { setNeedsRefresh() }
    }

    private func configure(_ view: MBWebView, for tab: TabInfo) {
        view.delegate = self
        view.audioMuted = tab.muted
        view.picksForInspector = !DeveloperSettings.usesChromeDevTools
        applySavedDevState(to: view, tabID: tab.id)
        views[tab.id] = view
        webContainer.add(view)
    }
}

extension CommandBarView {
    static func displayAddress(_ url: String) -> String {
        var s = url
        for prefix in ["https://", "http://", "www."] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        return s.hasSuffix("/") ? String(s.dropLast()) : s
    }
}
