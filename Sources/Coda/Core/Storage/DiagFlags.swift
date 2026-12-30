import Foundation

/// 二分诊断开关（build 194 起，卡死定位用）。
///
/// 每个开关控制一个 177 大批次引入的新表面，**默认全部关闭**：
/// 冷启动就是最保守的形态，用户在设置 → 诊断（二分）里逐个打开、
/// 每次打开后杀后台冷启动，哪个打开就卡死，嫌疑就是哪个。
/// 开关状态与启动分步都写进运行日志（设置 → 运行日志可导出）。
enum DiagFlags {
    private static let keys = ["aurora", "coverWall", "autoScroll", "picks",
                               "listeningAnim", "homeLoad", "libraryLoad", "exploreLoad"]
    /// Bump to force every switch back off on upgrade: a user who turned
    /// them all on is frozen out of the app and cannot reach Settings to
    /// undo it, so the reset has to happen before any switch is read.
    private static let resetVersion = 3
    private static var didResetCheck = false

    private static func ensureReset() {
        guard !didResetCheck else { return }
        didResetCheck = true
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: "diag.resetVersion") < resetVersion else { return }
        for key in keys { defaults.set(false, forKey: "diag.\(key)") }
        defaults.set(resetVersion, forKey: "diag.resetVersion")
        mark("诊断开关已强制重置 resetVersion=\(resetVersion) 全部关闭")
    }

    /// 进程内缓存：开关在 view body 里被反复读，每次读 UserDefaults
    /// 是启动期无谓开销。设置里拨开关经 didChange 通知失效缓存，
    /// 仍即时生效（诊断协议本就是改完杀后台冷启动）。
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Bool] = [:]
    nonisolated(unsafe) private static var cacheObserverInstalled = false

    private static func on(_ key: String) -> Bool {
        ensureReset()
        return cacheLock.withLock {
            if !cacheObserverInstalled {
                cacheObserverInstalled = true
                NotificationCenter.default.addObserver(
                    forName: UserDefaults.didChangeNotification, object: nil, queue: nil
                ) { _ in
                    cacheLock.withLock { cache = [:] }
                }
            }
            if let cached = cache[key] { return cached }
            let value = UserDefaults.standard.bool(forKey: "diag.\(key)")
            cache[key] = value
            return value
        }
    }
    static var aurora: Bool { on("aurora") }
    static var coverWall: Bool { on("coverWall") }
    static var autoScroll: Bool { on("autoScroll") }
    static var picks: Bool { on("picks") }
    static var listeningAnim: Bool { on("listeningAnim") }
    static var homeLoad: Bool { on("homeLoad") }
    static var libraryLoad: Bool { on("libraryLoad") }
    static var exploreLoad: Bool { on("exploreLoad") }

    static var summary: String {
        "极光=\(aurora) 封面墙=\(coverWall) 自动滚动=\(autoScroll) 精选=\(picks) "
            + "听歌动画=\(listeningAnim) 首页加载=\(homeLoad) 音乐库加载=\(libraryLoad) 探索加载=\(exploreLoad)"
    }

    /// 启动分步打点：相对进程启动的毫秒数，写运行日志（异步落盘）。
    private static let start = Date()
    static func mark(_ step: String) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        RunLog.info(.performance, "[diag +\(ms)ms] \(step)")
    }

    /// 主线程同步块耗时归因：超过 40ms 才记一行。卡死时看日志里
    /// 心跳间隔前最后一条，就能指认是哪块同步工作占住主线程，
    /// 不再靠猜。
    @discardableResult
    static func measure<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        let began = ContinuousClock.now
        let result = try body()
        let elapsed = began.duration(to: .now)
        if elapsed > .milliseconds(40) {
            mark("主线程同步块 \(label) 耗时 \(elapsed.components.seconds)s\(elapsed.components.attoseconds / 1_000_000_000_000_000)ms")
        }
        return result
    }

    /// 每个平台本进程的第一次插件请求时刻：与插件激活/注册打点一起，
    /// 能从日志证明启动时只有基准平台在发请求、其他平台何时才开始。
    private static let requestLock = NSLock()
    nonisolated(unsafe) private static var requestedSources: Set<String> = []
    static func firstRequest(source: String, detail: String) {
        let first = requestLock.withLock { requestedSources.insert(source).inserted }
        if first { mark("平台首请求 \(source) \(detail)") }
    }

    /// 主线程心跳看门狗：后台线程每 500ms 向主队列投递一拍并自己检查
    /// 上一拍的时刻。旧实现把间隔计算放在主线程闭包里，主线程永久
    /// 卡死时日志永远写不出来；现在超过 2s 无心跳由后台线程直接写
    /// RunLog（其写入队列与主线程无关），卡死持续时每 5s 再记一次，
    /// 主线程恢复时补记总间隔。
    private static var heartbeatStarted = false
    private static let beatLock = NSLock()
    nonisolated(unsafe) private static var lastBeat = Date()
    nonisolated(unsafe) private static var lastStallReport = Date.distantPast
    static func startHeartbeat() {
        guard !heartbeatStarted else { return }
        heartbeatStarted = true
        beatLock.withLock { lastBeat = Date() }
        mark("心跳看门狗启动")
        DispatchQueue.global(qos: .utility).async {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                DispatchQueue.main.async {
                    let now = Date()
                    let gap = beatLock.withLock { () -> TimeInterval in
                        let gap = now.timeIntervalSince(lastBeat)
                        lastBeat = now
                        return gap
                    }
                    if gap > 0.9 {
                        mark("主线程心跳间隔 \(String(format: "%.2f", gap))s（卡顿恢复）")
                    }
                }
                let now = Date()
                let (gap, shouldReport) = beatLock.withLock { () -> (TimeInterval, Bool) in
                    let gap = now.timeIntervalSince(lastBeat)
                    let shouldReport = gap > 2 && now.timeIntervalSince(lastStallReport) > 5
                    if shouldReport { lastStallReport = now }
                    return (gap, shouldReport)
                }
                if shouldReport {
                    mark("看门狗：主线程已 \(String(format: "%.1f", gap))s 无心跳（疑似卡死，后台线程记录）")
                }
            }
        }
    }
}

