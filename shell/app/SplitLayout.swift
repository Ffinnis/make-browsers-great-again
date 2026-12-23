import AppKit

@MainActor
final class SplitStage {
    static let gap: CGFloat = 8
    static let headerHeight: CGFloat = 28
    static let minPaneWidth: CGFloat = 280

    private unowned let container: WebContainerView
    private weak var store: BrowserStore?
    private(set) var panes: [SplitPaneDescriptor] = []
    private var ratios: [CGFloat] = []
    private var cards: [SplitPaneCardView] = []
    private var dividers: [SplitDividerView] = []
    private(set) var paneFrames: [UInt64: NSRect] = [:]
    private(set) var focusedContentFrame: NSRect = .zero
    private var layoutWidth: CGFloat = 0
    private var draggingDivider: (index: Int, startX: CGFloat, startRatios: [CGFloat])?

    private static let all = NSMapTable<WebContainerView, SplitStage>.weakToStrongObjects()

    static func of(_ container: WebContainerView) -> SplitStage {
        if let stage = all.object(forKey: container) { return stage }
        let stage = SplitStage(container: container)
        all.setObject(stage, forKey: container)
        return stage
    }

    private init(container: WebContainerView) {
        self.container = container
    }

    var isSplit: Bool { panes.count > 1 }

    func show(_ descriptors: [SplitPaneDescriptor], ratios: [CGFloat], store: BrowserStore, crossfade: Bool) {
        self.store = store
        let previousViews = panes.map(\.view)
        let wasSplit = isSplit
        if descriptors.count != previousViews.count { draggingDivider = nil }
        panes = descriptors
        if draggingDivider == nil {
            self.ratios = Self.normalized(ratios, count: descriptors.count)
        }

        guard isSplit else {
            clearSplitChrome(previousViews: previousViews, keeping: descriptors.first?.view)
            let focused = descriptors.first?.view
            container.show(focused, crossfade: crossfade && !wasSplit)
            if wasSplit {
                container.placeCurrent()
                container.onPageAreaChange?()
            }
            return
        }

        let activeViews = Set(descriptors.map { ObjectIdentifier($0.view) })
        for view in previousViews where view.superview === container && !activeViews.contains(ObjectIdentifier(view)) {
            resetLayer(of: view)
            view.isHidden = true
        }
        container.syncSplitCurrent(focused: descriptors.first { $0.focused }?.view ?? descriptors.first?.view,
                                   keeping: Set(descriptors.map(\.view)))
        container.layer?.backgroundColor = NSColor.clear.cgColor
        syncChromeViews()
        for (i, pane) in descriptors.enumerated() {
            pane.view.layer?.removeAnimation(forKey: "opacity")
            pane.view.alphaValue = 1
            pane.view.layer?.zPosition = 0
            pane.view.isHidden = false
            cards[i].configure(pane, store: store)
        }
        if !wasSplit { container.onPageAreaChange?() }
        container.placeCurrent()
    }

    func layout(in area: NSRect, held: NSRect) -> NSRect {
        guard isSplit else { return area }
        let count = panes.count
        layoutWidth = area.width
        let totalGap = Self.gap * CGFloat(count - 1)
        let usable = max(area.width - totalGap, CGFloat(count))
        let widths = Self.widths(for: usable, ratios: Self.normalized(ratios, count: count))
        let radius = container.paneCornerRadius
        paneFrames = [:]
        focusedContentFrame = area

        var x = area.minX
        for i in 0..<count {
            let pane = panes[i]
            let width = i == count - 1 ? max(area.maxX - x, 1) : widths[i]
            let cardFrame = NSRect(x: x.rounded(), y: area.minY, width: width.rounded(), height: area.height)
            paneFrames[pane.tab.id] = cardFrame
            let card = cards[i]
            card.cornerRadius = radius
            card.frame = cardFrame
            card.layer?.zPosition = -1

            let borderInset: CGFloat = pane.focused ? 1.5 : 0.5
            let content = NSRect(x: cardFrame.minX + borderInset, y: cardFrame.minY + Self.headerHeight,
                                 width: max(cardFrame.width - borderInset * 2, 0),
                                 height: max(cardFrame.height - Self.headerHeight - borderInset, 0))
            let viewHeight = max(held.height - Self.headerHeight - borderInset, content.height)
            let viewFrame = NSRect(x: content.minX, y: content.minY, width: content.width, height: viewHeight)
            if pane.view.frame != viewFrame { pane.view.frame = viewFrame }
            applyPaneMask(pane.view, radius: max(radius - borderInset, 0))
            if pane.focused { focusedContentFrame = content }

            if i < dividers.count {
                let divider = dividers[i]
                divider.frame = NSRect(x: cardFrame.maxX, y: area.minY, width: Self.gap, height: area.height)
                divider.layer?.zPosition = 3
            }
            x += width + Self.gap
        }
        return focusedContentFrame
    }

