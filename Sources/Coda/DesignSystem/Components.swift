import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A quiet, consistent affordance for rows and section titles that navigate
/// forward or reveal more content.
struct DisclosureChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .accessibilityHidden(true)
    }
}

// MARK: - Skeletons

struct SkeletonView: View {
    var cornerRadius: CGFloat = Theme.Radius.standard

    var body: some View {
        #if os(macOS)
        // A single page can show dozens of placeholders while waiting on the
        // network. Static shapes keep the whole window from compositing at 30 Hz.
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.quaternary.opacity(0.5))
        #else
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.quaternary.opacity(0.5))
            .overlay { SkeletonShimmer() }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        #endif
    }
}

#if os(iOS)
/// One repeating animation per placeholder instead of a 30 Hz TimelineView:
/// pages show dozens of skeletons while loading, and re-running each body
/// every frame competed with scrolling.
/// 卡片化：扫光只在本页可见且 App 在前台时重复；切到别的 tab（pager 只挂载
/// 不卸载）或退后台时立即收回并停掉 repeatForever，不再让几十个常驻扫光
/// 一起占合成开销。回前台/回页再恢复，无新增 Timer。
private struct SkeletonShimmer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.tabRootActive) private var tabRootActive
    @State private var sweeping = false
    @State private var tabVisible = true

    private var visibilityActive: Bool { scenePhase == .active && tabVisible && tabRootActive }

    var body: some View {
        if !reduceMotion {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, .primary.opacity(0.08), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.6)
                    .offset(x: sweeping ? geo.size.width : -geo.size.width * 0.6)
                    // Scope the repeat to the sweep. A `withAnimation` in onAppear
                    // shares its transaction with the update that inserted the
                    // placeholder, and iPadOS 16 then loops the surrounding page's
                    // layout change forever (the whole home page drifting).
                    // 不可见/后台时用一次性 easeOut 收回（repeatForever 只挂在
                    // 置 true 的这次变化上），不会出现“跳回起点后继续循环”。
                    .animation(sweeping && visibilityActive
                        ? .linear(duration: 1.5).repeatForever(autoreverses: false)
                        : .easeOut(duration: 0.3), value: sweeping)
            }
            .onAppear {
                // Start on the next run loop, outside the inserting transaction.
                guard visibilityActive else { return }
                DispatchQueue.main.async { sweeping = true }
            }
            .onChange(of: visibilityActive) { active in
                if active {
                    DispatchQueue.main.async { sweeping = true }
                } else {
                    sweeping = false
                }
            }
            .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
            .allowsHitTesting(false)
        }
    }
}
#endif

// MARK: - Staggered entrance

private enum AnimationCache {
    nonisolated(unsafe) static var animated = Set<String>()

    static func hasAnimated(_ key: String) -> Bool { animated.contains(key) }

    static func markAnimated(_ key: String) {
        if animated.count > 600 { animated.removeAll() }
        animated.insert(key)
    }
}

struct StaggeredAppearanceModifier: ViewModifier {
    let index: Int
    var itemID: String

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : 16)
            .onAppear {
                if Platform.isReduceMotionEnabled
                    || AnimationCache.hasAnimated(itemID) {
                    isVisible = true
                    return
                }
                withAnimation(AppAnimation.snappy.delay(AppAnimation.stagger(for: index))) {
                    isVisible = true
                }
                AnimationCache.markAnimated(itemID)
            }
    }
}

extension View {
    func staggeredAppearance(index: Int, id: String) -> some View {
        modifier(StaggeredAppearanceModifier(index: index, itemID: id))
    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: LocalizedStringKey
    var subtitle: String?
    var action: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
            if let action {
                Button(action: action) {
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(title)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .buttonStyle(.headerPress)
                .scrollAwareHover { hovering in
                    guard isHovering != hovering else { return }
                    withAnimation(AppAnimation.quick) { isHovering = hovering }
                }
            } else {
                Text(title)
                    .font(Theme.Typography.sectionTitle.weight(.semibold))
            }
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        // Usually sits right above a horizontal shelf; see aboveHorizontalScroller.
        .aboveHorizontalScroller()
    }
}

// MARK: - Badges

/// A platform's mark and a short fact, such as a playlist's song count,
/// laid on a cover's corner.
struct CoverInfoBadge: View {
    let provider: MusicProvider
    let text: String

    var body: some View {
        CoverBadge {
            PlatformMark(provider: provider, size: 11)
        } text: {
            Text(text)
        }
    }
}

/// The small capsule laid on a cover's corner: an icon, then a short text.
private struct CoverBadge<Icon: View, Label: View>: View {
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let text: () -> Label

