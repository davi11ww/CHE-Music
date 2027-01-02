import Combine
import SwiftUI

/// Scroll-driven values for the phone album hero. Kept in its own small
/// observable object so per-frame scroll updates only invalidate the cover,
/// the ghosting title and the compact navigation title — never the whole
/// album page or the track list.
///
/// All four values live in one `@Published` state: a single scroll sample can
/// change collapse + overscroll + video visibility at once, and publishing
/// each separately used to fire 2–4 `objectWillChange` events per frame and
/// re-evaluate every observer body multiple times. Now it publishes at most
/// once per frame, and only when something actually changed.
final class AlbumScrollFX: ObservableObject {
    struct State: Equatable {
        /// 0 at rest, 1 once the hero has scrolled away enough for the compact
        /// navigation title to take over.
        var collapse: CGFloat = 0
        /// Normalized top scroll offset (0 at rest, negative on pull-down).
        var scrollOffset: CGFloat = 0
        /// Pull-down overscroll distance in points (0 when not pulled past top).
        var overscroll: CGFloat = 0
        /// False once the hero is far enough off-screen to dismantle the video
        /// player; becomes true again with a wide hysteresis band on scroll back.
        var heroVideoMounted = true
        /// True while the hero is near/on screen (pauses the player before the
        /// view is dismantled).
        var heroNearScreen = true
    }

    @Published private(set) var state = State()

    var collapse: CGFloat { state.collapse }
    var overscroll: CGFloat { state.overscroll }
    var scrollOffset: CGFloat { state.scrollOffset }
    var heroVideoMounted: Bool { state.heroVideoMounted }
    var heroNearScreen: Bool { state.heroNearScreen }

    private var heroHeight: CGFloat = 460

    func update(offset: CGFloat, heroHeight: CGFloat) {
        self.heroHeight = max(1, heroHeight)
        var next = state
        // Compact nav title only fades in once the large title has scrolled
        // well clear of the navigation bar — never overlapping text.
        let nextCollapse = albumSmoothstep(self.heroHeight * 0.89, self.heroHeight * 1.04, offset)
        if abs(nextCollapse - next.collapse) > 0.0015 {
            next.collapse = nextCollapse
        }

        let nextOverscroll = max(0, -offset)
        if abs(nextOverscroll - next.overscroll) > 0.1 {
            next.overscroll = nextOverscroll
        }

        if abs(offset - next.scrollOffset) > 0.5 || (offset == 0 && next.scrollOffset != 0) {
            next.scrollOffset = offset
        }

        let near = offset < self.heroHeight * 1.05
        if near != next.heroNearScreen { next.heroNearScreen = near }
        // Wide hysteresis: scrolling down through the album mounts the player
        // once, scrolling back up releases it once; normal scrolling in the
        // track list never churns AVPlayer instances.
        if next.heroVideoMounted && offset > self.heroHeight + 300 {
            next.heroVideoMounted = false
        } else if !next.heroVideoMounted && offset < self.heroHeight + 120 {
            next.heroVideoMounted = true
        }
        if next != state { state = next }
    }

    func reset() {
        let idle = State()
        if state != idle { state = idle }
    }
}

enum AlbumHeroMetrics {
    /// Mirrors the previous full-bleed header geometry (calibrated from the
    /// 3x AM album screenshot: 510pt on a 430pt-wide phone).
    static func fullBleedHeight(for width: CGFloat) -> CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            // Phone AM hero is a 1:1 full-bleed square.
            return width
        }
        #endif
        return min(max(width + 80, 460), 560)
    }
}

/// Smooth 0...1 ramp used for the cross-fading (ghosting) title hand-off.
func albumSmoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat) -> CGFloat {
    guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
    let t = min(max((value - edge0) / (edge1 - edge0), 0), 1)
    return t * t * (3 - 2 * t)
}
