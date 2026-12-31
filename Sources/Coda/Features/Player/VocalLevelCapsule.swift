import SwiftUI

/// The Apple Music Sing vocal capsule: a vertical pill, white fill up to
/// the current level, mic glyph at the bottom. Drag to set how much of
/// the original singer stays in the mix; applies live in the render path.
/// Just the bar — no frame around it, no percentage text above it.
struct VocalLevelCapsule: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDragging = false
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
            Image(systemName: "music.mic")
                .font(.system(size: 19, weight: .semibold))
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
                    isDragging = true
                    let level = 1 - value.location.y / height
                    player.vocalLevel = Float(min(1, max(0, level)))
                }
                .onEnded { _ in isDragging = false }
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
                    .fill(Color.white.opacity(isDragging ? 0.88 : 0.76))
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
            if expanded {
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
                ZStack {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 17, weight: .bold))
                    // AM Sing's sparkle at the mic's upper right.
                    Image(systemName: "sparkle")
                        .font(.system(size: 8, weight: .bold))
                        .offset(x: 10, y: -10)
                }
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
                if expanded {
                    isDragging = true
                    applyDrag(locationY: value.location.y)
                }
            }
            .onEnded { value in
                let moved = hypot(value.translation.width, value.translation.height)
                onInteract()
                if !expanded {
                    if moved < 10 {
                        withAnimation(spring) { expanded = true }
                    }
                } else if moved < 10 && value.location.y > height - 44 {
                    // Tap the mic at the capsule's foot: shrink back to the circle.
                    withAnimation(reduceMotion ? nil
                        : .spring(response: 0.30, dampingFraction: 0.84)) { expanded = false }
                } else {
                    applyDrag(locationY: value.location.y)
                }
                isDragging = false
                overscroll = 0
                scheduleAutoCollapse()
            }
    }

    private func applyDrag(locationY: CGFloat) {
        let unclamped = 1 - locationY / max(height, 1)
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
