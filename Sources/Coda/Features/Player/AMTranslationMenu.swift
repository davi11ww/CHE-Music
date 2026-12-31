import SwiftUI

// No #if os(iOS) gate (the Doubao original had one): `NowPlayingView`
// references the translation control outside its iOS-only sections, so
// this file must also compile for macOS. Everything here is plain
// SwiftUI + the shared AMTranslationGlyph.

/// AM-style glass secondary menu anchored above the bottom-left translation
/// circle. It only exposes data the app already has:
/// - pronunciation / romaji (`settings.lyricsAnnotation`, enabled when the
///   caller passes `hasPronunciation`),
/// - lyrics translation (`settings.showLyricsTranslation`, enabled when the
///   caller passes `hasTranslation`).
///
/// No language picker is invented: Coda has a single preferred translation
/// language (`zh-Hans`) and no per-song language selection data. Extracted
/// from the Doubao build-234 patch (`AMTranslationMenu`), which build 246
/// never landed — 246 instead inlined a `compatGlass` menu in
/// `NowPlayingView` whose rows render white-on-glass with no dark backing,
/// so over a light backdrop the opened menu reads as nothing there. This
/// component carries its own material + dark tint, so it is visible over
/// any artwork, and the card's filled background blocks tap-through to the
/// dismiss layer / lyrics underneath.
struct AMTranslationMenu: View {
    let hasTranslation: Bool
    let translationOn: Bool
    let hasPronunciation: Bool
    let pronunciationOn: Bool
    let onTogglePronunciation: () -> Void
    let onToggleTranslation: () -> Void

    static let width: CGFloat = 238
    static let height: CGFloat = 104

    var body: some View {
        VStack(spacing: 2) {
            row(
                title: pronunciationOn ? "隐藏发音" : "显示发音",
                isOn: pronunciationOn,
                enabled: hasPronunciation,
                identifier: "lyricsPronunciationMenuItem",
                accessibilityLabel: pronunciationOn ? "隐藏发音" : "显示发音",
                action: onTogglePronunciation
            ) {
                Image(systemName: "textformat.abc")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 22, height: 20)
            }
            row(
                title: translationOn ? "隐藏翻译" : "显示翻译",
                isOn: translationOn,
                enabled: hasTranslation,
                identifier: "lyricsTranslationMenuItem",
                accessibilityLabel: translationOn ? "隐藏翻译" : "显示翻译",
                action: onToggleTranslation
            ) {
                AMTranslationGlyph(ink: .white.opacity(0.94))
                    .frame(width: 22, height: 20)
            }
        }
        .padding(6)
        .frame(width: Self.width)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.34))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.34), radius: 18, x: 0, y: 8)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lyricsTranslationMenu")
    }

    private func row<Icon: View>(
        title: String,
        isOn: Bool,
        enabled: Bool,
        identifier: String,
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                icon()
                    .foregroundStyle(.white.opacity(0.94))
                    .frame(width: 22, height: 20)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 45)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(isOn ? 0.13 : 0))
            }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(AMTranslationMenuRowButtonStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.36)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(enabled ? (isOn ? "已开启" : "已关闭") : "不可用")
        .accessibilityHint(enabled ? "轻点切换" : "当前歌曲没有可用的数据")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
        .accessibilityIdentifier(identifier)
    }
}

private struct AMTranslationMenuRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The whole bottom-left translation control: the A/文 circle morphs into
/// the glass secondary menu (anchored bottom-leading, growing up and right,
/// circle gone while open) and shrinks back on close. Choosing a row calls
/// the toggle and closes the menu; tapping outside is the parent's dismiss
/// layer (it must sit *below* this control in z-order, or it eats the row
/// taps and the menu appears to do nothing).
///
/// Self-contained on purpose: build 246 split this across
/// `lyricsTranslationCircleButton` / `translationGlassMenu` /
/// `translationMenuRow` in `NowPlayingView`, with the circle using the
/// `.pressable` pulse style and the menu relying on `compatGlass` alone.
/// Here the circle is a plain button with an explicit 44pt circular hit
/// shape (per the iOS 16 icon-button rule in AGENTS.md) and the menu is
/// `AMTranslationMenu` with its own dark-backed material.
///
/// The caller decides visibility: show it when the song has translation
/// *or* pronunciation data, not translation alone, or pronunciation-only
/// songs lose the menu entry entirely.
struct AMTranslationControl: View {
    @Binding var isMenuOpen: Bool
    let hasTranslation: Bool
    let translationOn: Bool
    let hasPronunciation: Bool
    let pronunciationOn: Bool
    let onTogglePronunciation: () -> Void
    let onToggleTranslation: () -> Void
    var onInteraction: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var menuAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82)
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if isMenuOpen {
                AMTranslationMenu(
                    hasTranslation: hasTranslation,
                    translationOn: translationOn,
                    hasPronunciation: hasPronunciation,
                    pronunciationOn: pronunciationOn,
                    onTogglePronunciation: {
                        onTogglePronunciation()
                        closeMenu()
                    },
                    onToggleTranslation: {
                        onToggleTranslation()
                        closeMenu()
                    })
                    .transition(.scale(scale: 0.18, anchor: .bottomLeading)
                        .combined(with: .opacity))
            } else {
                circleButton
                    .transition(.scale(scale: 0.6, anchor: .bottomLeading)
                        .combined(with: .opacity))
            }
        }
        .animation(menuAnimation, value: isMenuOpen)
        .animation(reduceMotion ? nil
            : .spring(response: 0.34, dampingFraction: 0.82),
                   value: translationOn)
    }

    private var circleButton: some View {
        Button {
            withAnimation(menuAnimation) { isMenuOpen = true }
            onInteraction()
        } label: {
            ZStack {
                Circle()
                    .fill(.white.opacity(translationOn ? 0.92 : 0.20))
                AMTranslationGlyph(
                    ink: translationOn ? .black.opacity(0.82) : .white.opacity(0.92))
                    .frame(width: 24, height: 24)
            }
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("歌词翻译")
        .accessibilityValue(translationOn ? "已显示" : "已隐藏")
        .accessibilityHint("展开翻译菜单")
        .accessibilityAddTraits(translationOn ? [.isSelected] : [])
        .accessibilityIdentifier("iPadLyricsTranslationButton")
    }

    private func closeMenu() {
        withAnimation(reduceMotion ? nil
            : .spring(response: 0.36, dampingFraction: 0.86)) {
            isMenuOpen = false
        }
        onInteraction()
    }
}
