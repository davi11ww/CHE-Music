import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The served-quality badge under the scrubber. Tapping it opens 音源优选,
/// where the quality preference, the platform's tiers and every custom
/// source's answers live together. While AutoMix hands over to the next
/// song, the badge gives way to MeloX's 混音中 status pill.
struct NowPlayingQualityControl: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var autoMix = PlayerService.shared.autoMixStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// Bloom amount: 1 at the bloom peak, settling back to the resting
    /// glow at 0. Retargeting mid-flight is interruptible.
    @State private var glowBloom: CGFloat = 0
    @State private var glowGeneration = 0
    /// Short fade-in on returning to the foreground.
    @State private var glowForegroundFade: Double = 0

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the control available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    /// The unified name alone: the badge is short, and every platform's
    /// tier reads the same here.
    private func qualityTitle(_ quality: AudioQuality) -> String {
        quality.displayName
    }

    private var badgeQuality: AudioQuality? {
        switch player.audioQualityBadgeState {
        case .quality(let level): return AudioQuality(rawValue: level)
        case .externalSource: return currentQuality
        case nil: return nil
        }
    }

    var body: some View {
        ZStack {
            if autoMix.isActive {
                AutoMixStatusPill(status: autoMix)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if !title.isEmpty {
                ZStack {
                    qualityGlow
                    // Keep the trigger separate from the scrubber gesture.
                    qualityButton
                        .id(title + (player.isSwitchingAudioQuality ? "-switching" : ""))
                        .transition(.opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: 4)))
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            fadeGlowIn()
            bloomGlow()
        }
        .onChange(of: title) { _ in bloomGlow() }
        .onChange(of: player.isSwitchingAudioQuality) { switching in
            if !switching { bloomGlow() }
        }
        .onChange(of: autoMix.isActive) { active in
            if !active { bloomGlow() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { fadeGlowIn() }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.85), value: autoMix.isActive)
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.85), value: title)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: player.isSwitchingAudioQuality)
    }

    /// The scrubber row's coordinate space, in which `visibleFrame` is reported.
    static let rowSpace = "nowPlayingScrubberRow"
    /// The overlay slot the badge is centred in at the row's bottom edge.
    static let slotSize = CGSize(width: 148, height: 24)

    /// Artwork accent (colors.accent) for the badge glow; desaturated
    /// locally so the halo never out-shouts the cover.
    var glowColor: Color = .white

    /// The drawn capsule's frame in `rowSpace`, so the scrubber row's finger
    /// fallback can match the visible badge exactly.
    var visibleFrame: Binding<CGRect>? = nil

    /// Opens 音源优选 for the current track; shared with the scrubber row's
    /// finger fallback (see `NowPlayingScrubber`).
    @MainActor static func open(player: PlayerService) {
        // The 混音中 status is not a control: the scrubber row's finger
        // fallback, which still holds the badge's last frame, must not open
        // 音源优选 through it mid-hand-over.
        guard let track = player.currentTrack, !player.isSwitchingAudioQuality,
              !player.autoMixStatus.isActive else { return }
        MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
    }

    /// Constant dual radial glow behind the badge: a tight inner halo
    /// plus a wide soft bloom, both centred on the capsule. It blooms
    /// (scale + opacity) on appear / title change, then settles to its
    /// resting level; under Reduce Motion it only fades.
    private var qualityGlow: some View {
        let base = desaturatedGlowColor
        return ZStack {
            Ellipse()
                .fill(RadialGradient(colors: [base.opacity(0.36), base.opacity(0)],
                                     center: .center, startRadius: 0, endRadius: 59))
                .frame(width: 118, height: 34)
                .scaleEffect(reduceMotion ? 1 : 1 + 0.10 * glowBloom)
            Ellipse()
                .fill(RadialGradient(colors: [base.opacity(0.16), base.opacity(0)],
                                     center: .center, startRadius: 0, endRadius: 74))
                .frame(width: 148, height: 46)
                .scaleEffect(reduceMotion ? 1 : 1 + 0.16 * glowBloom)
                .blur(radius: 6)
        }
        // Layout stays inside the 148x24 slot so the badge never shifts;
        // the ellipses and blur overflow visually, unclipped.
        .frame(width: Self.slotSize.width, height: Self.slotSize.height)
        .opacity((0.82 + 0.18 * Double(glowBloom)) * glowForegroundFade)
        .animation(.easeInOut(duration: 0.45), value: glowColor)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var desaturatedGlowColor: Color {
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(iOS)
        let ok = UIColor(glowColor).getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        #else
        let ok: Bool
        if let rgb = NSColor(glowColor).usingColorSpace(.sRGB) {
            rgb.getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
            ok = true
        } else {
            ok = false
        }
        #endif
        guard ok, h.isFinite, sat.isFinite, b.isFinite else { return .white }
        if sat < 0.08 { return Color(white: 0.96) }
        return Color(hue: h, saturation: min(sat * 0.55, 0.45),
                     brightness: min(max(b, 0.82), 1.0))
    }

    /// Bloom, then settle. A newer trigger bumps the generation, so a
    /// pending settle is dropped and the animation retargets from the
    /// current presentation instead of snapping.
    private func bloomGlow() {
        glowGeneration &+= 1
        let generation = glowGeneration
        withAnimation(reduceMotion ? .easeInOut(duration: 0.22)
                                   : .spring(response: 0.32, dampingFraction: 0.82)) {
            glowBloom = 1
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 220 : 340))
            guard generation == glowGeneration else { return }
            withAnimation(reduceMotion ? .easeInOut(duration: 0.30)
                                       : .spring(response: 0.55, dampingFraction: 0.90)) {
                glowBloom = 0
            }
        }
    }

    private func fadeGlowIn() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { glowForegroundFade = 0.2 }
        withAnimation(.easeOut(duration: 0.4)) { glowForegroundFade = 1 }
    }

    private var qualityButton: some View {
        Button {
            Self.open(player: player)
        } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if let badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white.opacity(0.62))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .fixedSize(horizontal: true, vertical: false)
            // Taps count only on the drawn capsule, not the wider slot.
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.rowSpace)) } action: { frame in
                visibleFrame?.wrappedValue = frame
            }
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.plain)
        .disabled(player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("打开音源优选，选择音质或音源")
        .accessibilityIdentifier("nowPlayingAudioQuality")
    }
}