    func paneID(at point: NSPoint) -> UInt64? {
        paneFrames.first { $0.value.contains(point) }?.key
    }

    func containsView(_ view: MBWebView) -> Bool {
        panes.contains { $0.view === view }
    }

    private func clearSplitChrome(previousViews: [MBWebView], keeping: MBWebView?) {
        draggingDivider = nil
        paneFrames = [:]
        for view in previousViews where view.superview === container {
            resetLayer(of: view)
            if view !== keeping { view.isHidden = true }
        }
        for card in cards { card.removeFromSuperview() }
        cards = []
        for divider in dividers { divider.removeFromSuperview() }
        dividers = []
        container.layer?.backgroundColor = NSColor.white.cgColor
    }

    private func syncChromeViews() {
        while cards.count > panes.count { cards.removeLast().removeFromSuperview() }
        while cards.count < panes.count {
            let card = SplitPaneCardView()
            cards.append(card)
            container.addSubview(card, positioned: .below, relativeTo: nil)
        }
        let neededDividers = max(panes.count - 1, 0)
        while dividers.count > neededDividers { dividers.removeLast().removeFromSuperview() }
        while dividers.count < neededDividers {
            let index = dividers.count
            let divider = SplitDividerView(
                onBegin: { [weak self] x in self?.beginDrag(index: index, x: x) },
                onDrag: { [weak self] x in self?.updateDrag(x: x) },
                onEnd: { [weak self] in self?.endDrag() },
                onReset: { [weak self] in self?.resetRatios() }
            )
            dividers.append(divider)
            container.addSubview(divider)
        }
    }

    private func beginDrag(index: Int, x: CGFloat) {
        draggingDivider = (index, x, Self.normalized(ratios, count: panes.count))
    }

    private func updateDrag(x: CGFloat) {
        guard let drag = draggingDivider else { return }
        let count = panes.count
        let totalGap = Self.gap * CGFloat(count - 1)
        let baseWidth = layoutWidth > 0 ? layoutWidth : container.bounds.width
        let usable = max(baseWidth - totalGap, 1)
        let minRatio = min(Self.minPaneWidth / usable, 0.45 / CGFloat(max(count - 1, 1)))
        let pairSum = drag.startRatios[drag.index] + drag.startRatios[drag.index + 1]
        let delta = (x - drag.startX) / usable
        let nextLeft = min(max(drag.startRatios[drag.index] + delta, minRatio), max(pairSum - minRatio, minRatio))
        var next = drag.startRatios
        next[drag.index] = nextLeft
        next[drag.index + 1] = max(pairSum - nextLeft, minRatio)
        ratios = Self.normalized(next, count: count)
        container.placeCurrent()
    }

    private func endDrag() {
        guard draggingDivider != nil else { return }
        draggingDivider = nil
        store?.setSplitRatios(ratios.map(Float.init))
    }

    private func resetRatios() {
        guard panes.count > 1 else { return }
        ratios = Self.normalized([], count: panes.count)
        store?.setSplitRatios(ratios.map(Float.init))
    }

    private func applyPaneMask(_ view: MBWebView, radius: CGFloat) {
        view.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer?.cornerRadius = radius
        view.layer?.cornerCurve = .continuous
        let bottomCorners: CACornerMask = view.layer?.isGeometryFlipped == true
            ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.layer?.maskedCorners = bottomCorners
        view.layer?.masksToBounds = radius > 0
        CATransaction.commit()
    }

