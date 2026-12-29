import AppKit
import Darwin

enum ProcessFootprint {
    static func megabytes() -> Int {
        var total: UInt64 = 0
        var queue = [getpid()]
        while let pid = queue.popLast() {
            total += footprint(of: pid)
            queue += children(of: pid)
        }
        return Int(total / (1 << 20))
    }

    private static func footprint(of pid: pid_t) -> UInt64 {
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) == 0
            }
        }
        return ok ? usage.ri_phys_footprint : 0
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        let count = proc_listchildpids(pid, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 16)
        let found = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(found, 0)))).filter { $0 > 0 }
    }
}

extension BrowserStore {
    var memoryLimitMB: UInt32 { snapshot.memoryLimitMb }
    var freezeAfterSecs: UInt64 { snapshot.freezeAfterSecs }

    func setMemoryLimit(_ megabytes: UInt32) {
        core.setMemoryLimit(megabytes: megabytes)
        refresh()
        enforceMemoryLimit()
    }

    func setFreezeAfterSecs(_ secs: UInt64) {
        core.setFreezeAfterSecs(freezeAfterSecs: secs)
        if secs == 0 {
            for store in Self.open.allObjects {
                for (id, view) in store.views where core.thaw(id: id) {
                    view.setFrozen(false)
                }
            }
        }
        refresh()
    }

    func sleepIdleTabs(pressure: MemoryPressure = .normal) {
        prepareForSleep()
        let archived = core.archiveByPolicy()
        archived.forEach(destroyView)
        let sleepers = core.collectSleepers(pressure: pressure)
        sleepers.forEach(destroyView)
        let freezers = core.collectFreezers()
        for id in freezers { (Self.holder(of: id) ?? self).views[id]?.setFrozen(true) }
        if !archived.isEmpty || !sleepers.isEmpty || !freezers.isEmpty { setNeedsRefresh() }
        for store in Self.open.allObjects {
            for (id, view) in store.views where !store.isVisiblePane(id) {
                if let tab = core.tab(id: id), !tab.frozen, tab.audible {
                    view.probeMedia()
                }
            }
        }
        updateCleanupOffer()
        if pressure == .normal { enforceMemoryLimit() }
    }

    func prepareForSleep() {
        core.setAgentSpace(spaceId: agentPreferences.ownSpace ? agentPreferences.spaceID : nil)
        for store in Self.open.allObjects {
            for (id, view) in store.views where !store.isVisiblePane(id) {
                guard let tab = core.tab(id: id), !tab.frozen else { continue }
                let allowed = [MBSitePermission.notifications, .camera, .microphone].contains { view.state(for: $0) == .allow }
                core.setNotifiesOrCalls(id: id, notifiesOrCalls: allowed)
            }
        }
    }

    func enforceMemoryLimit() {
        guard memoryLimitMB > 0 else { return }
        Task { [weak self] in
            let used = await Task.detached(priority: .utility) {
                UInt32(clamping: ProcessFootprint.megabytes())
            }.value
            guard let self, memoryLimitMB > 0 else { return }
            let sleepers = core.collectOverLimit(usedMb: used)
            guard !sleepers.isEmpty else { return }
            sleepers.forEach(destroyView)
            setNeedsRefresh()
        }
    }
}

@MainActor
enum SleepSettings {
    static func rows(
        store: BrowserStore,
        label: (String) -> NSTextField,
        caption: (String) -> NSTextField,
        popUp: ([String], @escaping (Int) -> Void) -> NSPopUpButton,
        onRefresh: (@escaping () -> Void) -> Void
    ) -> [[NSView]] {
        let freezes: [(String, UInt64)] = [
            ("After 5 Minutes", 300), ("After 15 Minutes", 900), ("After 30 Minutes", 1800),
            ("After an Hour", 3600), ("Never", 0),
        ]
        let freeze = popUp(freezes.map(\.0)) { [store] i in
            if i < freezes.count { store.setFreezeAfterSecs(freezes[i].1) }
        }
        let limits: [(String, UInt32)] = [
            ("1.5 GB", 1500), ("2 GB", 2000), ("2.5 GB", 2500), ("3 GB", 3000), ("4 GB", 4000),
            ("6 GB", 6000), ("8 GB", 8000), ("No Limit", 0),
        ]
        let limit = popUp(limits.map(\.0)) { [store] i in
            if i < limits.count { store.setMemoryLimit(limits[i].1) }
        }
        onRefresh { [store] in
            Self.select(freeze, store.freezeAfterSecs, in: freezes) {
                "After \(Duration.seconds(Int64(clamping: $0)).formatted(.units(width: .wide)))"
            }
            Self.select(limit, store.memoryLimitMB, in: limits) { String(format: "%.1f GB", Double($0) / 1000) }
        }
        let freezeAbout = "Hidden tabs stop running background JavaScript after this long while keeping their state. "
            + "Sites that notify or call stay active."
        let limitAbout = "When MBGA uses more memory than this, idle tabs you used longest ago go to sleep until it's back under. "
            + "Recently used tabs, the tab you're on, tabs playing sound, tabs with unsent form input and tabs kept awake stay loaded."
        return [
            [label("Freeze hidden tabs:"), freeze],
            [NSGridCell.emptyContentView, caption(freezeAbout)],
            [label("Memory limit:"), limit],
            [NSGridCell.emptyContentView, caption(limitAbout)],
        ]
    }

    private static func select<T: Equatable>(
        _ button: NSPopUpButton,
        _ value: T,
        in choices: [(String, T)],
        title: (T) -> String
    ) {
        if let i = choices.firstIndex(where: { $0.1 == value }) {
            while button.numberOfItems > choices.count { button.removeItem(at: choices.count) }
            button.selectItem(at: i)
        } else {
            let name = title(value)
            if button.numberOfItems == choices.count { button.addItem(withTitle: name) } else { button.lastItem?.title = name }
            button.selectItem(at: choices.count)
        }
    }
}
