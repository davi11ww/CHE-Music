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
                .fill(.white)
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
