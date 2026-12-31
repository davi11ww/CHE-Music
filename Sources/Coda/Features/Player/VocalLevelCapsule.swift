import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Apple Music glyphs (redrawn in SwiftUI, one source for both controls)

/// Four-point Apple Music "sparkle" used by the Sing glyph. Filled, with
/// concave sides so it reads like the official icon instead of a plus sign.
struct AMFourPointSparkle: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let rx = rect.width / 2
        let ry = rect.height / 2
        var path = Path()
        path.move(to: CGPoint(x: center.x, y: center.y - ry))
        path.addQuadCurve(to: CGPoint(x: center.x + rx, y: center.y),
                          control: center)
        path.addQuadCurve(to: CGPoint(x: center.x, y: center.y + ry),
                          control: center)
        path.addQuadCurve(to: CGPoint(x: center.x - rx, y: center.y),
                          control: center)
        path.addQuadCurve(to: CGPoint(x: center.x, y: center.y - ry),
                          control: center)
        path.closeSubpath()
        return path
    }
}

/// Apple Music Sing glyph: diagonal microphone (head, collar band, handle)
/// with three sparkles. Matches the official `IL_Sing` silhouette: the
/// microphone points to the upper-right and the sparkles sit upper-left,
/// lower-right and below the handle.
struct AMSingGlyph: View {
    var color: Color = .white

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            ZStack {
                // Microphone head (top-right).
                RoundedRectangle(cornerRadius: s * 0.095, style: .continuous)
                    .fill(color)
                    .frame(width: s * 0.275, height: s * 0.335)
                    .rotationEffect(.degrees(42))
                    .position(x: s * 0.675, y: s * 0.285)
                // Collar ring between head and handle.
                RoundedRectangle(cornerRadius: s * 0.035, style: .continuous)
                    .fill(color)
                    .frame(width: s * 0.165, height: s * 0.075)
                    .rotationEffect(.degrees(42))
                    .position(x: s * 0.52, y: s * 0.44)
                // Handle down to the lower-left.
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: s * 0.14, height: s * 0.43)
                    .rotationEffect(.degrees(42))
                    .position(x: s * 0.365, y: s * 0.60)
                // Three sparkles.
                AMFourPointSparkle()
                    .fill(color)
                    .frame(width: s * 0.27, height: s * 0.31)
                    .position(x: s * 0.23, y: s * 0.30)
                AMFourPointSparkle()
                    .fill(color)
                    .frame(width: s * 0.31, height: s * 0.36)
                    .position(x: s * 0.745, y: s * 0.63)
                AMFourPointSparkle()
                    .fill(color)
                    .frame(width: s * 0.18, height: s * 0.21)
                    .position(x: s * 0.52, y: s * 0.84)
            }
            .frame(width: s, height: s)
        }
    }
}

/// Speech-bubble silhouette for the translation icon: rounded rectangle body
/// plus a short tail at the chosen bottom corner.
struct AMSpeechBubbleShape: Shape {
    var tailAtLeading: Bool

    func path(in rect: CGRect) -> Path {
        let bodyHeight = rect.height * 0.80
        let radius = min(rect.width, bodyHeight) * 0.22
        let bodyRect = CGRect(x: rect.minX, y: rect.minY,
                              width: rect.width, height: bodyHeight)
        var path = Path(roundedRect: bodyRect, cornerRadius: radius, style: .continuous)
        let tail = Path { p in
            if tailAtLeading {
                p.move(to: CGPoint(x: rect.minX + rect.width * 0.18, y: bodyHeight - 0.5))
                p.addQuadCurve(to: CGPoint(x: rect.minX + rect.width * 0.10, y: rect.maxY),
                               control: CGPoint(x: rect.minX + rect.width * 0.12, y: bodyHeight + rect.height * 0.12))
                p.addQuadCurve(to: CGPoint(x: rect.minX + rect.width * 0.48, y: bodyHeight - 0.5),
                               control: CGPoint(x: rect.minX + rect.width * 0.30, y: bodyHeight + rect.height * 0.02))
            } else {
                p.move(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: bodyHeight - 0.5))
                p.addQuadCurve(to: CGPoint(x: rect.maxX - rect.width * 0.10, y: rect.maxY),
                               control: CGPoint(x: rect.maxX - rect.width * 0.12, y: bodyHeight + rect.height * 0.12))
                p.addQuadCurve(to: CGPoint(x: rect.maxX - rect.width * 0.48, y: bodyHeight - 0.5),
                               control: CGPoint(x: rect.maxX - rect.width * 0.30, y: bodyHeight + rect.height * 0.02))
            }
            p.closeSubpath()
        }
        path.addPath(tail)
        return path
    }
}

