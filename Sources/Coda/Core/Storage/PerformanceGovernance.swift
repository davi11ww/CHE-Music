import Foundation
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Single source of truth for screen-recording / AirPlay-capture state and
/// per-component degradation evidence in `Documents/运行日志.log`.
///
/// Why build 224's capture degradation never fired: `isCaptured` and a capture
/// monitor did not exist anywhere in the tree — zero call sites. This class
/// observes both `UIScreenCapturedDidChangeNotification` and a light 3 s poll
/// of `UIScreen.main.isCaptured` (covers screen mirroring / AirPlay capture too).
@MainActor
final class ScreenCaptureMonitor: ObservableObject {
    static let shared = ScreenCaptureMonitor()

    @Published private(set) var isCaptured: Bool = false

    private var observers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    /// Increments on every capture-state flip; `noteApplied` logs each component
    /// once per generation (and on recovery), plus at most once/minute in between.
    private var generation: Int = 0
    private var lastLoggedGeneration: [String: Int] = [:]
    private var lastNoteDate: [String: Date] = [:]

    private init() {
        #if os(iOS)
        isCaptured = UIScreen.main.isCaptured
        #else
        isCaptured = false
        #endif
        RunLog.info(.performance, "[录屏降级] 监测已启动 初始isCaptured=\(isCaptured)")

        #if os(iOS)
        let nc = NotificationCenter.default
        // String literal Notification.Name is immune to Swift SDK symbol renames
        // and matches UIKit's `UIScreenCapturedDidChangeNotification` raw value.
        let captureToken = nc.addObserver(
            forName: Notification.Name("UIScreenCapturedDidChangeNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh(source: "通知") }
        }
        observers.append(captureToken)
        // Capture state does not need a 3 s poll while the app is suspended or
        // in the background; resume + refresh once on returning foreground.
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willEnterForegroundNotification] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.startPollTimer()
                    self?.refresh(source: "通知")
                }
            }
            observers.append(token)
        }
        let backgroundToken = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stopPollTimer() }
        }
        observers.append(backgroundToken)
        startPollTimer()
        #endif
    }

    private func startPollTimer() {
        #if os(iOS)
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(source: "轮询") }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        #endif
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        pollTimer?.invalidate()
    }

    private func refresh(source: String) {
        #if os(iOS)
        let captured = UIScreen.main.isCaptured
        #else
        let captured = false
        #endif
        guard captured != isCaptured else { return }
        isCaptured = captured
        generation &+= 1
        RunLog.info(.performance,
                    "[录屏降级] isCaptured=\(captured)（来源:\(source)，代次\(generation)）策略：歌词Metal \(captured ? "fpsCap=60" : "fpsCap=0（跟随原生刷新 60...120）")、封面墙传送带=\(captured ? "CA平滑冻结" : "CA原位恢复")、极光=\(captured ? "CA降速0.2" : "CA正常速度")、精选自动滑动=\(captured ? "暂停自动积分(手动横滑保留)" : "恢复匀速积分")")
    }

    /// Called by a component right after it actually applies its capture/normal
    /// configuration. Guaranteed to write a log line once per capture generation
    /// (so tests can verify every component really applied its branch).
    func noteApplied(_ component: String, _ detail: String) {
        let now = Date()
        if lastLoggedGeneration[component] == generation,
           now.timeIntervalSince(lastNoteDate[component] ?? .distantPast) < 60 {
            return
        }
        lastLoggedGeneration[component] = generation
        lastNoteDate[component] = now
        RunLog.info(.performance, "[录屏降级] 已生效 组件=\(component) isCaptured=\(isCaptured) \(detail)")
    }
}

/// Optional frame-rate overlay (`Settings -> Diagnostics -> 帧率浮层`).
/// Uses `CADisplayLink` timestamps directly on the main run loop. Writes a
/// `FPS实测` summary line to the run log every 10 s so 120 Hz claims can be
/// checked without screen-recording (which itself caps the system encoder).
struct FPSOverlayView: View {
    let scene: String
    var active: Bool = true

    var body: some View {
        #if os(iOS)
        FPSOverlayRepresentable(scene: scene, active: active)
            .frame(width: 196, height: 40)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #else
        EmptyView()
        #endif
    }
}

#if os(iOS)
private struct FPSOverlayRepresentable: UIViewRepresentable {
    let scene: String
    let active: Bool

