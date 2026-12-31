import SwiftUI

/// The Apple Music Sing vocal capsule: a vertical pill, white fill up to
/// the current level, mic glyph at the bottom. Drag to set how much of
/// the original singer stays in the mix; applies live in the render path.
/// Just the bar — no frame around it, no percentage text above it.
struct VocalLevelCapsule: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false
    @State private var dragStartLevel: Float?
    var height: CGFloat = 116

    var body: some View {
        ZStack(alignment: .bottom) {
            Capsule()
                .fill(.white.opacity(0.28))
            Capsule()
                .fill(.white.opacity(isDragging ? 0.92 : 0.80))
                .frame(height: max(52, height * CGFloat(player.vocalLevel)))
                .animation(.spring(response: 0.3, dampingFraction: 0.85),
                           value: player.vocalLevel)
            AMSingMicGlyph()
                .frame(width: 26, height: 26)
                .foregroundStyle(player.vocalLevel > 0.12 ? .black.opacity(0.65) : .white.opacity(0.85))
                .scaleEffect(isDragging && !reduceMotion ? 1.22 : 1)
                .offset(y: isDragging && !reduceMotion ? -3 : 0)
                .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.55), value: isDragging)
                .padding(.bottom, 13)
        }
        .frame(width: 54, height: height)
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        // The capsule swells slightly under the finger and springs back
        // on release; the fill itself already springs to the level.
        .scaleEffect(isDragging && !reduceMotion ? 1.06 : 1)
        .animation(reduceMotion ? nil
            : .spring(response: 0.35, dampingFraction: 0.65), value: isDragging)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    // Relative drag only: a plain tap must never jump the
                    // level to the tap position (that muted the vocal).
                    if dragStartLevel == nil { dragStartLevel = player.vocalLevel }
                    guard abs(value.translation.height) > 6 else { return }
                    isDragging = true
                    let travel = max(height - 44, 40)
                    let level = (dragStartLevel ?? 1)
                        - Float(value.translation.height / travel)
                    player.vocalLevel = min(1, max(0, level))
                }
                .onEnded { _ in
                    isDragging = false
                    dragStartLevel = nil
                }
        )
        .accessibilityLabel("原唱人声大小")
        .accessibilityValue("\(Int((player.vocalLevel * 100).rounded()))%")
    }
}