    var body: some View {
        HStack(spacing: Theme.Spacing.tight) {
            icon()
            text()
                .font(Theme.Typography.badge.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, Theme.Spacing.small)
        .padding(.vertical, Theme.Spacing.tight)
        // A static fill, not a live material: shelves show dozens of these,
        // and each backdrop blur is re-sampled every frame while the window
        // scales (app switcher, player zoom), which made the home page stutter.
        .background(.black.opacity(0.45), in: Capsule())
    }
}

struct VIPBadge: View {
    var body: some View {
        Text("VIP")
            .font(Theme.Typography.badge.weight(.bold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Theme.Spacing.tight)
            .padding(.vertical, Theme.Spacing.micro)
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Theme.accent.opacity(0.8), lineWidth: 1)
            )
    }
}

// MARK: - Hover play overlay

struct PlayOverlayButton: View {
    var visible: Bool
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Theme.accent.opacity(0.92), in: Circle())
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        #else
        EmptyView()
        #endif
    }
}

// MARK: - Playback and volume rails

/// Visual values shared by the playback scrubber and the system volume rail.
enum NowPlayingSliderStyle {
    static let trackHeight: CGFloat = 5
    static let trackOpacity: Double = 0.26
    /// Geometry only: AM sliders have no visible thumb, ever. The
    /// native volume slider still needs a thumb size for its touch
    /// mapping, so the value stays but nothing draws it.
    static let draggingThumbDiameter: CGFloat = 13
}

/// Shared drawing only; each control keeps its own playback/system-volume interaction.
struct PlayerSliderRail: View {
    var fraction: Double
    var axis: Axis = .horizontal
    var fillColor: Color = .white
    var trackColor: Color = .white.opacity(NowPlayingSliderStyle.trackOpacity)
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight

    var body: some View {
        GeometryReader { geometry in
            let horizontal = axis == .horizontal
            let length = max(0, horizontal ? geometry.size.width : geometry.size.height)
            let value = fraction.isFinite ? min(max(fraction, 0), 1) : 0
            let filledLength = length * value
            let thickness = trackHeight
            ZStack(alignment: horizontal ? .leading : .bottom) {
                Capsule()
                    .fill(trackColor)
                    .frame(width: horizontal ? length : thickness,
                           height: horizontal ? thickness : length)
                Capsule()
                    .fill(fillColor)
                    .frame(width: horizontal ? filledLength : thickness,
                           height: horizontal ? thickness : filledLength)
                    .opacity(value > 0 ? 1 : 0)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityHidden(true)
    }
}


/// Shared rail, hit testing, drag mapping and pointer feedback for every player slider.
struct PlayerSlider: View {
    var fraction: Double
    var axis: Axis = .horizontal
    var fillColor: Color = .white
    var trackColor: Color = .white.opacity(NowPlayingSliderStyle.trackOpacity)
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var allowsScrubbing = true
    var resetToken: Int = 0
    var onChanged: (Double) -> Void
    var onEnded: (Double) -> Void = { _ in }
    var onCancelled: () -> Void = { }

    @State private var isDragging = false
    @State private var acceptedGesture = false
    @State private var gestureSuppressed = false
    @GestureState private var gestureIsActive = false

    var body: some View {
        GeometryReader { geometry in
            PlayerSliderRail(
                fraction: fraction, axis: axis, fillColor: fillColor, trackColor: trackColor,
                // AM: no dot — the bar itself thickens under the finger.
                trackHeight: isDragging && axis == .horizontal ? min(trackHeight * 1.7, trackHeight + 5.2) : trackHeight
            )
            .contentShape(Rectangle())
            .animation(.spring(response: 0.26, dampingFraction: 0.76), value: isDragging)
            #if os(macOS)
            .overlay {
                PlayerSliderMouseInput(
                    onChanged: { point in
                        guard allowsScrubbing, !gestureSuppressed,
                              let fraction = fraction(at: point, size: geometry.size) else { return }
                        acceptedGesture = true
                        isDragging = true
                        onChanged(fraction)
                    },
                    onEnded: { point in
                        if gestureSuppressed {
                            onCancelled()
                        } else if allowsScrubbing, acceptedGesture,
                           let fraction = fraction(at: point, size: geometry.size) {
                            onEnded(fraction)
                        }
                        acceptedGesture = false
                        isDragging = false
                        gestureSuppressed = false
                    },
                    onCancelled: {
                        if acceptedGesture || gestureSuppressed { onCancelled() }
                        acceptedGesture = false
                        isDragging = false
                        gestureSuppressed = false
                    }
                )
            }
            #else
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($gestureIsActive) { _, active, _ in active = true }
                    .onChanged { value in
                        guard allowsScrubbing, !gestureSuppressed,
                              acceptedGesture || CGRect(origin: .zero, size: geometry.size)
                            .contains(value.startLocation),
                              let fraction = fraction(at: value.location, size: geometry.size) else { return }
                        acceptedGesture = true
                        isDragging = true
                        onChanged(fraction)
                    }
                    .onEnded { value in
                        if gestureSuppressed {
                            onCancelled()
                        } else if allowsScrubbing, acceptedGesture,
                           let fraction = fraction(at: value.location, size: geometry.size) {
                            onEnded(fraction)
                        }
                        isDragging = false
                        acceptedGesture = false
                        gestureSuppressed = false
                    }
            )
            #endif
        }
        .onChange(of: resetToken) { _ in
            guard acceptedGesture || isDragging else { return }
            acceptedGesture = false
            isDragging = false
            gestureSuppressed = true
        }
        .onChange(of: gestureIsActive) { active in
            if active {
                gestureSuppressed = false
                return
            }
            DispatchQueue.main.async {
                guard !gestureIsActive else { return }
                if acceptedGesture || gestureSuppressed { onCancelled() }
                acceptedGesture = false
                isDragging = false
                gestureSuppressed = false
            }
        }
        .onDisappear {
            if acceptedGesture || gestureSuppressed { onCancelled() }
            acceptedGesture = false
            isDragging = false
            gestureSuppressed = false
        }
        .allowsHitTesting(allowsScrubbing)
    }

    private func fraction(at point: CGPoint, size: CGSize) -> Double? {
        let length = axis == .horizontal ? size.width : size.height
        let position = axis == .horizontal ? point.x : size.height - point.y
        guard length.isFinite, length > 0, position.isFinite else { return nil }
        return Double(min(max(position / length, 0), 1))
    }
}

#if os(macOS)
/// Own the mouse sequence so AppKit cannot turn a slider drag into a window drag.
private struct PlayerSliderMouseInput: NSViewRepresentable {
    var onChanged: (CGPoint) -> Void
    var onEnded: (CGPoint) -> Void
    var onCancelled: () -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.onChanged = onChanged
        view.onEnded = onEnded
        view.onCancelled = onCancelled
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) {
        view.cancelDrag()
    }

