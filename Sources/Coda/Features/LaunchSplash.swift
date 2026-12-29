import SwiftUI

/// Branded launch transition: the app icon's sound bars equalizing on
/// black (white in light mode) while the first data loads, then a
/// smooth fade into the home page. It covers the cold-start sequence
/// that used to flash black → 「无内容」 → skeletons → content.
struct LaunchSplashView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dancing = false
    @State private var shown = false

    private let barHeights: [CGFloat] = [26, 44, 62, 44, 26]
    private let barDelays: [Double] = [0, 0.12, 0.24, 0.12, 0]

    var body: some View {
        ZStack {
            (colorScheme == .dark ? Color.black : Color.white)
                .ignoresSafeArea()
            VStack(spacing: 22) {
                HStack(alignment: .center, spacing: 7) {
                    ForEach(Array(barHeights.enumerated()), id: \.offset) { index, height in
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .frame(width: 9, height: height)
                            .scaleEffect(y: dancing && !reduceMotion ? 0.45 : 1, anchor: .center)
                            .animation(reduceMotion ? nil
                                       : .easeInOut(duration: 0.55)
                                           .repeatForever(autoreverses: true)
                                           .delay(barDelays[index]),
                                       value: dancing)
                    }
                }
                .frame(height: 64)
                Text("CHE Music")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                    .opacity(shown ? 1 : 0)
                    .offset(y: shown ? 0 : 8)
            }
            .scaleEffect(shown ? 1 : 0.94)
            .opacity(shown ? 1 : 0)
        }
        .onAppear {
            dancing = true
            withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) { shown = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("CHE Music 正在加载")
    }
}
