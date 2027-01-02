import Combine
import SwiftUI

/// Scroll-driven values for the phone album hero. Kept in its own small
/// observable object so per-frame scroll updates only invalidate the cover,
/// the ghosting title and the compact navigation title — never the whole
/// album page or the track list.
final class AlbumScrollFX: ObservableObject {
    /// 0 at rest, 1 once the hero has scrolled away enough for the compact
    /// navigation title to take over.
    @Published private(set) var collapse: CGFloat = 0
    /// Pull-down overscroll distance in points (0 when not pulled past top).
    @Published private(set) var overscroll: CGFloat = 0
    /// False once the hero is far enough off-screen to dismantle the video
    /// player; becomes true again with a wide hysteresis band on scroll back.
    @Published private(set) var heroVideoMounted = true
    /// True while the hero is near/on screen (pauses the player before the
    /// view is dismantled).
    @Published private(set) var heroNearScreen = true

    private var heroHeight: CGFloat = 460

    func update(offset: CGFloat, heroHeight: CGFloat) {
        self.heroHeight = max(1, heroHeight)
        let collapseSpan = max(180, self.heroHeight * 0.58)
        let nextCollapse = min(max(offset / collapseSpan, 0), 1)
        if abs(nextCollapse - collapse) > 0.0015 {
            collapse = nextCollapse
        }

        let nextOverscroll = (min(max(-offset, 0), 180) / 2).rounded() * 2
        if abs(nextOverscroll - overscroll) > 0.5 {
            overscroll = nextOverscroll
        }

        let near = offset < self.heroHeight * 1.05
        if near != heroNearScreen { heroNearScreen = near }
        // Wide hysteresis: scrolling down through the album mounts the player
        // once, scrolling back up releases it once; normal scrolling in the
        // track list never churns AVPlayer instances.
        if heroVideoMounted && offset > self.heroHeight + 300 {
            heroVideoMounted = false
        } else if !heroVideoMounted && offset < self.heroHeight + 120 {
            heroVideoMounted = true
        }
    }

    func reset() {
        collapse = 0
        overscroll = 0
        heroVideoMounted = true
        heroNearScreen = true
    }
}

enum AlbumHeroMetrics {
    /// Mirrors the previous full-bleed header geometry (calibrated from the
    /// 3x AM album screenshot: 510pt on a 430pt-wide phone).
    static func fullBleedHeight(for width: CGFloat) -> CGFloat {
        min(max(width + 80, 460), 560)
    }
}

/// Smooth 0...1 ramp used for the cross-fading (ghosting) title hand-off.
func albumSmoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat) -> CGFloat {
    guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
    let t = min(max((value - edge0) / (edge1 - edge0), 0), 1)
    return t * t * (3 - 2 * t)
}