/// Three flowing strokes identify lossless/high-resolution audio without a
/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}

/// MeloX's AutoMix status: a waveform that keeps pulsing, 混音中, a short
/// progress bar and the percentage, in the quality badge's place.
private struct AutoMixStatusPill: View {
    @ObservedObject var status: AutoMixTransitionStatus

    private var percent: Int { status.percent ?? 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .modifier(AutoMixWaveformPulse())
            Text("混音中")
                .lineLimit(1)
            AutoMixProgressBar(fraction: Double(percent) / 100)
                .frame(width: 30, height: 3)
            Text(verbatim: "\(percent)%")
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Capsule().fill(.white.opacity(0.16)))
        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75) }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, minHeight: 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("nowPlayingAutoMixStatus")
    }

    private var accessibilityValue: String {
        if let title = status.incomingTitle, !title.isEmpty {
            return String(localized: "正在过渡到\(title)，\(percent)%")
        }
        return "\(percent)%"
    }
}

/// A thin track the same on every OS; the system linear `ProgressView`
/// draws differently on macOS and iPadOS 16.
private struct AutoMixProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .animation(.linear(duration: 0.12), value: fraction)
    }
}

/// The waveform's iterative variable-colour pulse (MeloX); on iPadOS 16,
/// which has no symbol effects, a gentle opacity breath stands in.
private struct AutoMixWaveformPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.2), isActive: !reduceMotion)
        } else {
            content
                .opacity(reduceMotion ? 1 : (dimmed ? 0.35 : 1))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dimmed = true }
                }
        }
    }
}