    final class InputView: NSView {
        var onChanged: (CGPoint) -> Void = { _ in }
        var onEnded: (CGPoint) -> Void = { _ in }
        var onCancelled: () -> Void = { }
        private var isDragging = false

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            isDragging = true
            onChanged(convert(event.locationInWindow, from: nil))
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging else { return }
            onChanged(convert(event.locationInWindow, from: nil))
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            onEnded(convert(event.locationInWindow, from: nil))
        }

        func cancelDrag() {
            guard isDragging else { return }
            isDragging = false
            onCancelled()
        }
    }
}
#endif

/// Shared cover geometry for the full player and its bottom controls.
struct PlayerArtworkFrame: ViewModifier {
    enum Style {
        case detail, dock
    }

    let size: CGFloat
    let style: Style
    var cornerRadius: CGFloat? = nil

    private var shape: RoundedRectangle {
        // Keep small portrait covers visibly rounded while scaling larger covers.
        let radius = style == .detail
            ? min(18, max(6, size * 18 / 340))
            : max(4, size * 5 / 40)
        return RoundedRectangle(cornerRadius: cornerRadius ?? radius, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .frame(width: size, height: size)
            .clipShape(shape)
            .contentShape(shape)
    }
}

/// Lucide star for available subscriptions; native checkmark when selected.
struct CollectionStarIcon: View {
    let isSelected: Bool

    var body: some View {
        if isSelected {
            Image(systemName: "checkmark")
        } else {
            Image("CollectionStar")
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)

        }
    }
}

// MARK: - Content cross-fade

/// Animates the branch swaps that `value` drives; SwiftUI's default
/// insertion/removal transition is a fade.
struct ContentCrossfade<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 低电量与 Reduce Motion 一样降级：只做短渐显，不硬切。
    private var reduced: Bool { reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled }

    func body(content: Content) -> some View {
        content.animation(reduced ? AppAnimation.Board.contentReducedAnimation
                                   : AppAnimation.Board.contentAnimation,
                          value: value)
    }
}

extension View {
    /// Cross-fades a page's loading skeleton into its content. Pass the exact
    /// condition that shows the skeleton, so a refresh of a filled page stays still.
    func loadingCrossfade<Value: Equatable>(_ showsSkeleton: Value) -> some View {
        modifier(ContentCrossfade(value: showsSkeleton))
    }

    /// Cross-fades content when a segmented control or tab switches it.
    func contentCrossfade<Value: Equatable>(on value: Value) -> some View {
        modifier(ContentCrossfade(value: value))
    }
}
