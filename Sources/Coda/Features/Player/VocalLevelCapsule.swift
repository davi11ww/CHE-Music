import SwiftUI

/// The Apple Music Sing vocal capsule: a vertical pill, white fill up to
/// the current level, mic glyph at the bottom. Drag to set how much of
/// the original singer stays in the mix; applies live in the render path.
struct VocalLevelCapsule: View {
    @EnvironmentObject private var player: PlayerService
    var height: CGFloat = 116

    var body: some View {
        VStack(spacing: 6) {
            Text("\(Int((player.vocalLevel * 100).rounded()))%")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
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
                    .padding(.bottom, 13)
            }
            .frame(width: 54, height: height)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let level = 1 - value.location.y / height
                        player.vocalLevel = Float(min(1, max(0, level)))
                    }
            )
            .accessibilityLabel("原唱人声大小")
            .accessibilityValue("\(Int((player.vocalLevel * 100).rounded()))%")
        }
    }
}

/// Standalone 降低人声 sheet from the … menu: just the capsule, AM-style,
/// over a dimmed backdrop. The song keeps playing behind it.
struct VocalLevelSheet: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            Text("降低人声")
                .font(.headline)
                .foregroundStyle(.white)
            VocalLevelCapsule(height: 220)
                .environmentObject(player)
            Text("拖动调节原唱人声大小，100% 为原曲")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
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
        .presentationDetents([.height(460)])
        .presentationDragIndicator(.visible)
        #endif
    }
}