/// Apple Music Sing control as ONE persistent glass shape (the approach
/// chenqi92/primuse uses in NowPlayingLyricsQuickControls, AGPL-3.0 like
/// this app): the 44pt mic circle itself stretches into the vertical
/// vocal capsule and shrinks back — no second view appearing above a
/// button. Dragging widens/tallens the capsule, brightens the fill and
/// rubber-bands past the ends; the mic glyph stays anchored at the
/// bottom and is masked dark where the white fill covers it.
struct VocalMorphControl: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var expanded: Bool
    var onInteract: () -> Void = {}

    @Namespace private var glassNamespace
    @State private var isDragging = false
    @State private var isPressing = false
    @State private var dragStartLevel: Float?
    @State private var overscroll: CGFloat = 0
    @State private var collapseTask: Task<Void, Never>?

    private var level: CGFloat { CGFloat(min(1, max(0, player.vocalLevel))) }
    private var width: CGFloat { expanded ? (isDragging ? 52 : 46) : 44 }
    private var height: CGFloat { expanded ? 184 + (isDragging ? 6 : 0) : 44 }
    private var spring: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.78)
    }

    var body: some View {
        let shape = Capsule(style: .continuous)
        let stretch = min(abs(overscroll) / 14, 1)
        ZStack(alignment: .bottom) {
            if expanded {
                Color.white.opacity(0.08)
                Rectangle()
                    .fill(Color.white.opacity(isDragging ? 0.92 : 0.80))
                    .frame(height: max(0, height * level))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else if level < 0.999 {
                // Collapsed but reduced: AM keeps the level visible as a
                // white fill inside the small pill/circle.
                Rectangle()
                    .fill(Color.white.opacity(0.80))
                    .frame(height: max(0, height * level))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            micGlyph
        }
        .frame(width: width, height: height, alignment: .bottom)
        .clipShape(shape)
        .compatGlass(interactive: true, in: shape)
        .compatGlassEffectID("lyrics.quick.sing", in: glassNamespace)
        .shadow(color: .black.opacity(0.30), radius: 10, y: 3)
        .scaleEffect(x: expanded && !reduceMotion ? 1 - stretch * 0.055 : 1,
                     y: expanded && !reduceMotion ? 1 + stretch * 0.085 : 1,
                     anchor: overscroll >= 0 ? .bottom : .top)
        .scaleEffect(isPressing && !expanded && !reduceMotion ? 0.92 : 1)
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72),
                   value: isPressing)
        .animation(spring, value: expanded)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.76),
                   value: isDragging)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.74),
                   value: overscroll == 0)
        .contentShape(shape)
        .gesture(dragGesture)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(expanded || player.vocalLevel < 0.999 ? .isSelected : [])
        .accessibilityLabel(expanded ? "原唱人声大小" : "伴唱人声调节")
        .accessibilityValue("\(Int((player.vocalLevel * 100).rounded()))%")
        .accessibilityHint(expanded ? "上下拖动调节，点话筒收起" : "点按展开人声滑杆")
        .accessibilityIdentifier("lyricsVocalButton")
        .accessibilityAdjustableAction { direction in
            let step: Float = direction == .increment ? 0.1 : -0.1
            player.vocalLevel = min(1, max(0, player.vocalLevel + step))
            onInteract()
        }
        .accessibilityAction {
            onInteract()
            withAnimation(spring) { expanded.toggle() }
            scheduleAutoCollapse()
        }
        .onDisappear { collapseTask?.cancel() }
    }

    /// Mic anchored in the bottom 44pt in both states, so it rides the
    /// morph instead of swapping views. Expanded: white glyph, with a
    /// dark copy masked to the fill height (AM's two-tone look), and a
    /// speaker-slash at zero like AM/Primuse.
    private var micGlyph: some View {
        ZStack(alignment: .bottom) {
            glyph(dark: false)
            if expanded || level < 0.999 {
                glyph(dark: true)
                    .mask(alignment: .bottom) {
                        Rectangle().frame(height: max(0, height * level))
                    }
            }
        }
        .frame(width: width, height: height, alignment: .bottom)
        .allowsHitTesting(false)
    }

    private func glyph(dark: Bool) -> some View {
        let ink: Color = dark ? .black.opacity(0.72)
            : .white.opacity(expanded || player.vocalLevel < 0.999 ? 1 : 0.85)
        return Group {
            if expanded && level <= 0.02 {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 16, weight: .semibold))
            } else {
                AMSingMicGlyph()
                    .frame(width: 27, height: 27)
            }
        }
        .foregroundStyle(ink)
        .scaleEffect(isDragging && !reduceMotion ? 1.14 : 1)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.55),
                   value: isDragging)
        .frame(width: 44, height: 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onInteract()
                collapseTask?.cancel()
                isPressing = true
                if dragStartLevel == nil { dragStartLevel = player.vocalLevel }
                // AM interaction: a tap only expands/collapses and NEVER
                // changes the level. Only a real drag (>6pt) moves it,
                // relative to where the finger started — the old
                // absolute-position mapping muted the vocal on a tap
                // near the bottom of the capsule.
                guard abs(value.translation.height) > 6 else { return }
                if !expanded {
                    withAnimation(spring) { expanded = true }
                }
                isDragging = true
                applyDrag(translationHeight: value.translation.height)
            }
            .onEnded { value in
                let moved = hypot(value.translation.width, value.translation.height)
                onInteract()
                isPressing = false
                if moved < 10 {
                    // Pure tap: toggle only, level untouched.
                    withAnimation(spring) { expanded.toggle() }
                } else if expanded {
                    applyDrag(translationHeight: value.translation.height)
                }
                isDragging = false
                dragStartLevel = nil
                overscroll = 0
                scheduleAutoCollapse()
            }
    }

    private func applyDrag(translationHeight: CGFloat) {
        let travel: CGFloat = 140  // expanded height minus mic foot
        let unclamped = CGFloat(dragStartLevel ?? player.vocalLevel)
            - translationHeight / travel
        player.vocalLevel = Float(min(1, max(0, unclamped)))
        // Jelly overscroll past either end, damped like Primuse's.
        if unclamped > 1 {
            overscroll = 14 * (1 - exp(-(unclamped - 1) * 1.6))
        } else if unclamped < 0 {
            overscroll = -14 * (1 - exp(unclamped * 1.6))
        } else {
            overscroll = 0
        }
    }

    private func scheduleAutoCollapse() {
        collapseTask?.cancel()
        guard expanded else { return }
        collapseTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, expanded, !isDragging else { return }
            withAnimation(spring) { expanded = false }
        }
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

