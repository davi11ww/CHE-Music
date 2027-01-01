import QuartzCore
import SwiftUI

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// Monochrome theme, Apple Music style: white on dark pages, black
    /// on light pages, grays in between — no coloured accent.
    static let accent: Color = {
        #if os(iOS)
        return Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark ? .white : .black
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black
        })
        #endif
    }()
    /// Foreground that reads on an `accent` fill: black on the dark
    /// theme's white accent, white on the light theme's black. A label
    /// hard-coding white on `accent` is invisible in the dark theme
    /// (the album page's play button was all-white, text included).
    static let onAccent: Color = {
        #if os(iOS)
        return Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark ? .black : .white
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white
        })
        #endif
    }()
    static let accentDeep: Color = {
        #if os(iOS)
        return Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(white: 0.72, alpha: 1) : UIColor(white: 0.28, alpha: 1)
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.28, alpha: 1)
        })
        #endif
    }()

    /// Shared translucent surface for the iPad navigation and playback bars.
    static let barMaterial: Material = .regular

    enum LikedMusic {
        static func background(_ scheme: ColorScheme) -> Color {
            #if os(iOS)
            return Color(uiColor: .systemBackground)
            #else
            return groupedBackground(scheme)
            #endif
        }
        static func groupedBackground(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(white: 0.063) : Color(red: 0.95, green: 0.95, blue: 0.965)
        }
        static func surface(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(red: 0.106, green: 0.106, blue: 0.118) : .white
        }
        static func selection(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(white: 0.16) : Color(white: 0.93)
        }
        static func accent(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? .white : .black
        }
        static let cover = Color(red: 0.43, green: 0.43, blue: 0.45)
    }

    /// Switch on-track colour. The accent is pure white on dark pages,
    /// which made the white thumb invisible on a white track; a mid
    /// gray track keeps thumb and track distinguishable both ways.
    static let switchTint: Color = {
        #if os(iOS)
        return Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(white: 0.48, alpha: 1) : UIColor(white: 0.42, alpha: 1)
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(white: 0.48, alpha: 1) : NSColor(white: 0.42, alpha: 1)
        })
        #endif
    }()

    static let accentGradient = LinearGradient(
        colors: [accent, accentDeep],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    enum Radius {
        static let badge: CGFloat = 4
        static let small: CGFloat = 6
        static let standard: CGFloat = 8
        static let large: CGFloat = 12
        /// Playlist and album covers, matching the home radar cards.
        static let cover: CGFloat = 22
        /// Small square artist portraits (shelves, grids, report tiles).
        static let artist: CGFloat = 12
        static let panel: CGFloat = 20
    }

    /// Shared spacing rhythm. Safe-area clearance and optical corrections live
    /// with their owning component rather than being rounded to this scale.
    enum Spacing {
        static let micro: CGFloat = 2
        static let tight: CGFloat = 4
        static let small: CGFloat = 8
        static let control: CGFloat = 12
        static let component: CGFloat = 16
        /// Space within a composed component, independent of page section rhythm.
        static let group: CGFloat = 24
        static let phonePage: CGFloat = 20
        static let page: CGFloat = 24
        static let section: CGFloat = 20
        static let largeSection: CGFloat = 24
        static let discoverySection: CGFloat = 32
    }

    /// iOS follows Dynamic Type; desktop keeps a denser reading rhythm.
    /// Symbol sizes and lyric typography are intentionally separate roles.
    enum Typography {
        #if os(iOS)
        static let pageTitle: Font = .largeTitle.bold()
        static let sectionTitle: Font = .title2.weight(.semibold)
        static let detailTitle: Font = .title2.bold()
        static let cardTitle: Font = .headline
        static let body: Font = .body
        static let trackTitle: Font = .body.weight(.medium)
        static let secondary: Font = .subheadline
        static let caption: Font = .footnote
        static let badge: Font = .caption2.weight(.medium)
        #else
        static let pageTitle: Font = .system(size: 28, weight: .bold)
        static let sectionTitle: Font = .system(size: 22, weight: .semibold)
        static let detailTitle: Font = .system(size: 22, weight: .bold)
        static let cardTitle: Font = .system(size: 15, weight: .semibold)
        static let body: Font = .system(size: 13)
        static let trackTitle: Font = .system(size: 13, weight: .medium)
        static let secondary: Font = .system(size: 12)
        static let caption: Font = .system(size: 11)
        static let badge: Font = .system(size: 10, weight: .medium)
        #endif
    }

    enum Layout {
        static var contentInset: CGFloat {
            #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .phone ? Spacing.phonePage : Spacing.page
            #else
            Spacing.page
            #endif
        }
        static let dividedColumnSpacing: CGFloat = 32
        static let emptyStateInset: CGFloat = 40
        static let controlHeight: CGFloat = 44
        static let detailActionHeight: CGFloat = 56
        static let trackRowHeight: CGFloat = 64
        static let trackArtworkSize: CGFloat = 48
        /// Home song shelves pack their rows closer than library lists.
        static let denseTrackRowHeight: CGFloat = 56
        static let denseTrackArtworkSize: CGFloat = 44
        static let trackRowHorizontalInset = Spacing.control
        /// Align row content, including its internal inset, to the page edge.
        static var trackListInset: CGFloat { contentInset - trackRowHorizontalInset }
        /// Every horizontal song shelf uses one column width on Mac, iPad and iPhone:
        /// the width of a 393pt-wide iPhone's column (393 − 2×8 − 20pt peek).
        static let songShelfColumnWidth: CGFloat = 357
        /// Narrow windows shrink the column so it, and the next column's peek, still fit.
        static func songShelfColumnWidth(available: CGFloat, peek: CGFloat) -> CGFloat {
            max(1, min(songShelfColumnWidth, available - peek))
        }
        /// Cover cards everywhere match the home radar cards.
        static let cardSize: CGFloat = 178
        /// Row height for a shelf of cover cards: artwork, then up to two lines
        /// of title and one of subtitle.
        static let coverShelfHeight: CGFloat = cardSize + 96
        static let sidebarWidth: CGFloat = 332
        static let playerBarHeight: CGFloat = 64
        static let playerBarHorizontalMargin: CGFloat = 16
        static let playerBarProgressMinimumWidth: CGFloat = 720
        /// Gap between the floating player bar and the window's bottom edge.
        /// Must match the bar's own `.padding(.bottom,)` in PlayerBar.
        static let playerBarBottomMargin: CGFloat = 10
        /// Bottom inset pages need so scrolled content clears the floating bar.
        static var playerChromeClearance: CGFloat { playerBarHeight + playerBarBottomMargin }
        /// Extra breathing margin for scrollable content clearing chrome.
        static let scrollBreathingMargin: CGFloat = 8

        #if os(iOS)
        /// Shared dimensions for the floating iPad playback surface.
        static let iPadPlayerBarHeight = playerBarHeight
        static let iPadPlayerBarHorizontalMargin = playerBarHorizontalMargin
        static let iPadPlayerBarBottomMargin = playerBarBottomMargin
        static let iPadChromeCornerRadius: CGFloat = 26
        static var iPadPlayerChromeClearance: CGFloat {
            iPadPlayerBarHeight + iPadPlayerBarBottomMargin
        }

        #endif

        enum FloatingChrome {
            /// Total height of GlassTabBar: 56pt content + 2 * 4pt inset.
            static let tabBarHeight: CGFloat = 64
            /// Total height of legacy mini player bar: 44pt button + 2 * 4pt vertical padding.
            static let miniPlayerHeight: CGFloat = 52
            static let horizontalMargin: CGFloat = 12
            /// Spacing between mini player and tab bar in customTabInterface.
            static let barSpacing: CGFloat = 8
            /// Bottom padding under the tab bar.
            static let bottomMargin: CGFloat = 6
            /// Breathing margin ensuring content clears above the floating bars.
            static let extraPadding: CGFloat = 12

            /// Clearance needed when only the tab bar is visible.
            static var tabBarClearance: CGFloat {
                tabBarHeight + bottomMargin + extraPadding
            }

            /// Clearance needed when both mini player and tab bar are visible.
            static var fullChromeClearance: CGFloat {
                miniPlayerHeight + barSpacing + tabBarHeight + bottomMargin + extraPadding
            }
        }
        static let minWindowHeight: CGFloat = 640
        static let defaultWindowWidth: CGFloat = 1200
        static let defaultWindowHeight: CGFloat = 780
    }
}

