import AppKit
import Darwin

@MainActor
final class LaunchQueue {
    var launched = false
    var pending: [String]

    init(pending: [String]) {
        self.pending = pending
    }
}

enum HandoffOutcome {
    case notNeeded
    case startedEngine([URL])
    case fallbackStart([URL])
}

enum LaunchHandoff {
    static func runningInstance(in dataDirectory: URL) -> NSRunningApplication? {
        let lockPath = dataDirectory.appendingPathComponent("engine/SingletonLock").path
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lockPath),
              let dash = target.lastIndex(of: "-"),
              let pid = pid_t(target[target.index(after: dash)...]),
              pid > 0,
              pid != getpid()
        else { return nil }
        let host = String(target[..<dash])
        if let local = localHostName(), !host.isEmpty, host != local { return nil }
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { return nil }
        let sameBundle = running.bundleIdentifier != nil && running.bundleIdentifier == Bundle.main.bundleIdentifier
        let sameName = running.executableURL?.lastPathComponent == Bundle.main.executableURL?.lastPathComponent
        return sameBundle || sameName ? running : nil
    }

    static func resolveArguments(
        _ arguments: [String],
        cwd: String = FileManager.default.currentDirectoryPath
    ) -> [URL] {
        arguments.dropFirst().compactMap { resolveArgument($0, cwd: cwd) }
    }

    @MainActor
    static func handOff(
        to running: NSRunningApplication,
        app: NSApplication,
        dataDirectory: URL,
        arguments: [String]
    ) -> HandoffOutcome {
        let cliURLs = resolveArguments(arguments)
        let eventURLs = collectAppleEventURLs(app: app)
        var allURLs = cliURLs
        for url in eventURLs where !allURLs.contains(url) {
            allURLs.append(url)
        }
        if let targetBundle = running.bundleURL, targetBundle != Bundle.main.bundleURL,
           forwardViaWorkspace(allURLs, to: targetBundle) {
            exit(0)
        }
        if running.isTerminated {
            app.setActivationPolicy(.regular)
            return .fallbackStart(allURLs)
        }
        let engineRoot = dataDirectory.appendingPathComponent("engine", isDirectory: true).path
        let forwarded = arguments + eventURLs.map(\.absoluteString)
        let result = MBEngine.start(
            withArguments: forwarded,
            rootCachePath: engineRoot,
            strictSiteIsolation: true,
            isolatedOrigins: []
        )
        switch result {
        case .handedOff:
            exit(0)
        case .started:
            app.setActivationPolicy(.regular)
            return .startedEngine(allURLs)
        case .failed:
            fatalError("Failed to start the browser engine")
        @unknown default:
            fatalError("Failed to start the browser engine")
        }
    }

    private static func localHostName() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return nil }
        buffer[buffer.count - 1] = 0
        return String(cString: buffer)
    }

    private static func resolveArgument(_ arg: String, cwd: String) -> URL? {
        guard !arg.isEmpty, !arg.hasPrefix("-") else { return nil }
        if let schemeEnd = arg.range(of: "://"), !arg[..<schemeEnd.lowerBound].contains("/") {
            return URL(string: arg)
        }
        if ["about:", "data:", "view-source:"].contains(where: { arg.hasPrefix($0) }) {
            return URL(string: arg)
        }
        let expanded = (arg as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : URL(fileURLWithPath: cwd).appendingPathComponent(expanded).path
        let explicitPath = ["/", "./", "../", "~/"].contains { arg.hasPrefix($0) }
        guard explicitPath || FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    @MainActor
    private static func collectAppleEventURLs(app: NSApplication) -> [URL] {
        let delegate = HandoffDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
        app.delegate = nil
        return delegate.urls
    }

    @MainActor
    private static func forwardViaWorkspace(_ urls: [URL], to appURL: URL) -> Bool {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        var finished = false
        var succeeded = false
        let complete: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, error in
            let ok = error == nil
            DispatchQueue.main.async {
                succeeded = ok
                finished = true
            }
        }
        if urls.isEmpty {
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: complete)
        } else {
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config, completionHandler: complete)
        }
        let deadline = Date().addingTimeInterval(5)
        while !finished, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return finished && succeeded
    }
}

@MainActor
private final class HandoffDelegate: NSObject, NSApplicationDelegate {
    var urls: [URL] = []
    private var stopWork: DispatchWorkItem?

    func application(_ application: NSApplication, open urls: [URL]) {
        self.urls.append(contentsOf: urls)
        scheduleStop(after: 0.02)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if stopWork == nil { scheduleStop(after: 0.1) }
    }

    private func scheduleStop(after delay: TimeInterval) {
        stopWork?.cancel()
        let work = DispatchWorkItem {
            NSApp.stop(nil)
            if let wake = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 0,
                data1: 0,
                data2: 0
            ) {
                NSApp.postEvent(wake, atStart: true)
            }
        }
        stopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

extension AppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        openSystemURLs(urls.map(\.absoluteString))
    }

    func openSystemURLs(_ urls: [String]) {
        guard launchQueue.launched else {
            launchQueue.pending.append(contentsOf: urls)
            return
        }
        for url in urls { store.openFromSystem(url) }
        show(store.window ?? primary.window, activate: true)
    }

    func finishLaunchQueue() {
        store.refresh()
        launchQueue.launched = true
        MBEngine.setRelaunchHandler { [weak self] urls in
            MainActor.assumeIsolated { self?.openSystemURLs(urls) }
        }
        guard !launchQueue.pending.isEmpty else { return }
        let queued = launchQueue.pending
        launchQueue.pending.removeAll()
        for url in queued { store.openFromSystem(url) }
    }

    func launchIfNeeded() {
        guard !launchQueue.launched else { return }
        applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    }
}