/// Apple Music Sing mic, redrawn: a diagonal handheld mic (head at the
/// upper right with its band, tapered handle to the lower left) flanked
/// by two four-point sparkles. Drawn as vector shapes so it stays crisp
/// at 44pt instead of the stock vertical `mic.fill`.
struct AMSingMicGlyph: View {
    var body: some View {
        Canvas { context, size in
            let u = min(size.width, size.height) / 28
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * u, y: y * u)
            }
            // Sparkles: four-point stars, upper-left and lower-right.
            for (cx, cy, r) in [(7.5, 9.0, 3.4), (19.5, 21.5, 2.8)] {
                var star = Path()
                star.move(to: pt(cx, cy - r))
                star.addQuadCurve(to: pt(cx + r, cy), control: pt(cx, cy))
                star.addQuadCurve(to: pt(cx, cy + r), control: pt(cx, cy))
                star.addQuadCurve(to: pt(cx - r, cy), control: pt(cx, cy))
                star.addQuadCurve(to: pt(cx, cy - r), control: pt(cx, cy))
                context.fill(star, with: .foreground)
            }
            // Handle: tapered shaft from lower-left up to the head.
            var handle = Path()
            handle.move(to: pt(5.2, 24.6))
            handle.addLine(to: pt(15.4, 14.4))
            handle.addLine(to: pt(18.0, 17.0))
            handle.addLine(to: pt(7.8, 27.2))
            handle.closeSubpath()
            context.fill(handle, with: .foreground)
            // Hollow core line down the handle, as in AM's glyph.
            var core = Path()
            core.move(to: pt(7.6, 24.2))
            core.addLine(to: pt(16.2, 15.6))
            context.stroke(core, with: .foreground,
                           style: StrokeStyle(lineWidth: 1.1 * u, lineCap: .round))
            // Head: tilted capsule at the upper right.
            let headRect = CGRect(x: 14.6 * u, y: 2.2 * u,
                                  width: 9.6 * u, height: 13.2 * u)
            var head = Path(roundedRect: headRect, cornerRadius: 4.8 * u)
            head = head.applying(CGAffineTransform(translationX: -19.4 * u, y: -8.8 * u)
                .concatenating(CGAffineTransform(rotationAngle: .pi / 4))
                .concatenating(CGAffineTransform(translationX: 19.4 * u, y: 8.8 * u)))
            context.fill(head, with: .foreground)
            // Band across the head, knocked out in the paper colour by
            // stroking with the background-blend trick: a thin line in
            // the current foreground at reduced opacity reads as the
            // groove on both white fill and glass.
            var band = Path()
            band.move(to: pt(16.8, 6.4))
            band.addLine(to: pt(23.2, 12.8))
            context.stroke(band, with: .color(.black.opacity(0.28)),
                           style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round))
        }
    }
}

/// Apple Music translation glyph, redrawn: two overlapping speech
/// bubbles — an outlined bubble with "A" behind, a solid bubble with
/// "文" in front, each with its little tail. `ink` draws the bubbles,
/// `paper` is the circle colour showing through the front letter.
struct AMTranslationGlyph: View {
    var ink: Color
    var paper: Color

    var body: some View {
        ZStack {
            bubble(offset: CGSize(width: -4.5, height: -3), solid: false)
            Text("A")
                .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                .foregroundStyle(ink)
                .offset(x: -4.5, y: -3.5)
            bubble(offset: CGSize(width: 4.5, height: 3), solid: true)
            Text("文")
                .font(.system(size: 9.5, weight: .heavy))
                .foregroundStyle(paper)
                .offset(x: 4.5, y: 2.5)
        }
        .frame(width: 30, height: 24)
    }

    private func bubble(offset: CGSize, solid: Bool) -> some View {
        SpeechBubbleShape()
            .fill(solid ? ink : Color.clear)
            .overlay {
                if !solid {
                    SpeechBubbleShape()
                        .stroke(ink, lineWidth: 1.9)
                }
            }
            .frame(width: 17, height: 15)
            .offset(offset)
    }
}

/// Rounded speech bubble with a tail dropping from its lower-left.
struct SpeechBubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r: CGFloat = 4.5
        let body = CGRect(x: rect.minX, y: rect.minY,
                          width: rect.width, height: rect.height - 3.5)
        path.addRoundedRect(in: body, cornerSize: CGSize(width: r, height: r),
                            style: .continuous)
        var tail = Path()
        tail.move(to: CGPoint(x: rect.minX + 3.5, y: body.maxY - 1))
        tail.addLine(to: CGPoint(x: rect.minX + 3.5, y: rect.maxY))
        tail.addLine(to: CGPoint(x: rect.minX + 8.5, y: body.maxY - 1))
        tail.closeSubpath()
        path.addPath(tail)
        return path
    }
}