/// Motion tokens (mirrors kaset's `AppAnimation`).
enum AppAnimation {
    static let quick = Animation.easeOut(duration: 0.15)
    static let standard = Animation.easeInOut(duration: 0.25)
    static let smooth = Animation.easeInOut(duration: 0.35)
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)
    static let bouncy = Animation.spring(response: 0.4, dampingFraction: 0.6)
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.8)

    /// 左右推入：iPhone 底栏、横屏快捷栏与 Cover Flow 换行共用同一时长和曲线，
    /// SwiftUI 位移、`CATransition` 推入与 Core Animation 换行因此步调一致。
    enum PageSlide {
        static let duration: Double = 0.38
        static var animation: Animation { .timingCurve(0.32, 0.72, 0, 1, duration: duration) }
        static var timing: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1) }
    }

    /// 板块切换（底部主栏、精选/探索等页面进出、页内子板块）：照 Apple Music
    /// 的克制观感做「新页在上层渐显 + 8–12pt 轻微位移 + 0.992 轻微缩放」，
    /// 旧页保持不透明留在下层，新页盖住后再卸下，因此过程不会露出黑底/白底。
    /// 所有值只驱动 opacity/scale/offset，无 Timer/display link；可被下一次
    /// 切换从当前 presentation 值打断并从该值连续过渡。
    enum Board {
        /// 常规板块切换时长（秒）。
        static let duration: Double = 0.30
        /// Reduce Motion / 低性能档：只做短渐显，不做位移与缩放。
        static let reducedDuration: Double = 0.16
        /// 新板块进入时的位移（pt）：方向跟随底栏左右顺序，幅度保持克制。
        static let translation: CGFloat = 12
        /// 新板块进入时的起始缩放；旧板块退出的结束缩放更轻（0.996）。
        static let enterScale: CGFloat = 0.992
        static let exitScale: CGFloat = 0.996
        /// 子板块/骨架切换时内容上移的轻微位移（pt）。
        static let contentOffset: CGFloat = 6

        static var animation: Animation {
            .timingCurve(0.22, 0.80, 0.24, 1, duration: duration)
        }
        /// Reduce Motion 下不能硬切：保留 0.16s 线性渐显。
        static var reducedAnimation: Animation {
            .easeOut(duration: reducedDuration)
        }
        /// 侧栏/底栏选中指示器使用与页面同起点的柔和弹簧（0.32s），避免指示器
        /// 先到、内容后到造成的割裂感。
        static var selectionSpring: Animation {
            .spring(response: duration + 0.02, dampingFraction: 0.86)
        }
        static var timing: CAMediaTimingFunction {
            CAMediaTimingFunction(controlPoints: 0.22, 0.80, 0.24, 1)
        }
        /// 内容分支（骨架→内容、子板块）切换用；只做透明度 + 极轻位移，不缩放整页。
        static var contentAnimation: Animation {
            .timingCurve(0.22, 0.80, 0.24, 1, duration: 0.26)
        }
        static var contentReducedAnimation: Animation {
            .easeOut(duration: 0.14)
        }
        static var contentTransition: AnyTransition {
            .opacity.combined(with: .offset(y: contentOffset))
        }
    }

    /// 界面切换：Mac 上分区切换、Cover Flow 进出与换行一律原地淡入淡出，不左右推入；
    /// iPhone / iPad 仍沿用 `PageSlide`。SwiftUI 与 Core Animation 两边共用同一时长和曲线。
    enum PageSwitch {
        #if os(macOS)
        static let fades = true
        static let duration: Double = 0.28
        static var animation: Animation { .easeInOut(duration: duration) }
        static var timing: CAMediaTimingFunction { CAMediaTimingFunction(name: .easeInEaseOut) }
        #else
        static let fades = false
        static let duration: Double = PageSlide.duration
        static var animation: Animation { PageSlide.animation }
        static var timing: CAMediaTimingFunction { PageSlide.timing }
        #endif
    }

    static let staggerDelay = 0.04
    static let maxStaggerDelay = 0.4

    static func stagger(for index: Int) -> Double {
        min(Double(index) * staggerDelay, maxStaggerDelay)
    }
}

