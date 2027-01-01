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

/// Apple Music Sing glyph, redrawn as one vector path family instead of
/// stacked rotated rectangles: a capsule microphone head with three punched
/// grille slots, a separate collar ring with a real air gap, a tapered handle
/// with a rounded heel, and three concave four-point sparkles.
///
/// Design-space geometry (100×100, rotated 42° clockwise around 50,50):
/// - head 24×38 r12 (true capsule, semicircular ends)
/// - grille slots 16×2.4 r1.2, punched with destinationOut so the glass below shows
/// - collar 17×5.2 r2.6, 3.5pt air gap to head and 2.4pt gap to handle
/// - handle top 13.2 wide → heel 7.2 wide, rounded control point y92
/// - sparkles 29×33 upper-left, 33×39 right-lower, 19×22 below-handle
/// The silhouette keeps the microphone's optical weight balanced against the
/// three sparkles; `sparkleScale` and `micTilt` are animatable morph inputs.
struct AMSingGlyph: View {
    var color: Color = .white
    var sparkleScale: CGFloat = 1
    var micTilt: Angle = .zero

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            guard side > 0.5 else { return }
            var canvas = context
            canvas.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
            canvas.scaleBy(x: side / 100, y: side / 100)

            let spark = min(1.45, max(0.72, sparkleScale.isFinite ? sparkleScale : 1))
            let stars: [(center: CGPoint, rx: CGFloat, ry: CGFloat, rotation: CGFloat)] = [
                (CGPoint(x: 23, y: 27), 14.5, 16.5, -0.16),
                (CGPoint(x: 78, y: 64), 16.5, 19.5, 0.12),
                (CGPoint(x: 51, y: 87), 9.5, 11.0, 0.0),
            ]
            for star in stars {
                let path = Self.sparklePath(center: star.center, rx: star.rx * spark,
                                            ry: star.ry * spark, rotation: star.rotation)
                canvas.fill(path, with: .color(color))
            }

            // Upright microphone centered at (50,50), then laid on the 42° axis.
            var mic = canvas
            mic.translateBy(x: 50, y: 50)
            mic.rotate(by: micTilt)
            mic.rotate(by: .degrees(42))
            mic.translateBy(x: -50, y: -50)

            let head = Path(roundedRect: CGRect(x: 38.0, y: 4.5, width: 24.0, height: 38.0),
                            cornerRadius: 12.0)
            let collar = Path(roundedRect: CGRect(x: 41.5, y: 46.0, width: 17.0, height: 5.2),
                              cornerRadius: 2.6)
            var handle = Path()
            handle.move(to: CGPoint(x: 43.4, y: 53.6))
            handle.addLine(to: CGPoint(x: 56.6, y: 53.6))
            handle.addLine(to: CGPoint(x: 53.6, y: 86.4))
            handle.addQuadCurve(to: CGPoint(x: 46.4, y: 86.4), control: CGPoint(x: 50.0, y: 92.0))
            handle.closeSubpath()

