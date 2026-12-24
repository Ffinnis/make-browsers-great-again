import AppKit

@MainActor
final class PiPWindow: NSObject, NSWindowDelegate, MBWebViewDelegate {
    private static var open: Set<PiPWindow> = []
    private static let originXKey = "pipWindowOriginX"
    private static let originYKey = "pipWindowOriginY"
    private static let defaultSize = NSSize(width: 420, height: 260)
    private static let minContentSize = NSSize(width: 240, height: 150)

    let openerTabID: UInt64
    let window: NSPanel
    private let view: MBWebView
    private weak var opener: MBWebView?
    private weak var store: BrowserStore?
    private let content: PiPWindowView
    private let onClose: () -> Void
    private var closing = false
    private var returningToTab = false

    init(
        view: MBWebView,
        opener: MBWebView,
        store: BrowserStore,
        color: RGB,
        size: NSSize,
        onClose: @escaping () -> Void
    ) {
        openerTabID = opener.tabID
        self.view = view
        self.opener = opener
        self.store = store
        self.onClose = onClose

        let screen = opener.window?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxWidth = max(area.width * 0.75, Self.minContentSize.width)
        let maxHeight = max(area.height * 0.75, Self.minContentSize.height)
        let page = NSSize(
            width: min(max(size.width > 0 ? size.width : Self.defaultSize.width, Self.minContentSize.width), maxWidth),
            height: min(max(size.height > 0 ? size.height : Self.defaultSize.height, Self.minContentSize.height), maxHeight)
        )
        let frame = PiPWindowView.frame(around: page)
        let panel = PiPPanel(
            contentRect: NSRect(origin: .zero, size: frame),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = PiPWindowView.frame(around: Self.minContentSize)
        panel.maxSize = PiPWindowView.frame(around: NSSize(width: maxWidth, height: maxHeight))
        panel.acceptsMouseMovedEvents = true
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(type)?.isHidden = true
        }
        window = panel
        content = PiPWindowView(color: color)
        super.init()
        window.delegate = self
        window.contentView = content
        content.backToTab = { [weak self] in self?.backToTab() }
        content.closeWindow = { [weak self] in self?.fadeOutAndClose() }
        content.host(view, cornerRadius: max(window.systemCornerRadius - 4, 6))
        if let tab = store.core.tab(id: opener.tabID) {
            content.setTitle(tab.displayTitle)
            content.setIcon(FaviconCache.shared.image(for: tab))
        }
        view.delegate = self
        place(on: screen)
        Self.open.insert(self)
    }