extension View {
    /// `scrollClipDisabled` is iOS 17 / macOS 14; older systems clip normally.
    @ViewBuilder
    func compatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { scrollClipDisabled() } else { self }
    }

    /// Hides the toolbar background; `toolbarBackgroundVisibility` is
    /// macOS 15+/iOS 18+, so iOS 17 falls back to `toolbarBackground`.
    @ViewBuilder
    func compatHiddenToolbarBackground() -> some View {
        #if os(macOS)
        toolbarBackgroundVisibility(.hidden, for: .automatic)
        #else
        if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .automatic)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

    /// Native glass on new systems, with the same fallback recipe across devices.
    func compatGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        modifier(CompatibleGlassSurface(shape: shape, interactive: interactive))
    }

    /// Clear Liquid Glass for controls whose own fill must stay visible
    /// through the glass (the AM Sing capsule): `.regular` frosts over
    /// the fill and reads as flat plastic. Older systems keep the
    /// legacy material, which is already translucent.
    func compatClearGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        modifier(CompatibleGlassSurface(shape: shape, interactive: interactive, clear: true))
    }

    /// One glass surface only. Unlike `compatGlass`, the compatibility branch
    /// does not add a second translucent fill, stroke or shadow. Use this for
    /// AM translation / Sing controls and compact action capsules where the
    /// icon is placed directly on the material.
    @ViewBuilder
    func compatSingleGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if interactive {
                glassEffect(.regular.interactive(), in: shape)
            } else {
                glassEffect(.regular, in: shape)
            }
        } else {
            background { shape.fill(.ultraThinMaterial) }
        }
        #else
        background { shape.fill(.ultraThinMaterial) }
        #endif
    }

    /// Associates a glass control with a morphing identity on OS 26+.
    @ViewBuilder
    func compatGlassEffectID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffectID(id, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Groups nearby floating glass controls so OS 26+ renders shared Liquid Glass
/// optics and morphing transitions, while older systems pass content through.
struct CompatGlassGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

private struct CompatibleGlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
    var clear: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Platform.windowBackgroundColor, in: shape)
        } else {
            nativeOrLegacy(content)
        }
    }

    @ViewBuilder
    private func nativeOrLegacy(_ content: Content) -> some View {
        #if compiler(<6.2)
        content.modifier(LegacyGlassSurface(shape: shape, interactive: interactive))
        #elseif os(macOS)
        if #available(macOS 26.0, *) {
            content.glassEffect(clear ? (interactive ? .clear.interactive() : .clear) : (interactive ? .regular.interactive() : .regular), in: shape)
        } else {
            content.modifier(LegacyGlassSurface(shape: shape, interactive: interactive))
        }
        #elseif os(iOS)
        if #available(iOS 26.0, *) {
            content.glassEffect(clear ? (interactive ? .clear.interactive() : .clear) : (interactive ? .regular.interactive() : .regular), in: shape)
        } else {
            content.modifier(LegacyGlassSurface(shape: shape, interactive: interactive))
        }
        #else
        content.modifier(LegacyGlassSurface(shape: shape, interactive: interactive))
        #endif
    }
}
