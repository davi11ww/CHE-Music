#if os(iOS)
import AVFAudio
import MediaPlayer
import SwiftUI

/// Native volume interaction with the player's existing compact artwork.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    /// False while playback controls are hidden: MPVolumeView must leave
    /// the hierarchy so hardware buttons show the system volume HUD (AM).
    /// Re-showing re-mounts it at the current system value, no write.
    var controlsVisible = true
    @StateObject private var volume = SystemVolume()

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            if controlsVisible {
                SystemVolumeBridge(trackHeight: trackHeight)
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
            } else {
                Color.clear.frame(maxWidth: .infinity).layoutPriority(1)
            }
            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
            }
        }
    }

    /// Observation only drives the adjacent icon. MPVolumeView owns the slider's
    /// value, accessibility adjustments and complete touch sequence.
    private final class SystemVolume: ObservableObject {
        @Published private(set) var fraction = Double(AVAudioSession.sharedInstance().outputVolume)
        private var observation: NSKeyValueObservation?

        init() {
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let next = Double(AVAudioSession.sharedInstance().outputVolume)
                    if abs(next - self.fraction) > 0.001 { self.fraction = next }
                }
            }
        }
    }

    private struct SystemVolumeBridge: UIViewRepresentable {
        let trackHeight: CGFloat

        func makeUIView(context: Context) -> CompactVolumeView {
            CompactVolumeView(trackHeight: trackHeight)
        }

        func updateUIView(_ view: CompactVolumeView, context: Context) {
            view.applyStyle(trackHeight: trackHeight)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                         context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 44)
        }
    }

    /// MPVolumeView keeps the native slider, touch sequence and VoiceOver; the rail
    /// is drawn here like `PlayerSliderRail`. UIKit's own track images run to the
    /// hidden thumb's centre, which left a stub at volume 0 and squashed the rounded
    /// caps at low volume, so they are transparent and the slider is widened by half
    /// a thumb on each side to put the thumb centre at `value * width`.
    private final class CompactVolumeView: MPVolumeView {
        private static let thumbInset: CGFloat = 3
        private static var thumbWidth: CGFloat {
            NowPlayingSliderStyle.draggingThumbDiameter + thumbInset * 2
        }

        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private var trackHeight: CGFloat
        private var styledTrackHeight: CGFloat?
        private weak var trackedSlider: UISlider?
        private var volumeObservation: NSKeyValueObservation?
        private var lastSliderChange = Date.distantPast
        private var isDragging = false

        init(trackHeight: CGFloat) {
            self.trackHeight = trackHeight
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(NowPlayingSliderStyle.trackOpacity).cgColor
            fillLayer.backgroundColor = UIColor.white.cgColor
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            applyStyle(trackHeight: trackHeight)
            volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRail(animated: true) }
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            bounds.insetBy(dx: -Self.thumbWidth / 2, dy: 0)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            sendSubviewToBack(rail)
            rail.frame = bounds
            if let slider = volumeSlider, slider !== trackedSlider {
                trackedSlider = slider
                slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
                slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
                slider.addTarget(self, action: #selector(sliderTouchEnded),
                                 for: [.touchUpInside, .touchUpOutside, .touchCancel])
                slider.accessibilityLabel = "音量"
            }
            updateRail()
        }

        func applyStyle(trackHeight: CGFloat) {
            let height = max(1, trackHeight)
            guard styledTrackHeight != height else { return }
            styledTrackHeight = height
            self.trackHeight = height
            let clearTrack = Self.clearTrackImage()
            // AM: no thumb dot in any state — only the bar thickens.
            let hiddenThumb = Self.thumbImage()
            for state: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(clearTrack, for: state)
                setMaximumVolumeSliderImage(clearTrack, for: state)
                setVolumeThumbImage(hiddenThumb, for: state)
            }
            // Keep VoiceOver on the native adjustable control.
            volumeSlider?.accessibilityLabel = "音量"
            setNeedsLayout()
        }

        private var volumeSlider: UISlider? {
            subviews.compactMap { $0 as? UISlider }.first
        }

        @objc private func sliderValueChanged() {
            lastSliderChange = Date()
            updateRail()
        }

        @objc private func sliderTouchDown() {
            isDragging = true
            updateRail(animated: true)
        }

        @objc private func sliderTouchEnded() {
            isDragging = false
            lastSliderChange = Date()
            updateRail(animated: true)
        }

        private func updateRail(animated: Bool = false) {
            let width = bounds.width
            // AM: the rail swells under the finger for readability.
            let height = min(isDragging ? max(trackHeight * 2.2, 11) : trackHeight,
                             bounds.height)
            let y = (bounds.height - height) / 2
            // While dragging (and briefly after, until the session catches up) the
            // slider leads the system volume; otherwise follow the session so
            // hardware buttons and Control Center stay in sync.
            let tracking = volumeSlider?.isTracking == true
            let recentSliderChange = Date().timeIntervalSince(lastSliderChange) < 0.5
            let value: Float
            if let slider = volumeSlider, tracking || recentSliderChange {
                let span = slider.maximumValue - slider.minimumValue
                value = span > 0 ? (slider.value - slider.minimumValue) / span : 0
            } else {
                value = AVAudioSession.sharedInstance().outputVolume
            }
            let fraction = CGFloat(value.isFinite ? min(max(value, 0), 1) : 0)
            let filled = fillEnd(fraction: fraction, width: width)
            let trackFrame = CGRect(x: 0, y: y, width: width, height: height)
            let fillFrame = CGRect(x: 0, y: y, width: filled, height: height)
            // Fast adjustment must never queue or trail: while the finger
            // tracks, the fill snaps 1:1 to the slider (any in-flight
            // animation is dropped first, so a fast flick cannot lag or
            // rubber-band back). System/hardware steps retarget from the
            // *presentation* frame with a duration scaled to the remaining
            // distance, so rapid presses stay smooth at any speed instead
            // of restarting from the stale model value each step.
            let snapFill = tracking || isDragging || recentSliderChange
            if animated && !snapFill {
                let remaining = abs((fillLayer.presentation()?.frame.width ?? fillLayer.frame.width) - filled)
                let duration = min(0.22, max(0.08, Double(remaining / max(width, 1)) * 0.9))
                animate(layer: trackLayer, to: trackFrame, cornerRadius: height / 2,
                        duration: duration)
                animate(layer: fillLayer, to: fillFrame,
                        cornerRadius: min(filled, height) / 2, duration: duration)
            } else if animated {
                // Touch down/up: only the swell animates; the fill width
                // itself follows the finger with zero lag.
                animate(layer: trackLayer, to: trackFrame, cornerRadius: height / 2,
                        duration: 0.22)
                fillLayer.removeAllAnimations()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                fillLayer.frame = fillFrame
                fillLayer.cornerRadius = min(filled, height) / 2
                CATransaction.commit()
            } else {
                trackLayer.removeAllAnimations()
                fillLayer.removeAllAnimations()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                trackLayer.frame = trackFrame
                trackLayer.cornerRadius = height / 2
                fillLayer.frame = fillFrame
                fillLayer.cornerRadius = min(filled, height) / 2
                CATransaction.commit()
            }
            fillLayer.isHidden = fraction <= 0 || filled <= 0
        }

        /// Presentation-aware retarget: the new animation starts exactly
        /// where the layer currently appears, so interrupting it at any
        /// speed is seamless (no jump, no queue, no overshoot).
        private func animate(layer: CALayer, to frame: CGRect,
                             cornerRadius: CGFloat, duration: CFTimeInterval) {
            let from = layer.presentation() ?? layer
            let fromBounds = from.bounds
            let fromPosition = from.position
            let fromCorner = from.cornerRadius
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = frame
            layer.cornerRadius = cornerRadius
            CATransaction.commit()
            let timing = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            for (keyPath, fromValue, toValue) in [
                ("bounds", NSValue(cgRect: fromBounds), NSValue(cgRect: layer.bounds)),
                ("position", NSValue(cgPoint: fromPosition), NSValue(cgPoint: layer.position)),
                ("cornerRadius", NSNumber(value: Double(fromCorner)),
                 NSNumber(value: Double(cornerRadius))),
            ] {
                let animation = CABasicAnimation(keyPath: keyPath)
                animation.fromValue = fromValue
                animation.toValue = toValue
                animation.duration = duration
                animation.timingFunction = timing
                layer.add(animation, forKey: "volumeRail.\(keyPath)")
            }
        }

        /// Ends the fill under the native thumb's centre, which the widened slider
        /// rect places at `fraction * width`; falls back to that when unavailable.
        private func fillEnd(fraction: CGFloat, width: CGFloat) -> CGFloat {
            guard let slider = volumeSlider, slider.bounds.width > 0 else { return width * fraction }
            let span = slider.maximumValue - slider.minimumValue
            let value = slider.minimumValue + Float(fraction) * span
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(forBounds: slider.bounds),
                                         value: value)
            let centre = slider.convert(CGPoint(x: thumb.midX, y: thumb.midY), to: self).x
            return min(max(centre, 0), width)
        }

        private static func clearTrackImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 3, height: 1)).image { _ in }
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
        }

        /// Invisible thumb: sized for the native touch mapping only.
        private static func thumbImage() -> UIImage {
            let diameter = NowPlayingSliderStyle.draggingThumbDiameter
            let size = CGSize(width: diameter + thumbInset * 2,
                              height: diameter + thumbInset * 2)
            return UIGraphicsImageRenderer(size: size).image { _ in }
        }
    }
}
#endif