    func resetLayer(of view: MBWebView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer?.cornerRadius = 0
        view.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        view.layer?.masksToBounds = false
        CATransaction.commit()
    }

    private static func normalized(_ raw: [CGFloat], count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let sum = raw.reduce(0, +)
        guard raw.count == count, sum > 0 else { return Array(repeating: 1 / CGFloat(count), count: count) }
        return raw.map { $0 / sum }
    }

    private static func widths(for usable: CGFloat, ratios: [CGFloat]) -> [CGFloat] {
        let floorWidth = min(minPaneWidth, usable / CGFloat(max(ratios.count, 1)))
        let raw = ratios.map { max($0 * usable, floorWidth) }
        let sum = raw.reduce(0, +)
        guard sum > 0 else { return ratios.map { $0 * usable } }
        return raw.map { $0 * usable / sum }
    }
}

private final class SplitPaneCardView: FlippedView {
    private let background = FillLayer()
    private let border = CALayer()
    private let header = SplitPaneHeaderView()
    private let divider = CALayer()
    private var focused = false

    var cornerRadius: CGFloat = 8 {
        didSet {
            if cornerRadius != oldValue {
                needsLayout = true
                needsDisplay = true
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(background)
        layer?.addSublayer(divider)
        layer?.addSublayer(border)
        background.cornerCurve = .continuous
        border.cornerCurve = .continuous
        border.backgroundColor = NSColor.clear.cgColor
        addSubview(header)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    func configure(_ pane: SplitPaneDescriptor, store: BrowserStore) {
        focused = pane.focused
        header.configure(pane, store: store)
        needsDisplay = true
        updateLayer()
    }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: SplitStage.headerHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.frame = bounds
        background.cornerRadius = cornerRadius
        border.frame = bounds
        border.cornerRadius = cornerRadius
        divider.frame = NSRect(x: 0, y: SplitStage.headerHeight - 0.5, width: bounds.width, height: 0.5)
        CATransaction.commit()
    }

    override func updateLayer() {
        let dark = effectiveAppearance.isDark
        let scale = window?.backingScaleFactor ?? 2
        let fill = dark ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.97, alpha: 1)
        let shadow = NSColor.black.withAlphaComponent(dark ? 0.3 : 0.08)
        background.paint(fill: fill, shadow: shadow, in: effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            divider.backgroundColor = Theme.faint(dark ? 0.1 : 0.08).cgColor
            border.borderWidth = focused ? 1.5 : 1 / scale
            border.borderColor = focused
                ? NSColor.controlAccentColor.withAlphaComponent(dark ? 0.7 : 0.6).cgColor
                : (dark ? NSColor.white.withAlphaComponent(0.1) : NSColor.black.withAlphaComponent(0.08)).cgColor
        }
    }
}

private final class SplitPaneHeaderView: FlippedView {
    private weak var store: BrowserStore?
    private var tabID: UInt64 = 0
    private let icon = NSImageView()
    private let title = Label.make(size: 11.5, weight: .medium)
    private let swap = SymbolButton("arrow.left.arrow.right", size: 10)
    private let unsplit = SymbolButton("arrow.up.left.and.arrow.down.right", size: 10)
    private let close = SymbolButton("xmark", size: 10)

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 2.8
        icon.layer?.cornerCurve = .continuous
        icon.layer?.masksToBounds = true
        swap.toolTip = "Swap Split Pane"
        unsplit.toolTip = "Separate from Split View"
        swap.action = { [weak self] in
            guard let self else { return }
            store?.swapSplitPane(tabID)
        }
        unsplit.action = { [weak self] in
            guard let self else { return }
            store?.unsplitTab(tabID)
        }
        close.action = { [weak self] in
            guard let self else { return }
            store?.closeAsking(tabID)
        }
        for view in [icon, title, swap, unsplit, close] as [NSView] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ pane: SplitPaneDescriptor, store: BrowserStore) {
        self.store = store
        tabID = pane.tab.id
        icon.image = FaviconCache.shared.image(for: pane.tab)
        let host = pane.tab.host
        title.stringValue = host.isEmpty ? pane.tab.displayTitle : host
        title.alphaValue = pane.focused ? 0.92 : 0.58
        icon.alphaValue = pane.focused ? 1 : 0.7
        close.setSymbol(pane.pinned ? "minus" : "xmark", size: 10)
        close.toolTip = pane.pinned ? "Unload Pane" : "Close Pane"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let midY = bounds.midY
        icon.frame = NSRect(x: 10, y: midY - 7, width: 14, height: 14)
        let buttonSize = NSSize(width: 22, height: 20)
        var trailing = bounds.width - 6
        for button in [close, unsplit, swap] {
            trailing -= buttonSize.width
            button.frame = NSRect(x: trailing, y: midY - buttonSize.height / 2,
                                  width: buttonSize.width, height: buttonSize.height)
            trailing -= 2
        }
        let textX: CGFloat = 30
        title.frame = NSRect(x: textX, y: midY - 7.5, width: max(trailing - textX - 4, 0), height: 15)
    }