    func show() {
        opener?.setDocumentPictureInPictureActive(true)
        guard !Motion.reduced else {
            window.orderFrontRegardless()
            return
        }
        let frame = window.frame
        window.setFrame(frame.insetBy(dx: frame.width * 0.05, dy: frame.height * 0.05), display: false)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(frame, display: true)
            window.animator().alphaValue = 1
        }
    }

    func dismiss() {
        fadeOutAndClose()
    }

    private func backToTab() {
        guard !closing else { return }
        returningToTab = true
        fadeOutAndClose()
    }

    private func fadeOutAndClose() {
        guard !closing else { return }
        closing = true
        guard !Motion.reduced, window.isVisible else {
            window.close()
            return
        }
        let frame = window.frame
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.foldIn.duration
            context.timingFunction = Motion.foldIn.timing
            window.animator().setFrame(frame.insetBy(dx: frame.width * 0.04, dy: frame.height * 0.04), display: true)
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.window.close() }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        fadeOutAndClose()
        return false
    }

    func windowDidMove(_ notification: Notification) {
        guard !closing, window.isVisible else { return }
        let origin = window.frame.origin
        UserDefaults.standard.set(Double(origin.x), forKey: Self.originXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: Self.originYKey)
    }

    func windowWillClose(_ notification: Notification) {
        closing = true
        Self.open.remove(self)
        opener?.setDocumentPictureInPictureActive(false)
        if !view.isClosing { view.close() }
        let focusTab = returningToTab
        let tabID = openerTabID
        let store = store
        onClose()
        if focusTab {
            store?.returnFromPictureInPicture(tabID)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        view.focusContent()
    }

    private func place(on screen: NSScreen?) {
        let size = window.frame.size
        guard let screen = screen ?? NSScreen.main else {
            window.center()
            return
        }
        let area = screen.visibleFrame
        let margin: CGFloat = 20
        let defaults = UserDefaults.standard
        let x: CGFloat
        let y: CGFloat
        if defaults.object(forKey: Self.originXKey) != nil, defaults.object(forKey: Self.originYKey) != nil {
            let savedX = CGFloat(defaults.double(forKey: Self.originXKey))
            let savedY = CGFloat(defaults.double(forKey: Self.originYKey))
            x = min(max(savedX, area.minX + margin), max(area.maxX - size.width - margin, area.minX))
            y = min(max(savedY, area.minY + margin), max(area.maxY - size.height - margin, area.minY))
        } else {
            x = max(area.maxX - size.width - margin, area.minX)
            y = area.minY + margin
        }
        window.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), display: false)
    }

    nonisolated func webViewDidClose(_ view: MBWebView) {
        MainActor.assumeIsolated {
            if window.isVisible {
                fadeOutAndClose()
            } else {
                Self.open.remove(self)
                opener?.setDocumentPictureInPictureActive(false)
                onClose()
            }
        }
    }

    nonisolated func webViewRendererDidTerminate(_ view: MBWebView) {
        MainActor.assumeIsolated { fadeOutAndClose() }
    }

    nonisolated func webView(_ view: MBWebView, didChangeTitle title: String) {
        MainActor.assumeIsolated {
            guard !title.isEmpty else { return }
            window.title = title
            content.setTitle(title)
        }
    }

    nonisolated func webView(_ view: MBWebView, didReceiveFavicon png: Data) {
        MainActor.assumeIsolated { content.setIcon(NSImage(data: png)) }
    }

    nonisolated func webView(_ view: MBWebView, requestsNewTabWithURL url: String, foreground: Bool) {
        MainActor.assumeIsolated {
            if let store, let opener {
                store.webView(opener, requestsNewTabWithURL: url, foreground: foreground)
            } else {
                store?.openFromSystem(url)
            }
        }
    }

    nonisolated func webView(_ view: MBWebView, hostsTab tab: MBWebView, url: String, foreground: Bool, newWindow: Bool) -> Bool {
        MainActor.assumeIsolated {
            guard !closing, let store else { return false }
            return store.webView(opener ?? view, hostsTab: tab, url: url, foreground: foreground, newWindow: newWindow)
        }
    }

    nonisolated func webView(_ view: MBWebView, hostsPopup popup: MBWebView, size: NSSize) -> Bool {
        MainActor.assumeIsolated {
            guard let store, let opener else { return false }
            return store.webView(opener, hostsPopup: popup, size: size)
        }
    }

    nonisolated func webView(_ view: MBWebView, didChangeURL url: String) {}
    nonisolated func webView(_ view: MBWebView, didChangeLoading loading: Bool, canGoBack: Bool, canGoForward: Bool) {}
    nonisolated func webView(_ view: MBWebView, didChangeBusy busy: Bool) {}
    nonisolated func webView(_ view: MBWebView, didChangeFullscreen fullscreen: Bool) {}
    nonisolated func webView(_ view: MBWebView, didChangeThemeColor color: String) {}
    nonisolated func webView(_ view: MBWebView, didChangeBlockedCount count: UInt) {}
    nonisolated func webView(_ view: MBWebView, didChangeConsoleErrors errors: UInt, warnings: UInt) {}
    nonisolated func webView(_ view: MBWebView, didFinishLoadWithStatus status: Int32, duration: TimeInterval) {}
    nonisolated func webView(_ view: MBWebView, opensExtensionsPage url: String, fromPage page: String) {}
    nonisolated func webViewDidStopPicking(_ view: MBWebView) {}
    nonisolated func webViewDidChangeDevTools(_ view: MBWebView) {}
    nonisolated func webView(_ view: MBWebView, didLogConsoleMessage message: String, level: Int, source: String, line: Int32) {}
    nonisolated func webView(_ view: MBWebView, didObserveNetworkEvent method: String, params: [AnyHashable: Any]) {}
    nonisolated func webView(_ view: MBWebView, didReceiveDevToolsEvent method: String, params: [AnyHashable: Any]) {}
    nonisolated func webView(_ view: MBWebView, didPickNode backendNodeId: Int) {}
    nonisolated func webView(_ view: MBWebView, inspectsElementAt point: NSPoint) {}
    nonisolated func webView(_ view: MBWebView, didReceiveFormMessage message: String, url: String, frame: String) {}
}