    func makeUIView(context: Context) -> FPSMeterView {
        let view = FPSMeterView(scene: scene)
        view.samplingEnabled = active
        return view
    }

    func updateUIView(_ view: FPSMeterView, context: Context) {
        view.scene = scene
        view.samplingEnabled = active
    }

    static func dismantleUIView(_ view: FPSMeterView, coordinator: ()) {
        view.stopSampling()
    }
}

@MainActor
private final class FPSMeterView: UIView {
    var scene: String = "未指定"
    var samplingEnabled = false {
        didSet {
            guard samplingEnabled != oldValue else { return }
            syncSampling()
        }
    }

    private let label = UILabel()
    private var displayLink: CADisplayLink?
    private var frames = 0
    private var windowStart = CACurrentMediaTime()
    private var lastBucketFPS: Double = 0
    private var windowMinBucket: Double = 1000
    private var windowBuckets = 0
    private var windowSum = 0.0
    private var windowFrames = 0
    private var reportStart = CACurrentMediaTime()
    private var lastLinkMaxFPS = -1.0

    init(scene: String) {
        self.scene = scene
        super.init(frame: CGRect(x: 0, y: 0, width: 196, height: 40))
        backgroundColor = UIColor.black.withAlphaComponent(0.68)
        layer.cornerRadius = 8
        layer.masksToBounds = true
        isUserInteractionEnabled = false
        label.font = UIFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 2
        label.frame = bounds.insetBy(dx: 6, dy: 2)
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        label.text = "FPS 采样中…"
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { displayLink?.invalidate() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncSampling()
    }

    /// The diagnostic overlay itself must not be a 120 Hz idle-loop source:
    /// the display link exists only while enabled, in a window, and foreground.
    private func syncSampling() {
        let foreground: Bool
        #if os(iOS)
        foreground = UIApplication.shared.applicationState != .background
        #else
        foreground = true
        #endif
        if samplingEnabled, window != nil, foreground {
            startSampling()
        } else {
            stopSampling()
        }
    }

    func startSampling() {
        guard displayLink == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        updateLinkFrameRate(force: true)
    }

    func stopSampling() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func updateLinkFrameRate(force: Bool = false) {
        let maxFPS: Double
        #if os(iOS)
        let captured = UIScreen.main.isCaptured
        if captured {
            maxFPS = 60
        } else {
            maxFPS = Double(min(120, UIScreen.main.maximumFramesPerSecond))
        }
        #else
        let captured = false
        maxFPS = 60
        #endif
        guard force || Double(displayLink?.preferredFrameRateRange.maximum ?? 0) != maxFPS else { return }
        lastLinkMaxFPS = maxFPS
        displayLink?.preferredFrameRateRange = captured
            ? CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            : CAFrameRateRange(minimum: Float(min(80, maxFPS)), maximum: Float(maxFPS), preferred: Float(maxFPS))
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard samplingEnabled else {
            windowStart = CACurrentMediaTime()
            frames = 0
            return
        }
        frames += 1
        windowFrames += 1
        let now = CACurrentMediaTime()
        let elapsed = now - windowStart
        if elapsed >= 1.0 {
            let fps = Double(frames) / elapsed
            lastBucketFPS = fps
            windowMinBucket = min(windowMinBucket, fps)
            windowBuckets += 1
            windowSum += fps
            frames = 0
            windowStart = now
            updateLinkFrameRate()
            label.text = String(format: "FPS %.0f（1秒）\n场景:%@", fps, scene)
        }
        if now - reportStart >= 10.0 {
            let avg = windowBuckets > 0 ? windowSum / Double(windowBuckets) : lastBucketFPS
            let lowest = windowMinBucket < 999 ? windowMinBucket : lastBucketFPS
            let maxScreen = UIScreen.main.maximumFramesPerSecond
            let captured = UIScreen.main.isCaptured
            reportStart = now
            windowMinBucket = 1000
            windowBuckets = 0
            windowSum = 0
            Task { @MainActor in
                RunLog.info(.performance, String(format: "FPS实测 场景=%@ 近10s平均=%.1f 最低1秒桶=%.1f 屏幕最高刷新=%dHz isCaptured=%@",
                                                self.scene, avg, lowest, maxScreen, captured ? "true" : "false"))
            }
        }
    }
}
#endif
