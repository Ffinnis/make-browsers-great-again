import AppKit
import UniformTypeIdentifiers

extension BrowserStore {
    var downloads: DownloadCenter { isPrivate ? .privateDownloads : .regular }
}

@MainActor
final class DownloadCenter {
    static let regular = DownloadCenter(isPrivate: false)
    static let privateDownloads = DownloadCenter(isPrivate: true)

    enum Event { case changed, started, finished }

    private struct Observer {
        weak var owner: AnyObject?
        let handle: @MainActor (Event) -> Void
    }

    private let isPrivate: Bool
    private var core: BrowserCore?
    private var coreIDs: [UInt32: UInt64] = [:]
    private var engineIDs: [UInt64: UInt32] = [:]
    private(set) var items: [Download] = []
    private(set) var speeds: [UInt64: Int64] = [:]
    private var observers: [Observer] = []
    private var notifyTimer: Timer?
    private var persistTimer: Timer?

    private init(isPrivate: Bool) { self.isPrivate = isPrivate }

    static func start(core: BrowserCore) {
        for center in [regular, privateDownloads] {
            center.core = core
            center.refresh()
        }
        MBEngine.setDownloadHandler { download in
            MainActor.assumeIsolated {
                (download.ephemeral ? privateDownloads : regular).receive(download)
            }
        }
    }

    func observe(_ owner: AnyObject, _ handle: @escaping @MainActor (Event) -> Void) {
        observers.append(Observer(owner: owner, handle: handle))
    }

    var active: [Download] { items.filter { $0.state == .running || $0.state == .paused } }

    var progress: Double? {
        let known = active.filter { $0.total > 0 }
        guard !known.isEmpty else { return nil }
        let total = known.reduce(0) { $0 + $1.total }
        let received = known.reduce(0) { $0 + min($1.received, $1.total) }
        return Double(received) / Double(total)
    }

    func cancel(_ id: UInt64) {
        if let engine = engineIDs[id] { MBEngine.cancelDownload(engine) }
    }

    func pause(_ id: UInt64) {
        if let engine = engineIDs[id] { MBEngine.pauseDownload(engine) }
    }

    func resume(_ id: UInt64) {
        if let engine = engineIDs[id] { MBEngine.resumeDownload(engine) }
    }

    func remove(_ id: UInt64) {
        core?.removeDownload(id: id)
        reload(.changed)
    }

    func clear() {
        core?.clearDownloads(ephemeral: isPrivate)
        reload(.changed)
    }

    private func receive(_ download: MBDownload) {
        guard let core else { return }
        let state = Self.state(download.state)
        let started = coreIDs[download.identifier] == nil
        let id = coreIDs[download.identifier]
            ?? core.startDownload(url: download.url, path: download.path, ephemeral: download.ephemeral)
        coreIDs[download.identifier] = id
        engineIDs[id] = download.identifier
        speeds[id] = download.speed
        let before = items.first { $0.id == id }?.state
        core.updateDownload(id: id, path: download.path, received: UInt64(max(download.received, 0)),
                            total: UInt64(max(download.total, 0)), state: state)
        if state != .running, state != .paused {
            coreIDs[download.identifier] = nil
            engineIDs[id] = nil
            speeds[id] = nil
        }
        if !started, before == nil { return }
        if started || state == .done {
            reload(state == .done ? .finished : .started)
            if let store = BrowserStore.front, store.isPrivate == isPrivate, store.layout != .full,
               let item = items.first(where: { $0.id == id }) {
                let action = state == .done ? "Downloaded" : "Downloading"
                store.showToast(Toast(message: "\(action) “\(item.name)”", symbol: "arrow.down.circle"), duration: 2.5)
            }
        } else if before != state {
            reload(.changed)
        } else {
            scheduleNotify()
        }
    }

    private func reload(_ event: Event) {
        refresh(event)
        if !isPrivate { schedulePersist() }
    }

    func refresh(_ event: Event = .changed) {
        guard let core else { return }
        notifyTimer?.invalidate()
        notifyTimer = nil
        items = core.downloads(ephemeral: isPrivate)
        notify(event)
    }

    private func scheduleNotify() {
        guard notifyTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        notifyTimer = timer
    }

    private func schedulePersist() {
        guard persistTimer?.isValid != true else { return }
        let timer = Timer(timeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.core?.persist() }
        }
        RunLoop.main.add(timer, forMode: .common)
        persistTimer = timer
    }

    private func notify(_ event: Event) {
        observers.removeAll { $0.owner == nil }
        for observer in observers where observer.owner != nil {
            observer.handle(event)
        }
    }

    private static func state(_ state: MBDownloadState) -> DownloadState {
        switch state {
        case .running: .running
        case .paused: .paused
        case .done: .done
        case .failed: .failed
        case .canceled: .canceled
        @unknown default: .failed
        }
    }
}

extension Download {
    var fileURL: URL? { path.isEmpty ? nil : URL(fileURLWithPath: path) }