            let slots = [
                Path(roundedRect: CGRect(x: 42.0, y: 14.0, width: 16.0, height: 2.4), cornerRadius: 1.2),
                Path(roundedRect: CGRect(x: 42.0, y: 22.0, width: 16.0, height: 2.4), cornerRadius: 1.2),
                Path(roundedRect: CGRect(x: 42.0, y: 30.0, width: 16.0, height: 2.4), cornerRadius: 1.2),
            ]
            mic.drawLayer { layer in
                layer.fill(head, with: .color(color))
                layer.fill(collar, with: .color(color))
                layer.fill(handle, with: .color(color))
                layer.blendMode = .destinationOut
                for slot in slots {
                    layer.fill(slot, with: .color(.black))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private static func sparklePath(center: CGPoint, rx: CGFloat, ry: CGFloat,
                                    rotation: CGFloat) -> Path {
        let c = CGFloat(cos(Double(rotation)))
        let s = CGFloat(sin(Double(rotation)))
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let px = x * rx
            let py = y * ry
            return CGPoint(x: center.x + px * c - py * s,
                           y: center.y + px * s + py * c)
        }
        let top = point(0, -1)
        let right = point(1, 0)
        let bottom = point(0, 1)
        let left = point(-1, 0)
        var path = Path()
        path.move(to: top)
        path.addQuadCurve(to: right, control: center)
        path.addQuadCurve(to: bottom, control: center)
        path.addQuadCurve(to: left, control: center)
        path.addQuadCurve(to: top, control: center)
        path.closeSubpath()
        return path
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

/// The visible AM Sing capsule: a single native liquid-glass vertical pill
/// (see `compatGlass` below) with an opaque white fill from the bottom to
/// the vocal level, the dark Sing glyph near the bottom, and — only while
/// the finger is adjusting — an enlarged glyph and a bright handle at the
/// fill edge. No self-drawn translucent track, no manual rim, no shadow
/// slab, no speaker/mic icons at the top (the old Coda capsule look is
/// gone); the fill, glyph and handle are real content above the glass.
struct AMVocalCapsuleFace: View {
    let level: CGFloat
    let width: CGFloat
    let height: CGFloat
    let isAdjusting: Bool
    let glyphSize: CGFloat
    var fillOpacity: Double = 0.30
    var glyphColor: Color? = nil

    private var clampedLevel: CGFloat {
        min(max(level.isFinite ? level : 0, 0), 1)
    }

    var body: some View {
        let fillHeight = height * clampedLevel
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(.white.opacity(fillOpacity))
                .frame(height: max(0, fillHeight))
                .frame(maxWidth: .infinity, alignment: .bottom)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                AMSingGlyph(color: glyphColor ?? .white.opacity(isAdjusting ? 1 : 0.86),
                            sparkleScale: isAdjusting ? 1.12 : 1,
                            micTilt: .degrees(isAdjusting ? -4 : 0))
                    .frame(width: glyphSize, height: glyphSize)
                    .scaleEffect(isAdjusting ? 1.14 : 1, anchor: .bottom)
            }
            .padding(.bottom, max(6, height * 0.085))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            // Handle is always present and fades/scales continuously instead
            // of being inserted/removed (no one-frame pop at the 0/1 ends or
            // when adjusting starts/stops). Extracted from the Doubao patch.
            let edgeVisibility = min(1, max(0, min(clampedLevel, 1 - clampedLevel) / 0.08))
            let handleOpacity = isAdjusting ? Double(edgeVisibility) : 0
            GeometryReader { g in
                let y = min(max(g.size.height - fillHeight, 7), max(7, g.size.height - 7))
                Capsule()
                    .fill(.white)
                    .frame(width: width * 0.66, height: 7)
                    .scaleEffect(0.72 + 0.28 * handleOpacity)
                    .opacity(handleOpacity)
                    .position(x: g.size.width / 2, y: y)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .frame(width: width, height: height)
        .clipShape(Capsule())
        // 单层原生液态玻璃：玻璃层由 compatGlass 提供（iOS 26 原生 glassEffect、
        // 旧系统同一 LegacyGlassSurface 回退），不再自绘半透明白底 + 手动描边。
        .compatSingleGlass(in: Capsule())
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

// MARK: - Lyrics-page AM vocal control (single tap / drag / long press)

#if os(iOS)
/// Continuous AM Sing control surface for the portrait lyrics page.
///
/// One persistent view morphs between the compact mic square (34×34, r9),
/// the open vertical capsule (38×96) and the enlarged adjusting capsule
/// (46×100 + outer spring scale). `openAmount` and `adjustAmount` are animatable so a
/// spring interpolates geometry, fill, glyph size and glass radius every
/// frame; there is no conditional two-view crossfade and no one-frame
/// layout jump. The
/// vocal fill itself reads `level` directly during a drag for 1:1 finger
/// tracking (no lag/quantisation), and the handle fades continuously.
struct AMVocalControlFace: View, Animatable {
    var openAmount: CGFloat
    var adjustAmount: CGFloat
    var pressAmount: CGFloat
    let level: CGFloat
    let isSingingActive: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(openAmount, adjustAmount), pressAmount) }
        set {
            openAmount = newValue.first.first
            adjustAmount = newValue.first.second
            pressAmount = newValue.second
        }
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value.isFinite ? value : 0, 0), 1)
    }