    override func mouseDown(with event: NSEvent) {
        store?.focusPane(tabID)
        if event.clickCount == 2 {
            store?.commandBar = .editCurrent
        }
    }
}

private final class SplitDividerView: HoverView {
    private let pill = CALayer()
    private let onBegin: (CGFloat) -> Void
    private let onDrag: (CGFloat) -> Void
    private let onEnd: () -> Void
    private let onReset: () -> Void
    private var dragging = false

    init(
        onBegin: @escaping (CGFloat) -> Void,
        onDrag: @escaping (CGFloat) -> Void,
        onEnd: @escaping () -> Void,
        onReset: @escaping () -> Void
    ) {
        self.onBegin = onBegin
        self.onDrag = onDrag
        self.onEnd = onEnd
        self.onReset = onReset
        super.init(frame: .zero)
        pill.cornerRadius = 1.5
        pill.opacity = 0
        layer?.addSublayer(pill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.frame = NSRect(x: (bounds.width - 3) / 2, y: bounds.midY - 22, width: 3, height: 44)
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pill.backgroundColor = Theme.faint(dragging ? 0.5 : 0.3).cgColor
        }
        pill.opacity = (hovering || dragging) ? 1 : 0
    }

    override func hoverChanged() {
        needsDisplay = true
        updateLayer()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onReset()
            return
        }
        guard let superview else { return }
        dragging = true
        updateLayer()
        onBegin(superview.convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let superview else { return }
        onDrag(superview.convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        updateLayer()
        onEnd()
    }
}

extension WebContainerView {
    var splitStage: SplitStage { SplitStage.of(self) }
    var isSplit: Bool { splitStage.isSplit }

    func showPanes(_ descriptors: [SplitPaneDescriptor], ratios: [CGFloat], store: BrowserStore, crossfade: Bool) {
        splitStage.show(descriptors, ratios: ratios, store: store, crossfade: crossfade)
    }

    func syncSplitCurrent(focused: MBWebView?, keeping: Set<MBWebView>) {
        if let previous = current, previous.superview === self, !keeping.contains(previous) { previous.isHidden = true }
        current = focused?.superview === self ? focused : nil
    }

    func layoutSplitIfNeeded(in area: NSRect) -> Bool {
        guard splitStage.isSplit else { return false }
        let focused = splitStage.layout(in: area, held: held(area))
        if focused != pageArea {
            pageArea = focused
            onPageAreaChange?()
        }
        for view in outOfSight.allObjects where !splitStage.containsView(view) && !view.isHidden {
            placeOutOfSight(view)
        }
        return true
    }

    func splitPaneID(at point: NSPoint) -> UInt64? {
        splitStage.paneID(at: point)
    }

    func focusedCardRect(in cardBounds: NSRect) -> NSRect {
        guard isSplit, pageArea.width > 0 else { return cardBounds }
        return NSRect(x: pageArea.minX, y: cardBounds.height - pageArea.maxY, width: pageArea.width, height: pageArea.height)
    }

    func devToolbarRect(in cardBounds: NSRect) -> NSRect {
        let width = pageArea.width > 0 ? pageArea.width : cardBounds.width
        let x = pageArea.width > 0 ? pageArea.minX : 0
        return NSRect(x: x, y: cardBounds.height - pageArea.minY - DevToolbarView.height, width: width, height: DevToolbarView.height)
    }
}