    var name: String {
        if let fileURL { return fileURL.lastPathComponent }
        let last = URL(string: url)?.lastPathComponent ?? ""
        return last.isEmpty || last == "/" ? "Download" : last
    }

    var host: String {
        let host = URL(string: url)?.host ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var fileExists: Bool {
        guard let fileURL else { return false }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    var icon: NSImage {
        if state == .done, fileExists, let fileURL { return NSWorkspace.shared.icon(forFile: fileURL.path) }
        let ext = (name as NSString).pathExtension
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
    }
}

final class DownloadsButton: HoverView {
    private let center: DownloadCenter
    private let imageView = NSImageView()
    private let fill = FillLayer()
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private var popover: NSPopover?
    private var showingProgress = false

    init(center: DownloadCenter) {
        self.center = center
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 24))
        toolTip = "Downloads"
        fill.cornerRadius = 6
        layer?.addSublayer(fill)
        imageView.imageScaling = .scaleNone
        imageView.contentTintColor = .labelColor
        addSubview(imageView)
        for shape in [track, ring] {
            shape.fillColor = nil
            shape.lineWidth = 1.6
            shape.lineCap = .round
            shape.isHidden = true
            layer?.addSublayer(shape)
        }
        alphaValue = 0.8
        center.observe(self) { [weak self] event in self?.handle(event) }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func handle(_ event: DownloadCenter.Event) {
        update()
        if event != .changed { bounce() }
    }

    private func update() {
        let busy = !center.active.isEmpty
        if busy != showingProgress || imageView.image == nil {
            showingProgress = busy
            imageView.image = .symbol(busy ? "arrow.down" : "arrow.down.circle", size: busy ? 9 : 13,
                                      weight: busy ? .bold : .medium)
            track.isHidden = !busy
            ring.isHidden = !busy
            needsLayout = true
        }
        guard busy else {
            ring.removeAnimation(forKey: "spin")
            return
        }
        if let progress = center.progress {
            ring.removeAnimation(forKey: "spin")
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.25)
            ring.strokeEnd = max(0.03, progress)
            CATransaction.commit()
        } else {
            ring.strokeEnd = 0.25
            if ring.animation(forKey: "spin") == nil, !Motion.reduced {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = -2 * Double.pi
                spin.duration = 1
                spin.repeatCount = .infinity
                ring.add(spin, forKey: "spin")
            }
        }
    }

    private func bounce() {
        guard window != nil, !Motion.reduced, let layer else { return }
        let bounce = CAKeyframeAnimation(keyPath: "transform.scale")
        bounce.values = [1, 1.25, 0.92, 1]
        bounce.keyTimes = [0, 0.35, 0.7, 1]
        bounce.duration = 0.4
        layer.add(bounce, forKey: "bounce")
    }

    override func layout() {
        super.layout()
        fill.frame = bounds
        imageView.frame = bounds
        let size: CGFloat = 15
        let rect = NSRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: size / 2, startAngle: -.pi / 2,
                    endAngle: 1.5 * .pi, clockwise: false)
        Motion.instantly {
            for shape in [track, ring] {
                shape.frame = rect
                shape.path = path
            }
        }
    }

    override func updateLayer() {
        fill.paint(fill: hovering || popover != nil ? Theme.hoverFill : nil, in: effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            track.strokeColor = NSColor.labelColor.withAlphaComponent(0.2).cgColor
            ring.strokeColor = NSColor.controlAccentColor.cgColor
        }
    }

    private static let debugOpen = ProcessInfo.processInfo.environment["MBGA_DEBUG_DOWNLOADS"].flatMap(Double.init)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let delay = Self.debugOpen, window != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            if let self, popover == nil, window != nil { toggle() }
        }
    }

    override func mouseDown(with event: NSEvent) {
        alphaValue = 0.55
    }

    override func mouseUp(with event: NSEvent) {
        alphaValue = 0.8
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }

    static func toggle(in store: BrowserStore) {
        guard let window = store.window else { return }
        if let button = window.contentView?.firstSubview(of: Self.self), !button.isHiddenOrHasHiddenAncestor,
           button.visibleRect.width > 0 {
            button.toggle()
            return
        }
        guard let content = window.contentView else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !Motion.reduced
        popover.contentViewController = DownloadsViewController(center: store.downloads) { [weak popover] in popover?.close() }
        let anchor = NSRect(x: content.bounds.maxX - 60, y: content.isFlipped ? 8 : content.bounds.maxY - 8,
                            width: 1, height: 1)
        popover.show(relativeTo: anchor, of: content, preferredEdge: content.isFlipped ? .maxY : .minY)
    }

    private func toggle() {
        if let popover {
            popover.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !Motion.reduced
        popover.contentViewController = DownloadsViewController(center: center) { [weak popover] in popover?.close() }
        self.popover = popover
        needsDisplay = true
        popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: popover,
                                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let token { NotificationCenter.default.removeObserver(token) }
                self?.popover = nil
                self?.needsDisplay = true
            }
        }
    }
}
