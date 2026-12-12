import AppKit

struct NavState: Equatable {
    var isLoading = false
    var progress = 0.0
    var canGoBack = false
    var canGoForward = false
    private var lastTermination: ContinuousClock.Instant?

    mutating func recordTermination() -> Bool {
        let now = ContinuousClock.now
        defer { lastTermination = now }
        return lastTermination.map { now - $0 < .seconds(15) } ?? false
    }
}

extension BrowserStore {
    func goBack() { visibleView.map(goBack) }
    func goForward() { visibleView.map(goForward) }
    func reloadOrStop() {
        if nav.isLoading { visibleView?.stopLoading() } else { visibleView?.reload() }
    }
    func reload() { visibleView?.reload() }
    func reloadIgnoringCache() { visibleView?.reloadIgnoringCache() }
    func zoomIn() { zoom { $0.zoomIn() } }
    func zoomOut() { zoom { $0.zoomOut() } }
    func resetZoom() { zoom { $0.resetZoom() } }

    private func zoom(_ change: (MBWebView) -> Void) {
        guard let view = visibleView else { return }
        change(view)
        showToast(Toast(message: "\(view.zoomPercentage)%", symbol: "magnifyingglass"), duration: 1.2)
    }

    func goBack(_ view: MBWebView) {
        if view.canGoBack { return view.goBack() }
        guard let current = core.tab(id: view.tabID)?.url,
              let url = core.popRestoredBack(id: view.tabID, current: current) else { return }
        view.replaceURL(url)
    }

    func goForward(_ view: MBWebView) {
        if view.canGoForward { return view.goForward() }
        if let url = core.popRestoredForward(id: view.tabID) { view.loadURL(url) }
    }

    func adjustedNav(_ tabID: UInt64, loading: Bool, back: Bool, forward: Bool) -> NavState {
        let restored = core.restoredNav(id: tabID)
        var state = navStates[tabID] ?? NavState()
        state.isLoading = loading
        if !loading { state.progress = 0 }
        state.canGoBack = back || restored.back
        state.canGoForward = forward || restored.forward
        return state
    }

    func rememberPage(_ view: MBWebView) {
        restoreScroll(view)
        recordNavigation(view)
    }

    private func recordNavigation(_ view: MBWebView) {
        var current = -1
        let urls = view.navigationEntries(&current).map(\.url)
        guard urls.indices.contains(current) else { return }
        core.recordNavigation(id: view.tabID, url: urls[current], back: Array(urls[..<current]),
                              forward: Array(urls[(current + 1)...]))
        webView(view, didChangeLoading: navStates[view.tabID]?.isLoading ?? false,
                canGoBack: view.canGoBack, canGoForward: view.canGoForward)
    }

    private func restoreScroll(_ view: MBWebView) {
        guard let y = core.takeRestoredScroll(id: view.tabID), y > 0 else { return }
        view.runScript("scrollTo(0, \(Int(y)))")
    }

    nonisolated func webView(_ view: MBWebView, didReportScroll scroll: Double, editing: Bool) {
        MainActor.assumeIsolated { core.setPageReport(id: view.tabID, scrollY: scroll, editing: editing) }
    }
}