/// 全局加载预算：任一时刻只许 1 个平台在加载（首页/音乐库/收藏/
/// 精选/到达补齐共用），且相邻两个平台之间留冷却，让主线程在
/// 两波回复转换/发布之间有喘息处理触摸与滚动。用户实测 4 个平台
/// 齐发即触摸死、加载多了就卡——总量与到达密度都要压。
/// 等待用轮询而非 continuation，超时取消时不会留下悬挂的等待者。
@MainActor
final class PlatformLoadGate {
    static let shared = PlatformLoadGate(limit: 1, cooldown: 0.4)
    private let limit: Int
    private let cooldown: TimeInterval
    private var running = 0
    private var lastFinished = Date.distantPast
    /// FIFO waiters resumed by the finishing load (after cooldown).
    /// The old 100ms poll woke every queued load on the main actor
    /// ten times a second — with home/library/favorites/picks queued
    /// for eight platforms that was dozens of main-thread wakeups a
    /// second competing with touch for the whole load.
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cooldownTask: Task<Void, Never>?

    init(limit: Int, cooldown: TimeInterval = 0) {
        self.limit = limit
        self.cooldown = cooldown
    }

    func withSlot(_ body: @MainActor () async -> Void) async {
        if Task.isCancelled { return }
        if running >= limit || Date().timeIntervalSince(lastFinished) < cooldown {
            await withCheckedContinuation { waiters.append($0) }
            if Task.isCancelled {
                // Hand the slot straight to the next waiter.
                release()
                return
            }
        } else {
            running += 1
        }
        await body()
        release()
    }

    private func release() {
        lastFinished = Date()
        guard !waiters.isEmpty else {
            running = max(0, running - 1)
            return
        }
        // Slot transfers to the next waiter after the cooldown;
        // `running` stays counted so nobody jumps the queue.
        let next = waiters.removeFirst()
        if cooldown > 0 {
            cooldownTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(cooldown))
                next.resume()
            }
        } else {
            next.resume()
        }
    }
}

/// 全局数据到达预算：所有页面的回复转换/注册分片共用一道闸，
/// 任一时刻只跑一片（≤10 条），片间留 8ms 给触摸与滚动。
/// 用户实测只要有数据加载的页面都有几率卡死——单页限流不够，
/// 多页同挂时各页分片叠加仍能饱和主线程，必须全局串行分片。
@MainActor
final class ArrivalBudget {
    static let shared = ArrivalBudget()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func chunk(_ body: @MainActor () throws -> Void) async rethrows {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        do {
            try body()
        } catch {
            release()
            throw error
        }
        // 片间让出：触摸/滚动先行，下一片随后。
        try? await Task.sleep(for: .milliseconds(8))
        release()
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// 单平台超时隔离：慢/挂的平台到时放弃（取消其任务并记日志），
/// 不拖住错峰队列与后面的平台。被放弃的加载其闸门记失败、短 TTL
/// 内不重试，手动刷新（force）可绕过。
enum PlatformTimeout {
    @MainActor
    static func run(seconds: TimeInterval, label: String,
                    body: @escaping @MainActor () async -> Void) async {
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                await body()
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return true
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if timedOut {
            DiagFlags.mark("平台加载超时隔离 \(label) 超过 \(Int(seconds))s 已放弃")
        }
    }
}
