import AppKit

extension BrowserStore {
    var convertsVideo: Bool { snapshot.convertVideo }

    func setConvertsVideo(_ enabled: Bool) {
        core.setConvertVideo(enabled: enabled)
        MBEngine.setConvertsVideo(enabled)
        refresh()
    }
}

@MainActor
enum VideoSettings {
    static func rows(
        store: BrowserStore,
        label: (String) -> NSTextField,
        caption: (String) -> NSTextField,
        checkbox: (String, @escaping (Bool) -> Void) -> NSButton,
        onRefresh: (@escaping () -> Void) -> Void
    ) -> [[NSView]] {
        let autoPiP = checkbox("Automatically enter Picture in Picture when switching tabs or apps") { on in
            PiPSettings.autoPiP = on
        }
        onRefresh { autoPiP.state = PiPSettings.autoPiP ? .on : .off }
        let pipAbout = "When you switch tabs or apps while a video is playing, it floats over other windows and returns when you come back."
        let convert = checkbox("Play H.264 video by converting it") { [store] on in store.setConvertsVideo(on) }
        onRefresh { [store] in convert.state = store.convertsVideo ? .on : .off }
        let about = "Sites like X, Reddit and Twitch send video in a format the engine can't play. "
            + "MBGA converts it as it plays, which uses more battery. Applies to pages you load afterwards."
        return [
            [label("Video:"), autoPiP],
            [NSGridCell.emptyContentView, caption(pipAbout)],
            [NSGridCell.emptyContentView, convert],
            [NSGridCell.emptyContentView, caption(about)],
        ]
    }
}