/// Apple Music translation/pronunciation glyph: an outlined upper-left speech
/// bubble with "A" overlapping a filled lower-right bubble with a knocked-out
/// "文". Redrawn from the official `IL_Translate` icon; the cutout is punched
/// through with `destinationOut` so the button's circular material shows.
struct AMTranslationGlyph: View {
    var ink: Color = .white

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let stroke = max(1.15, s * 0.064)
            let bubbleSize = CGSize(width: s * 0.565, height: s * 0.52)
            ZStack {
                // Upper-left outlined bubble with "A".
                ZStack {
                    AMSpeechBubbleShape(tailAtLeading: true)
                        .stroke(ink, style: StrokeStyle(lineWidth: stroke,
                                                        lineCap: .round,
                                                        lineJoin: .round))
                    Text("A")
                        .font(.system(size: s * 0.285, weight: .heavy))
                        .foregroundStyle(ink)
                        .offset(y: -s * 0.035)
                }
                .frame(width: bubbleSize.width, height: bubbleSize.height)
                .position(x: s * 0.355, y: s * 0.36)

                // Lower-right filled bubble with knocked-out "文".
                ZStack {
                    AMSpeechBubbleShape(tailAtLeading: false)
                        .fill(ink)
                    Text("文")
                        .font(.system(size: s * 0.275, weight: .heavy))
                        .foregroundStyle(.black)
                        .blendMode(.destinationOut)
                        .offset(y: -s * 0.055)
                }
                .compositingGroup()
                .frame(width: bubbleSize.width, height: bubbleSize.height)
                .position(x: s * 0.645, y: s * 0.60)
            }
            .frame(width: s, height: s)
        }
    }
}

// MARK: - Shared capsule face

/// The visible AM Sing capsule: a flat translucent vertical pill with an
/// opaque white fill from the bottom to the vocal level, the dark Sing glyph
/// near the bottom, and — only while the finger is adjusting — a thicker
/// highlighted rim, an enlarged glyph and a bright handle at the fill edge.
/// No frosted-glass modifier, no shadow slab, no speaker/mic icons at the
/// top (the old Coda capsule look is gone).
struct AMVocalCapsuleFace: View {
    let level: CGFloat
    let width: CGFloat
    let height: CGFloat
    let isAdjusting: Bool
    let glyphSize: CGFloat
    var trackOpacity: Double? = nil
    var fillOpacity: Double = 0.94
    var glyphColor: Color? = nil

    private var clampedLevel: CGFloat {
        min(max(level.isFinite ? level : 0, 0), 1)
    }