private final class PiPPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

private final class PiPWindowView: FlippedView {
    private static let barHeight: CGFloat = 28
    private static let inset: CGFloat = 4
    private let color: RGB
    private let backdrop = BackdropView()
    private let bar = PiPHeaderDragView()
    private let icon = NSImageView()
    private let title = Label.make(size: 11.5, weight: .medium)
    private let back = SymbolButton("pip.exit", size: 11)
    private let close = SymbolButton("xmark", size: 10)
    private let container = NSView()
    var backToTab: (() -> Void)?
    var closeWindow: (() -> Void)?

    static func frame(around page: NSSize) -> NSSize {
        NSSize(width: page.width + inset * 2, height: page.height + barHeight + inset)
    }

    init(color: RGB) {
        self.color = color
        super.init(frame: .zero)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.image = .symbol("pip.fill", size: 11, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 2.8
        icon.layer?.cornerCurve = .continuous
        icon.layer?.masksToBounds = true
        back.toolTip = "Back to Tab"
        close.toolTip = "Close Picture in Picture"
        back.action = { [weak self] in self?.backToTab?() }
        close.action = { [weak self] in self?.closeWindow?() }
        bar.onDoubleClick = { [weak self] in self?.backToTab?() }
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.layer?.cornerCurve = .continuous
        container.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(backdrop)
        addSubview(bar)
        for view in [icon, title, back, close] as [NSView] { bar.addSubview(view) }
        addSubview(container)
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func host(_ view: NSView, cornerRadius: CGFloat) {
        container.layer?.cornerRadius = cornerRadius
        layoutSubtreeIfNeeded()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }

    func setTitle(_ text: String) {
        title.stringValue = text
        needsLayout = true
    }

    func setIcon(_ image: NSImage?) {
        guard let image else { return }
        icon.image = image
        icon.contentTintColor = nil
    }

    private func updateTint() {
        let stops = Theme.gradient(for: color, dark: effectiveAppearance.isDark, active: true, style: TintStyle.saved)
        backdrop.setColors(stops.map(\.cgColor), curve: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTint()
    }

    override func layout() {
        super.layout()
        let inset = Self.inset
        backdrop.frame = bounds
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.barHeight)
        let midY = Self.barHeight / 2
        icon.frame = NSRect(x: 10, y: midY - 7, width: 14, height: 14)
        close.frame = NSRect(x: bounds.width - 28, y: midY - 10, width: 22, height: 20)
        back.frame = NSRect(x: close.frame.minX - 24, y: midY - 10, width: 22, height: 20)
        let titleX: CGFloat = 30
        title.frame = NSRect(x: titleX, y: midY - 7.5, width: max(back.frame.minX - titleX - 6, 0), height: 15)
        container.frame = NSRect(
            x: inset,
            y: Self.barHeight,
            width: max(bounds.width - inset * 2, 0),
            height: max(bounds.height - Self.barHeight - inset, 0)
        )
    }
}

private final class PiPHeaderDragView: FlippedView {
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            window?.performDrag(with: event)
        }
    }
}
