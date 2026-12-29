import AppKit

let dataDirectory = ProcessInfo.processInfo.environment["MBGA_DATA_DIR"]
    .map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("MBGA", isDirectory: true)

let handoff: HandoffOutcome = if let running = LaunchHandoff.runningInstance(in: dataDirectory) {
    MainActor.assumeIsolated {
        LaunchHandoff.handOff(
            to: running,
            app: MBApplication.shared,
            dataDirectory: dataDirectory,
            arguments: CommandLine.arguments
        )
    }
} else {
    .notNeeded
}

let ranAppLoop: Bool
let engineStarted: Bool
let initialURLs: [String]
switch handoff {
case .notNeeded:
    ranAppLoop = false
    engineStarted = false
    initialURLs = LaunchHandoff.resolveArguments(CommandLine.arguments).map(\.absoluteString)
case .fallbackStart(let urls):
    ranAppLoop = true
    engineStarted = false
    initialURLs = urls.map(\.absoluteString)
case .startedEngine(let urls):
    ranAppLoop = true
    engineStarted = true
    initialURLs = urls.map(\.absoluteString)
}

let hasBrowserDevTools = engineStarted ? false : MBEngine.claimDevToolsPipe()
let core = BrowserCore(dataDir: dataDirectory.path)
let initialSnapshot = core.snapshot()
let loadsExtensionHelper = hasBrowserDevTools && initialSnapshot.profiles.contains {
    !InstalledExtension.all(in: core.profileDir(profileId: $0.id)).isEmpty
}
let app = MBApplication.shared

if !engineStarted {
    MBEngine.setLoadsExtensionHelper(loadsExtensionHelper)
    switch MBEngine.start(
        withArguments: CommandLine.arguments,
        rootCachePath: core.engineRootDir(),
        strictSiteIsolation: initialSnapshot.strictSiteIsolation,
        isolatedOrigins: core.isolatedOrigins()
    ) {
    case .started: break
    case .handedOff: exit(0)
    case .failed: fatalError("Failed to start the browser engine")
    @unknown default: fatalError("Failed to start the browser engine")
    }
}

MBEngine.setConvertsVideo(initialSnapshot.convertVideo)
MainActor.assumeIsolated {
    PowerState.start()
    DownloadCenter.start(core: core)
}

let appDelegate = MainActor.assumeIsolated { AppDelegate(core: core, initialURLs: initialURLs) }
app.delegate = appDelegate
if ranAppLoop {
    MainActor.assumeIsolated { appDelegate.launchIfNeeded() }
}
MBEngine.runMessageLoop()

_ = core.persist()
MBEngine.shutdown()
MainActor.assumeIsolated { Updater.shared.installOnExit() }
