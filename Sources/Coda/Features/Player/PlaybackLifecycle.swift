import SwiftUI

struct PlaybackLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task { await SyncService.shared.start() }
            #if os(macOS)
            .onChange(of: scenePhase) { _, phase in
                handle(phase)
            }
            #else
            .onChange(of: scenePhase) { phase in
                handle(phase)
            }
            #endif
    }

    /// Background: only audio + system Now Playing keep running; stop
    /// prefetch/lyric-resync/sync polling and checkpoint once.
    /// Active: first frame re-anchors playback/lyrics, then sync defers 650 ms.
    /// `.inactive` (Control Center / notification shade) is ignored so
    /// opening the shade does not checkpoint or stop sync every time.
    private func handle(_ phase: ScenePhase) {
        switch phase {
        case .active:
            PlayerService.shared.resumeAfterForeground()
            Task { await SyncService.shared.setForeground(true) }
        case .background:
            PlayerService.shared.enterBackground()
            PlayerService.shared.checkpointPlayback()
            Task { await SyncService.shared.setForeground(false) }
        case .inactive:
            break
        @unknown default:
            break
        }
    }
}