    var body: some View {
        let fillHeight = height * clampedLevel
        ZStack(alignment: .bottom) {
            Capsule()
                .fill(.white.opacity(trackOpacity ?? (isAdjusting ? 0.30 : 0.22)))
            Rectangle()
                .fill(.white.opacity(fillOpacity))
                .frame(height: max(0, fillHeight))
                .frame(maxWidth: .infinity, alignment: .bottom)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                AMSingGlyph(color: glyphColor ?? .black.opacity(isAdjusting ? 0.82 : 0.68))
                    .frame(width: glyphSize, height: glyphSize)
                    .scaleEffect(isAdjusting ? 1.08 : 1, anchor: .bottom)
            }
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            if isAdjusting && clampedLevel > 0.01 && clampedLevel < 0.99 {
                GeometryReader { g in
                    let y = min(max(g.size.height - fillHeight, 7), g.size.height - 7)
                    Capsule()
                        .fill(.white)
                        .frame(width: width * 0.66, height: 7)
                        .overlay {
                            Capsule().strokeBorder(.black.opacity(0.14), lineWidth: 0.5)
                        }
                        .shadow(color: .white.opacity(0.55), radius: 6)
                        .position(x: g.size.width / 2, y: y)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .frame(width: width, height: height)
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .strokeBorder(.white.opacity(isAdjusting ? 0.55 : 0), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - KTV / Selfie Sing capsule (existing direct-drag behaviour, restyled)

/// The Apple Music Sing vocal capsule for KTV's right rail and Selfie Sing:
/// the old 54pt glass pill is replaced by the AM-proportioned flat capsule
/// (about 0.41 width/height ratio, flat translucent track, bottom-up white
/// fill, dark Sing glyph at the bottom). Drag anywhere on the pill to set how
/// much original singer stays in the mix; the fill tracks the finger
/// continuously and applies live through `player.vocalLevel`. Just the bar —
/// no frame around it, no percentage text above it.
struct VocalLevelCapsule: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false
    var height: CGFloat = 116

    init(height: CGFloat = 116) {
        self.height = height
    }

    private var capsuleWidth: CGFloat {
        min(54, max(34, height * 0.41))
    }

    private var level: CGFloat {
        CGFloat(min(max(player.vocalLevel, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            let h = max(1, geo.size.height)
            AMVocalCapsuleFace(level: level,
                               width: geo.size.width,
                               height: geo.size.height,
                               isAdjusting: isDragging,
                               glyphSize: min(24, geo.size.width * 0.58))
                .contentShape(Capsule())
                // High-priority, zero-distance drag: once the capsule is
                // touched, the finger owns this pill and can never leak into
                // the lyric scroll, track swipe or scrubber underneath.
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if !isDragging { isDragging = true }
                            let raw = 1 - value.location.y / h
                            player.vocalLevel = Float(min(1, max(0, raw)))
                        }
                        .onEnded { value in
                            let raw = 1 - value.location.y / h
                            player.vocalLevel = Float(min(1, max(0, raw)))
                            isDragging = false
                        }
                )
        }
        .frame(width: capsuleWidth, height: height)
        .scaleEffect(isDragging && !reduceMotion ? 1.045 : 1, anchor: .bottom)
        .animation(reduceMotion ? nil
            : .spring(response: 0.32, dampingFraction: 0.74), value: isDragging)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("原唱人声大小")
        .accessibilityValue("\(Int((level * 100).rounded()))%")
        .accessibilityHint("上下拖动调节原唱人声，松手保留当前值")
        .accessibilityAdjustableAction { direction in
            let step: Float = 0.05
            switch direction {
            case .increment: player.vocalLevel = min(1, player.vocalLevel + step)
            case .decrement: player.vocalLevel = max(0, player.vocalLevel - step)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("lyricsVocalSlider")
    }
}


/// Standalone 降低人声 sheet from the … menu: just the capsule, AM-style,
/// over a dimmed backdrop. The song keeps playing behind it.
struct VocalLevelSheet: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 28) {
            VocalLevelCapsule(height: 220)
                .environmentObject(player)
            Button("完成") { dismiss() }
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .padding(.vertical, 10)
                .background(.white.opacity(0.16), in: Capsule())
                .contentShape(Capsule())
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.92))
        .environment(\.colorScheme, .dark)
        #if os(iOS)
        .presentationDetents([.height(420)])
        .presentationDragIndicator(.visible)
        #endif
    }
}

// MARK: - Lyrics-page AM vocal control (single tap vs long press + adjust)

#if os(iOS)
/// Apple Music-style Sing control for the portrait lyrics page.
///
/// Two strictly separate gesture paths:
/// - **Single tap**: toggles between the compact AM mic button and the AM
///   vertical capsule (the existing Coda open/close 伴唱 logic). It toggles on
///   finger-up with no wait for the long-press threshold, never scales the
///   control and never changes `player.vocalLevel`.
/// - **Long press** (0.40 s, movement allowance 12 pt): after recognition the
///   control opens (if needed) and smoothly enlarges in place — capsule
///   thickens from 38→46 pt, glyph and handle grow, rim highlights — emits at
///   most one light haptic, then continues tracking the same finger
///   relatively around the level captured at recognition. Releasing shrinks
///   back to the compact capsule and never fires a second single-tap toggle.
///
/// Cancellation (finger leaving the press allowance before recognition,
/// system gesture cancellation, incoming call/background, track change,
/// controls collapse, artwork page, leaving lyrics/KTV, VoiceOver focus loss)
/// collapses the enlarged state without applying a tap; the level already
/// dragged stays (same as releasing). No timers, display links or polling:
/// recognition uses SwiftUI's `LongPressGesture` and updates only run in
/// gesture callbacks, and playback/lyrics rendering stay untouched.
struct LyricsVocalControl: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @Binding var isOpen: Bool
    /// Parent bumps this on controls collapse, track change, background,
    /// artwork page, panel change, KTV switch, etc.
    let resetToken: Int
    /// True when vocal has been pulled below the original mix.
    let isSingingActive: Bool
    var onInteraction: () -> Void = {}

    // 0.40 s sits in the requested 0.35–0.45 s window: long enough that a
    // normal tap never trips it, short enough that the capsule reacts while
    // the finger is still down.
    static let longPressDuration: Double = 0.40
    private let exitDistance: CGFloat = 12
    private let adjustTravel: CGFloat = 96

    @State private var pressActive = false
    @State private var longPressFired = false
    @State private var movedTooFar = false
    @State private var gestureSuppressed = false
    @State private var isAdjusting = false
    @State private var isDragAdjusting = false
    @State private var pressStartLevel: Float = 1
    @State private var pressStartY: CGFloat = 0
    @State private var adjustStartLevel: Float = 1
    @State private var adjustStartY: CGFloat = 0
    @State private var lastGlobalLocation: CGPoint = .zero
    @GestureState private var gestureActive = false

    private var level: CGFloat {
        CGFloat(min(max(player.vocalLevel, 0), 1))
    }

    private var motionDisabled: Bool {
        reduceMotion
    }

    private var interactionAnimation: Animation? {
        if motionDisabled { return nil }
        // AM's capsule grows out of the mic disc rather than swapping
        // views: a slightly longer, softer spring lets the height, fill
        // and glyph travel together without the old stiff pop.
        return .spring(response: 0.46, dampingFraction: 0.82)
    }

    private var adjustAnimation: Animation? {
        if motionDisabled { return nil }
        return .spring(response: 0.36, dampingFraction: 0.86)
    }

    var body: some View {
        // One persistent capsule morphs between the mic disc and the
        // expanded Sing bar. Keeping a single face (instead of swapping
        // two views with transitions) is what makes the AM motion read
        // as liquid growth rather than a stiff crossfade.
        AMVocalCapsuleFace(
            level: level,
            width: isAdjusting ? 46 : 38,
            height: isOpen ? (isAdjusting ? 104 : 96) : 38,
            isAdjusting: isAdjusting || isDragAdjusting,
            glyphSize: isAdjusting ? 25 : 22,
            trackOpacity: isOpen ? nil : (isSingingActive ? 0.30 : 0.20),
            fillOpacity: isOpen ? 0.94 : 0,
            glyphColor: isOpen
                ? .black.opacity(isAdjusting || isDragAdjusting ? 0.82 : 0.68)
                : .white.opacity(isSingingActive ? 1 : 0.92))
            .opacity(pressActive && !isOpen && !longPressFired ? 0.82 : 1)
            .scaleEffect(pressActive && !isOpen && !longPressFired && !motionDisabled ? 0.96 : 1,
                         anchor: .bottom)
        // Closed: 44pt hit target. Open: 96pt layout height anchored at the
        // bottom, so callers bottom-aligned (floater stack and split footer)
        // grow only upward and never move the button, lyrics or scrubber.
        .frame(width: 44, height: isOpen ? 96 : 44, alignment: .bottom)
        .animation(interactionAnimation, value: isOpen)
        .animation(adjustAnimation, value: isAdjusting)
        .animation(adjustAnimation, value: isDragAdjusting)
        .animation(adjustAnimation, value: pressActive)
        .contentShape(Rectangle())
        .highPriorityGesture(controlGesture)
        .onChange(of: gestureActive) { active in
            if !active {
                if gestureSuppressed { gestureSuppressed = false }
                if pressActive || longPressFired || movedTooFar || isAdjusting || isDragAdjusting {
                    finishPress()
                }
            }
        }
        .onChange(of: resetToken) { _ in cancelInteraction() }
        .onChange(of: isOpen) { open in
            if !open { cancelInteraction() }
        }
        .onChange(of: player.currentTrack?.id) { _ in cancelInteraction() }
        .onChange(of: scenePhase) { phase in
            if phase != .active { cancelInteraction() }
        }
        .onDisappear { cancelInteraction() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("伴唱人声调节")
        .accessibilityValue(accessibilityValueText)
        .accessibilityHint(isOpen
            ? "上下拖动调节原唱人声；轻点收起；长按放大后拖动调节，松手保留当前值"
            : "轻点展开；长按后上下拖动调节原唱人声，松手保留当前值")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isSingingActive ? .isSelected : [])
        .accessibilityAdjustableAction { direction in
            let step: Float = 0.05
            switch direction {
            case .increment: player.vocalLevel = min(1, player.vocalLevel + step)
            case .decrement: player.vocalLevel = max(0, player.vocalLevel - step)
            @unknown default: break
            }
            onInteraction()
        }
        .accessibilityIdentifier(isOpen ? "lyricsVocalSlider" : "lyricsVocalButton")
    }

    private var accessibilityValueText: String {
        let percent = Int((level * 100).rounded())
        let state = isOpen ? "已展开" : "已收起"
        let singing = isSingingActive ? "伴唱生效" : "原唱完整"
        return "\(state)，\(singing)，原唱人声\(percent)%"
    }

    private var controlGesture: some Gesture {
        let drag = DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !gestureSuppressed else { return }
                if isAdjusting || isDragAdjusting {
                    lastGlobalLocation = value.location
                    updateLevel(atY: value.location.y)
                    return
                }
                if !pressActive {
                    pressActive = true
                    movedTooFar = false
                    longPressFired = false
                    pressStartLevel = player.vocalLevel
                    pressStartY = value.startLocation.y
                }
                lastGlobalLocation = value.location
                // Once the capsule is open (single tap), dragging on it
                // adjusts directly — no long press required. The first
                // few points are a dead zone so a tap-to-close never
                // nudges the level; past it the fill follows the finger
                // relative to where the touch began.
                if isOpen && abs(value.translation.height) > 5 {
                    adjustStartLevel = pressStartLevel
                    adjustStartY = pressStartY
                    withAnimation(adjustAnimation) { isDragAdjusting = true }
                    onInteraction()
                    updateLevel(atY: value.location.y)
                    return
                }
                if !longPressFired {
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if (dx * dx + dy * dy).squareRoot() > exitDistance { movedTooFar = true }
                }
            }
            .onEnded { value in
                if gestureSuppressed {
                    gestureSuppressed = false
                    return
                }
                if isAdjusting || isDragAdjusting {
                    lastGlobalLocation = value.location
                    updateLevel(atY: value.location.y)
                } else if pressActive && !longPressFired && !movedTooFar {
                    toggleOpen()
                }
                finishPress()
            }

        let longPress = LongPressGesture(minimumDuration: Self.longPressDuration,
                                         maximumDistance: exitDistance)
            .onEnded { _ in
                guard pressActive, !gestureSuppressed, !movedTooFar, !longPressFired,
                      !isDragAdjusting else { return }
                longPressFired = true
                adjustStartLevel = player.vocalLevel
                adjustStartY = lastGlobalLocation.y
                onInteraction()
                #if os(iOS)
                // At most one light haptic at recognition; never on tap, never
                // repeating while the finger drags.
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
                withAnimation(adjustAnimation) {
                    if !isOpen { isOpen = true }
                    isAdjusting = true
                }
            }

        return drag.simultaneously(with: longPress)
    }

    private func updateLevel(atY y: CGFloat) {
        guard adjustTravel > 0 else { return }
        let delta = Float(-(y - adjustStartY) / adjustTravel)
        player.vocalLevel = min(1, max(0, adjustStartLevel + delta))
    }

    private func toggleOpen() {
        let next = !isOpen
        withAnimation(interactionAnimation) { isOpen = next }
        onInteraction()
    }

    private func finishPress() {
        let wasAdjusting = isAdjusting || isDragAdjusting
        pressActive = false
        longPressFired = false
        movedTooFar = false
        if wasAdjusting {
            withAnimation(adjustAnimation) {
                isAdjusting = false
                isDragAdjusting = false
            }
        }
    }

    private func cancelInteraction() {
        // A reset can arrive while the finger is still down (track change,
        // background, controls collapsing). Suppress the rest of that gesture
        // so its eventual finger-up cannot toggle or seek; the next touch is
        // accepted normally once `gestureActive` drops to false.
        if gestureActive { gestureSuppressed = true }
        finishPress()
    }
}
#endif