    var body: some View {
        let open = clamp(openAmount)
        let adjust = clamp(adjustAmount)
        let press = clamp(pressAmount)
        let clamped = clamp(level)
        let closedPress = press * (1 - open)
        let openPress = press * open

        // Geometry states (closed 34×34 r9 → open 38×96 capsule → adjusting 46×100):
        // 按下只做 1.5pt 的宽度呼吸（外层 spring 放大由 LyricsVocalControl 负责），
        // 长按/调整才是形状本身的 38→46 横向扩张。
        let width = 34 + (38 - 34) * open + (46 - 38) * adjust + 1.5 * closedPress
        let height = 34 + (96 - 34) * open + (100 - 96) * adjust
        let radius = 9 + (min(width, height) * 0.5 - 9) * open
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let fillHeight = height * clamped * open

        // Glyph morph parameters: closed mic 21pt upright, open 22pt, adjusting
        // 26pt scale + 7° "singing" tilt, sparkles flare up to 1.28x.
        let glyphBase = 21 + 1 * open + 4 * adjust
        let glyphScale = 1 + 0.26 * adjust + 0.06 * closedPress * (1 - adjust)
        let glyphTilt = -7.0 * adjust + 4.0 * closedPress - 1.0 * openPress
        let sparkleScale = 1 + 0.10 * press + 0.18 * adjust
        let glyphBottom = 6.5 + (max(8, height * 0.085) - 6.5) * open
        let glyphOpacity = isSingingActive ? 1.0 : (0.90 + 0.06 * open)
        let glyphShadowOpacity = 0.16 + 0.12 * open + 0.10 * adjust
        let glyphGlowOpacity = 0.10 * press + 0.16 * adjust

        // Content-layer optical response (never a second glass slab/rim):
        // highlight 0.08 closed → 0.15 open, +0.10 while pressed;
        // inner bottom shade 0.10 closed → 0.18 open; press halo 0.12/0.30.
        let fillOpacity = (0.26 + 0.12 * adjust + 0.05 * press) * open
        let highlightOpacity = 0.08 + 0.07 * open + 0.10 * press + 0.04 * adjust
        let innerShadowOpacity = 0.10 + 0.08 * open + 0.04 * adjust
        let haloOpacity = 0.12 * press + 0.18 * adjust

        let edgeVisibility = min(1, max(0, min(clamped, 1 - clamped) / 0.04))
        let handleOpacity = adjust * edgeVisibility

        ZStack(alignment: .bottom) {
            // 1. 底部真实 vocalLevel 填充：玻璃之上的功能内容，不是实色底。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(fillOpacity * 0.72), .white.opacity(fillOpacity)],
                            startPoint: .bottom, endPoint: .top)
                    )
                    .frame(width: width, height: max(0, fillHeight))
            }
            .frame(width: width, height: height, alignment: .bottom)

            // 2. 按下/调整时围绕话筒的柔光（被玻璃形状裁切，不增加外描边）。
            RadialGradient(colors: [.white.opacity(haloOpacity), .white.opacity(0)],
                           center: .init(x: 0.5, y: open > 0.5 ? 0.82 : 0.5),
                           startRadius: 0,
                           endRadius: max(width, height) * 0.72)
                .allowsHitTesting(false)

            // 3. 话筒本体 + 闪星：缩放、倾角、闪星尺度随状态连续 morph。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                AMSingGlyph(color: .white.opacity(glyphOpacity),
                            sparkleScale: sparkleScale,
                            micTilt: .degrees(glyphTilt))
                    .frame(width: glyphBase, height: glyphBase)
                    .scaleEffect(glyphScale, anchor: .bottom)
                    .shadow(color: .black.opacity(glyphShadowOpacity), radius: 1.2 + 1.4 * open, x: 0, y: 1.0)
                    .shadow(color: .white.opacity(glyphGlowOpacity), radius: 3.0 + 4.0 * adjust)
            }
            .padding(.bottom, glyphBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            // 4. 调节把手：贴在人声填充边界，始终存在但只随 adjust 显隐。
            GeometryReader { g in
                let y = min(max(g.size.height - fillHeight, 7), max(7, g.size.height - 7))
                ZStack {
                    Capsule()
                        .fill(.white.opacity(0.35))
                        .frame(width: width * 0.78, height: 1.0)
                        .blur(radius: 2.2)
                        .opacity(handleOpacity * 0.7)
                    Capsule()
                        .fill(
                            LinearGradient(colors: [.white, .white.opacity(0.86)],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .frame(width: width * (0.64 + 0.06 * press), height: 7)
                        .shadow(color: .black.opacity(0.24), radius: 1.4, x: 0, y: 1)
                        .scaleEffect(0.72 + 0.28 * handleOpacity)
                        .opacity(handleOpacity)
                }
                .position(x: g.size.width / 2, y: y)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            // 5. 单层玻璃内部的高光/内阴影（仅内容层，不画额外玻璃、描边或外阴影）。
            shape.fill(
                LinearGradient(stops: [
                    .init(color: .white.opacity(highlightOpacity), location: 0),
                    .init(color: .white.opacity(highlightOpacity * 0.32), location: 0.34),
                    .init(color: .white.opacity(0), location: 0.72),
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
            shape.fill(
                LinearGradient(stops: [
                    .init(color: .black.opacity(0), location: 0.52),
                    .init(color: .black.opacity(innerShadowOpacity), location: 1),
                ], startPoint: .center, endPoint: .bottom)
            )
            .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        // 单层原生液态玻璃胶囊：玻璃层由 compatSingleGlass 提供（iOS 26 原生
        // glassEffect、旧系统同一 LegacyGlassSurface 回退），不叠第二层底/描边/投影；
        // 人声填充、话筒、把手、高光与内阴影都是玻璃之上的内容层。
        .compatSingleGlass(in: shape)
        .accessibilityHidden(true)
    }
}

/// Apple Music-style Sing control for the portrait lyrics page.
///
/// Three strictly separated gesture paths (state machine extracted from the
/// Doubao build-234 patch; touch delivery hardened for build 246, see
/// `AMVocalTouchSurface`):
/// - **Single tap**: finger moves <= 8 pt (`tapSlop`) and lifts before the
///   long-press threshold -> toggle open/close only; never changes
///   `vocalLevel`, no wait before reacting. While the finger is down on the
///   closed mic the control press-scales to 1.08 as feedback while the face
///   itself thickens 1.5pt, tilts the mic +4° and flares the sparkles (see `body`);
///   that visual scale never feeds back into hit-testing or the tap path.
/// - **Direct drag on the open capsule**: movement > 8 pt enters adjustment
///   immediately (no long-press required), with an 8 pt dead-zone then 1:1
///   vertical travel (`adjustTravel = 96 pt` for 0...1). It enlarges smoothly
///   with the same spring and emits at most one light haptic at threshold.
///   Release keeps the value and never fires a tap / close. A vertically
///   dominant drag from the closed mic also opens + adjusts; a horizontal
///   swipe is ignored and never toggles.
/// - **Long press** (0.40 s, movement allowance 12 pt): from closed it opens
///   and enlarges; from open it enlarges. After recognition the same finger
///   adjusts relatively from the touch-down level 1:1 along the vertical
///   translation. Release only shrinks back and never fires a tap.
///
/// Why build 246 could tap-open but not drag: the old implementation rode a
/// SwiftUI `DragGesture.simultaneously(with: LongPressGesture)` plus
/// `@GestureState`/`onChange` cleanup. That left two failure modes on device:
/// (1) gesture arbitration against the lyrics scroll view / parent tap and
/// swipe recognizers could cancel the SwiftUI drag after touch-down (tap
/// still worked, vertical drag never reached `onChanged` past the dead-zone),
/// and (2) `cancelInteraction()` (own tap-close via `onChange(of: isOpen)`,
/// resetToken, track/scene changes) could set `gestureSuppressed` after the
/// `gestureActive` reset had already run, silently swallowing the *next*
/// touch. Touch delivery therefore now goes through a UIKit surface whose
/// recognizers begin on touch-down and require competing pans to fail, and
/// suppression is scoped to the in-flight touch only: it is cleared by that
/// touch's end/cancel and by the next touch-down, never carried across.
///
/// Cancellation (system cancel, background/inactive, track change,
/// resetToken, controls collapse / artwork / panel / KTV switch,
/// disappearance) suppresses the remaining touch and shrinks immediately
/// without toggling; the value already reached stays. No data -> caller
/// hides the whole control.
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
    /// Lets the parent hold off its controls auto-collapse while the finger
    /// is adjusting (otherwise the idle timer collapses mid-drag, bumps
    /// `resetToken` and cancels the adjustment). Declared before
    /// `onInteraction` so existing trailing-closure call sites keep binding
    /// to `onInteraction`.
    var onAdjustingChange: (Bool) -> Void = { _ in }
    var onInteraction: () -> Void = {}

    // 0.40 s sits in the requested 0.35–0.45 s window.
    static let longPressDuration: Double = 0.40
    /// Single tap tolerance; movement beyond this is never a tap.
    private let tapSlop: CGFloat = 8
    /// Long-press movement allowance (slightly above tapSlop so a small
    /// finger roll while holding still can still recognize; our own
    /// movedTooFar is set at tapSlop, so crossing 8 pt always cancels the
    /// tap path).
    private let exitDistance: CGFloat = 12
    /// Vertical travel for 0...100 % vocal level.
    private let adjustTravel: CGFloat = 96

    @State private var pressActive = false
    @State private var longPressFired = false
    @State private var movedTooFar = false
    @State private var touchSuppressed = false
    @State private var isAdjusting = false
    @State private var adjustStartLevel: Float = 1
    @State private var startLocation: CGPoint = .zero
    @State private var lastLocation: CGPoint = .zero
    @State private var hapticFired = false

    private var level: CGFloat {
        CGFloat(min(max(player.vocalLevel, 0), 1))
    }

    /// Spring vocabulary (all disabled under Reduce Motion):
    /// - touch-down: quick 0.22s / damping 0.74 (no overshoot, feels attached to finger)
    /// - release:    0.46s / damping 0.66 (visible overshoot rebound on the outer scale)
    /// - expand/close: 0.38s / damping 0.80 (capsule 34→96 settles without wobble)
    /// - adjust:     0.30s / damping 0.72 (38→46 width + glyph tilt, slightly bouncy)
    private var pressDownAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74)
    }
    private var releaseAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.66)
    }
    private var expandAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.80)
    }
    private var adjustAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.72)
    }

    /// Whole-control scale (applied after `.frame` so the glass capsule and
    /// glyph really enlarge; before `.overlay` so the hit target stays put):
    /// - touch-down on closed mic: 1.08
    /// - long press / adjustment: 1.10 (plus the face's own 38→46 width morph)
    /// - press on already-open capsule: 1.03
    /// Kept deliberately restrained because the face now carries the shape
    /// morph itself; the release spring still rebounds through this scale.
    private var pressScale: CGFloat {
        if isAdjusting { return 1.10 }
        if pressActive && !movedTooFar && !touchSuppressed {
            return isOpen ? 1.03 : 1.08
        }
        return 1
    }

    private var facePressAmount: CGFloat {
        (pressActive && !touchSuppressed) ? 1 : 0
    }

    var body: some View {
        AMVocalControlFace(openAmount: isOpen ? 1 : 0,
                           adjustAmount: isAdjusting ? 1 : 0,
                           pressAmount: facePressAmount,
                           level: level,
                           isSingingActive: isSingingActive)
            // Closed: 44pt hit target. Open: 100pt layout height anchored at
            // the bottom, so callers bottom-aligned grow only upward and
            // never move the button, lyrics or scrubber.
            .frame(width: 44, height: isOpen ? 100 : 44, alignment: .bottom)
            // Scale AFTER the frame: the previous 1.12 was applied to the
            // inner face before `.frame`, and on a long press `isOpen` flips
            // true so the closed-press branch was skipped; the visible result
            // was only the capsule morph with a barely perceptible 12%. Now
            // the entire glass surface + glyph scale with a bouncy spring.
            .scaleEffect(reduceMotion ? 1 : pressScale, anchor: .bottom)
            .contentShape(Rectangle())
            // The UIKit touch surface covers the whole hit frame (44x44
            // closed, 44x96 open) and is the only touch receiver: the face
            // itself never hit-tests, so nothing in the SwiftUI tree can
            // arbitrate the drag away after touch-down.
            .overlay {
                AMVocalTouchSurface(
                    longPressDuration: Self.longPressDuration,
                    longPressAllowance: exitDistance,
                    onBegan: touchBegan,
                    onMoved: touchMoved,
                    onLongPress: touchLongPressed,
                    onEnded: touchEnded,
                    onCancelled: touchCancelled)
            }
            // 外部收起（控制栏折叠等）没有包在 withAnimation 里时也要走展开 spring；
            // 触摸按压/松开的动画由各自的 withAnimation 精确选择 spring 节奏。
            .animation(expandAnimation, value: isOpen)
            .onChange(of: resetToken) { _ in cancelInteraction() }
            .onChange(of: isOpen) { open in
                // External close while a press is in flight cancels it; our
                // own tap close runs toggleOpen() then finishPress() in the
                // same callback, so this check sees no active press and does
                // nothing (and can no longer poison the next touch).
                if !open && pressActive {
                    cancelInteraction()
                }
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
                ? "轻点收起；上下拖动或长按后拖动调节原唱人声，松手保留当前值"
                : "轻点展开；长按并拖动调节原唱人声，松手保留当前值")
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

    // MARK: Touch state machine (locations are window coordinates)

    private func touchBegan(at location: CGPoint) {
        // A fresh touch-down always starts clean: suppression only ever
        // applies to the remainder of the touch that was cancelled.
        touchSuppressed = false
        withAnimation(pressDownAnimation) { pressActive = true }
        longPressFired = false
        movedTooFar = false
        hapticFired = false
        startLocation = location
        lastLocation = location
        adjustStartLevel = player.vocalLevel
        // Reset the parent's idle-collapse timer at touch-down, not only
        // once adjustment begins.
        onInteraction()
    }

    private func touchMoved(to location: CGPoint) {
        guard pressActive, !touchSuppressed else { return }
        lastLocation = location
        let translation = CGSize(width: location.x - startLocation.x,
                                 height: location.y - startLocation.y)
        if isAdjusting {
            updateLevel(translation: translation, startLevel: adjustStartLevel)
            return
        }
        let distance = (translation.width * translation.width
            + translation.height * translation.height).squareRoot()
        guard distance > tapSlop else { return }
        movedTooFar = true
        // Any drag past the tap slop is its own adjustment path: do not
        // require the long-press threshold first. On the open capsule a
        // vertical drag adjusts directly; on the closed mic a
        // vertically-dominant drag opens + adjusts (a horizontal swipe is
        // ignored and never toggles). Pass the touch-down baseline
        // explicitly so the first drag frame never depends on a
        // just-written @State value.
        guard !longPressFired else { return }
        let verticalDrag = abs(translation.height) > abs(translation.width)
        if isOpen || verticalDrag {
            beginAdjust(openIfNeeded: !isOpen)
            updateLevel(translation: translation, startLevel: adjustStartLevel)
        }
    }

    private func touchLongPressed() {
        guard pressActive, !touchSuppressed, !longPressFired,
              !movedTooFar, !isAdjusting else { return }
        longPressFired = true
        beginAdjust(openIfNeeded: true)
    }

    private func touchEnded(at location: CGPoint) {
        if touchSuppressed {
            touchSuppressed = false
            finishPress()
            return
        }
        guard pressActive else {
            finishPress()
            return
        }
        lastLocation = location
        let translation = CGSize(width: location.x - startLocation.x,
                                 height: location.y - startLocation.y)
        let distance = (translation.width * translation.width
            + translation.height * translation.height).squareRoot()
        if isAdjusting {
            updateLevel(translation: translation, startLevel: adjustStartLevel)
        } else if !longPressFired && !movedTooFar && distance <= tapSlop {
            toggleOpen()
        }
        finishPress()
    }

    private func touchCancelled() {
        // System cancellation (scroll takeover elsewhere, call, gesture
        // interruption): shrink, keep the value already reached, never
        // toggle, and leave no state behind for the next touch.
        touchSuppressed = false
        finishPress()
    }

    private func beginAdjust(openIfNeeded: Bool) {
        guard !isAdjusting else { return }
        withAnimation(adjustAnimation) {
            if openIfNeeded && !isOpen { isOpen = true }
            isAdjusting = true
        }
        if !hapticFired {
            hapticFired = true
            // One light tap at threshold crossing (long press or first drag
            // threshold), never per drag update and never on single tap.
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        onInteraction()
        onAdjustingChange(true)
    }

    private func updateLevel(translation: CGSize, startLevel: Float) {
        guard adjustTravel > 0 else { return }
        var dy = translation.height
        if !longPressFired {
            // Direct drag from the open capsule: remove the 8 pt tap
            // dead-zone in the drag direction so level starts exactly where
            // the finger crossed the threshold (no jump at drag start), then
            // tracks 1:1.
            if dy > 0 { dy = max(0, dy - tapSlop) }
            else if dy < 0 { dy = min(0, dy + tapSlop) }
        }
        let delta = Float(-dy / adjustTravel)
        let next = min(1, max(0, startLevel + delta))
        if abs(next - player.vocalLevel) > 0.0001 {
            player.vocalLevel = next
        }
    }

    private func toggleOpen() {
        withAnimation(expandAnimation) { isOpen.toggle() }
        onInteraction()
    }

    private func finishPress() {
        let wasAdjusting = isAdjusting
        withAnimation(releaseAnimation) {
            pressActive = false
            if wasAdjusting { isAdjusting = false }
        }
        longPressFired = false
        movedTooFar = false
        hapticFired = false
        if wasAdjusting {
            onAdjustingChange(false)
        }
    }

    private func cancelInteraction() {
        // A reset can arrive while the finger is still down (track change,
        // background, controls collapsing). Suppress only the rest of that
        // touch so its eventual finger-up cannot toggle or change the
        // value; `touchEnded`/`touchCancelled`/`touchBegan` all clear the
        // flag, so the next touch is always accepted normally.
        if pressActive { touchSuppressed = true }
        finishPress()
    }
}

/// UIKit touch delivery for `LyricsVocalControl`.
///
/// A zero-duration long-press recognizer tracks the finger from touch-down
/// and a 0.40 s recognizer reports the long press; the two recognize
/// simultaneously with each other and with nothing else. Competing pan
/// recognizers (lyrics scroll view, page swipe, scrubber) are required to
/// wait for these to fail — they begin immediately on a touch that started
/// on the capsule, so the pan never steals the vertical drag. This is the
/// piece SwiftUI's `highPriorityGesture` could not guarantee against UIKit
/// recognizers in sibling/ancestor layers, which is how build 246 ended up
/// tap-to-open but impossible to drag on device.
private struct AMVocalTouchSurface: UIViewRepresentable {
    let longPressDuration: Double
    let longPressAllowance: CGFloat
    var onBegan: (CGPoint) -> Void
    var onMoved: (CGPoint) -> Void
    var onLongPress: () -> Void
    var onEnded: (CGPoint) -> Void
    var onCancelled: () -> Void

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.configure(longPressDuration: longPressDuration,
                       longPressAllowance: longPressAllowance)
        applyCallbacks(to: view)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        applyCallbacks(to: view)
    }

    private func applyCallbacks(to view: TouchView) {
        view.onBegan = onBegan
        view.onMoved = onMoved
        view.onLongPress = onLongPress
        view.onEnded = onEnded
        view.onCancelled = onCancelled
    }

    final class TouchView: UIView, UIGestureRecognizerDelegate {
        var onBegan: ((CGPoint) -> Void)?
        var onMoved: ((CGPoint) -> Void)?
        var onLongPress: (() -> Void)?
        var onEnded: ((CGPoint) -> Void)?
        var onCancelled: (() -> Void)?

        private var trackingRecognizer: UILongPressGestureRecognizer?
        private var longPressRecognizer: UILongPressGestureRecognizer?

        func configure(longPressDuration: Double, longPressAllowance: CGFloat) {
            let tracking = UILongPressGestureRecognizer(
                target: self, action: #selector(trackingChanged(_:)))
            tracking.minimumPressDuration = 0
            tracking.allowableMovement = .greatestFiniteMagnitude
            tracking.cancelsTouchesInView = true
            tracking.delaysTouchesBegan = false
            tracking.delaysTouchesEnded = false
            tracking.delegate = self
            addGestureRecognizer(tracking)
            trackingRecognizer = tracking

            let longPress = UILongPressGestureRecognizer(
                target: self, action: #selector(longPressChanged(_:)))
            longPress.minimumPressDuration = longPressDuration
            longPress.allowableMovement = longPressAllowance
            longPress.cancelsTouchesInView = true
            longPress.delaysTouchesBegan = false
            longPress.delaysTouchesEnded = false
            longPress.delegate = self
            addGestureRecognizer(longPress)
            longPressRecognizer = longPress
        }

        private func windowLocation(of gesture: UIGestureRecognizer) -> CGPoint {
            // Window coordinates keep translation stable while the capsule
            // itself grows/moves under the finger during the morph.
            gesture.location(in: nil)
        }

        @objc private func trackingChanged(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                onBegan?(windowLocation(of: gesture))
            case .changed:
                onMoved?(windowLocation(of: gesture))
            case .ended:
                onEnded?(windowLocation(of: gesture))
            case .cancelled, .failed:
                onCancelled?()
            default:
                break
            }
        }

        @objc private func longPressChanged(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began {
                onLongPress?()
            }
        }

        // Only our own two recognizers may recognize together; every other
        // recognizer (lyrics tap, page swipe, scrubber, dismiss tap) is
        // excluded for touches that start on the capsule.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let ours: [UIGestureRecognizer?] = [trackingRecognizer, longPressRecognizer]
            return ours.contains(where: { $0 === gestureRecognizer })
                && ours.contains(where: { $0 === otherGestureRecognizer })
        }

        // Competing pans must wait for our recognizers to fail. Tracking
        // begins on touch-down and only ends at finger-up, so a scroll/page
        // pan can never take over a drag that started on the capsule.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
#endif
