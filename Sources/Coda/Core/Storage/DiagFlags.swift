import Foundation

/// 二分诊断开关（build 194 起，卡死定位用）。
///
/// 每个开关控制一个 177 大批次引入的新表面，**默认全部关闭**：
/// 冷启动就是最保守的形态，用户在设置 → 诊断（二分）里逐个打开、
/// 每次打开后杀后台冷启动，哪个打开就卡死，嫌疑就是哪个。
/// 开关状态与启动分步都写进运行日志（设置 → 运行日志可导出）。
enum DiagFlags {
    private static let keys = ["aurora", "coverWall", "autoScroll", "picks",
                               "listeningAnim", "homeLoad", "libraryLoad", "exploreLoad", "fpsOverlay"]
    /// Bump to force every switch back off on upgrade: a user who turned
    /// them all on is frozen out of the app and cannot reach Settings to
    /// undo it, so the reset has to happen before any switch is read.
    private static let resetVersion = 5
    private static var didResetCheck = false

    private static func ensureReset() {
        guard !didResetCheck else { return }
        didResetCheck = true
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: "diag.resetVersion") < resetVersion else { return }
        for key in keys { defaults.set(false, forKey: "diag.\(key)") }
        defaults.set(resetVersion, forKey: "diag.resetVersion")
        cacheLock.withLock { cache = [:] }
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
    static var fpsOverlay: Bool { on("fpsOverlay") }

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
    // 主线程轻量面包屑：只在关键阶段切换时写入（NSLock 仅持微秒），
    // 卡死时由后台看门狗线程直接读出，主线程不动也能定位卡在哪一段。
    private static let breadcrumbLock = NSLock()
    nonisolated(unsafe) private static var currentBreadcrumb = "launch"
    nonisolated(unsafe) private static var breadcrumbTrail: [String] = []

    static func note(_ step: String, trail: Bool = true) {
        breadcrumbLock.withLock {
            currentBreadcrumb = step
            if trail {
                breadcrumbTrail.append(step)
                if breadcrumbTrail.count > 8 { breadcrumbTrail.removeFirst(breadcrumbTrail.count - 8) }
            }
        }
    }

    private static func breadcrumbSummary() -> String {
        breadcrumbLock.withLock {
            let trail = breadcrumbTrail.suffix(5).joined(separator: " > ")
            return trail.isEmpty ? currentBreadcrumb : "\(currentBreadcrumb) [\(trail)]"
        }
    }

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
                    mark("看门狗：主线程已 \(String(format: "%.1f", gap))s 无心跳（疑似卡死，现场=\(breadcrumbSummary())）")
                    // 硬保护：主线程超 2s 无心跳时，把那些"排队等资源"的异步
                    // 请求整队放弃（如图片并发闸 LoadPermits 的排队），保证即使
                    // 某个加载再次卡住也不会继续占着名额把音乐库页拖死。
                    MainThreadStallRelay.trip()
                }
            }
        }
    }
}

/// 主线程卡死看门狗动作总线：后台看门狗线程在报告「主线程超过 2s 无心跳」时
/// 触发，让那些守着资源排队的异步请求立刻整队放弃。handler 在后台线程执行，
/// 必须自行加锁且不得触碰主线程（否则自身会卡在同样的主线程堵点上）。
enum MainThreadStallRelay {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [@Sendable () -> Void] = []

    static func register(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { handlers.append(handler) }
    }

    /// 后台线程调用：锁内拷贝 handler，锁外逐个执行。
    static func trip() {
        let snapshot = lock.withLock { handlers }
        for handler in snapshot { handler() }
    }
}

private enum GateSlotContext {
    @TaskLocal static var inPlatformLoadGate = false
}

/// 全局加载预算：任一时刻只许 1 个平台在加载（首页/音乐库/收藏/
/// 精选/到达补齐共用），且相邻两个平台之间留冷却，让主线程在
/// 两波回复转换/发布之间有喘息处理触摸与滚动。
///
/// 所有内部计数/队列状态由独立 NSLock 保护：不依赖
/// withTaskCancellationHandler / withCheckedContinuation 闭包的
/// 隐式 actor 隔离（部分 Swift 6.x 工具链 #isolation 解析为 nil 时，
/// 闭包会跑到并发线程池上，裸改 @MainActor 字典会造成数据竞争损坏）。
/// 取消在 onCancel 里同步摘除票据并恢复 continuation；槽内硬超时 +
/// @TaskLocal 防重入防名额泄漏与自死锁。
final class PlatformLoadGate: @unchecked Sendable {
    static let shared = PlatformLoadGate(limit: 1, cooldown: 0.4)
    private let limit: Int
    private let cooldown: TimeInterval
    private let lock = NSLock()
    private var running = 0
    private var lastFinished = Date.distantPast
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var order: [UUID] = []
    private var granted = Set<UUID>()
    private var cooldownTimerActive = false

    init(limit: Int, cooldown: TimeInterval = 0) {
        self.limit = limit
        self.cooldown = cooldown
    }

    func withSlot(timeout: TimeInterval? = 25, label: String = "gate",
                  _ body: @escaping @MainActor () async -> Void) async {
        if Task.isCancelled { return }
        // 非重入 limit-1 闸门的槽内再次调 withSlot：直接内联执行，不重复拿票。
        if GateSlotContext.inPlatformLoadGate {
            if !Task.isCancelled { await body() }
            return
        }
        let ticket = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                enqueueOrGrant(ticket, continuation)
            }
        } onCancel: {
            // 同步锁保护摘除，无需切回 MainActor，取消即时生效。
            cancelWaiter(ticket)
        }
        let claimed = lock.withLock { granted.remove(ticket) != nil }
        guard claimed else { return }
        // 无论 body 正常返回、被取消还是抛错都归还名额（旧代码在提前 return
        // 分支外只有一个 release，任何新分支漏写就会永久少一个名额）。
        defer { release() }
        if Task.isCancelled { return }
        DiagFlags.note("gate-body:\(label)")
        await GateSlotContext.$inPlatformLoadGate.withValue(true) {
            if let timeout {
                await PlatformTimeout.run(seconds: timeout, label: "闸门:\(label)") {
                    await body()
                }
            } else {
                await body()
            }
        }
        DiagFlags.note("gate-free", trail: false)
    }

    private func enqueueOrGrant(_ ticket: UUID, _ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if Task.isCancelled {
            lock.unlock()
            continuation.resume()
            return
        }
        if running < limit, Date().timeIntervalSince(lastFinished) >= cooldown, order.isEmpty {
            running += 1
            granted.insert(ticket)
            lock.unlock()
            continuation.resume()
            return
        }
        order.append(ticket)
        waiters[ticket] = continuation
        // 入队即尝试排冷却唤醒：修复 release() 时队列为空未启动冷却计时、
        // 随后冷却窗内到达的请求永远挂在队列里无人 pump 的死锁。
        scheduleCooldownLocked()
        lock.unlock()
    }

    private func cancelWaiter(_ ticket: UUID) {
        lock.lock()
        guard let continuation = waiters.removeValue(forKey: ticket) else {
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume()
    }

    private func release() {
        lock.lock()
        lastFinished = Date()
        if running > 0 { running -= 1 }
        let ready = pumpLocked()
        lock.unlock()
        // 绝不在持锁时 resume：resume 可能同步 hop 到 MainActor，主线程堵着时
        // 这里会变成持锁等待，把整个闸门连同后台线程一起拖住。
        for continuation in ready { continuation.resume() }
    }

    /// Caller holds `lock`. Returns the waiters just granted; caller resumes
    /// them after unlocking.
    private func pumpLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        while running < limit, !order.isEmpty {
            if cooldown > 0, Date().timeIntervalSince(lastFinished) < cooldown {
                scheduleCooldownLocked()
                return ready
            }
            let ticket = order.removeFirst()
            guard let continuation = waiters.removeValue(forKey: ticket) else { continue }
            running += 1
            granted.insert(ticket)
            ready.append(continuation)
        }
        if running == 0, waiters.isEmpty {
            cooldownTimerActive = false
        }
        return ready
    }

    /// Caller holds `lock`.
    private func scheduleCooldownLocked() {
        guard !cooldownTimerActive, cooldown > 0, running < limit, !order.isEmpty else { return }
        let remaining = max(0, cooldown - Date().timeIntervalSince(lastFinished))
        guard remaining > 0 else { return }
        cooldownTimerActive = true
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.cooldownTimerActive = false
            let ready = self.pumpLocked()
            self.lock.unlock()
            for continuation in ready { continuation.resume() }
        }
    }
}

/// 全局数据到达预算：所有页面的回复转换/注册分片共用一道闸，
/// 任一时刻只跑一片，片间留 12ms（连续 8 片后让 45ms）给触摸与滚动。
/// 队列状态同样由 NSLock 保护，避免跨闭包并发读写损坏。
final class ArrivalBudget: @unchecked Sendable {
    static let shared = ArrivalBudget()
    private let lock = NSLock()
    private var busy = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var order: [UUID] = []
    private var granted = Set<UUID>()
    private var chunksSinceBreath = 0

    func chunk(_ body: @MainActor () throws -> Void) async rethrows {
        if Task.isCancelled { return }
        let ticket = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                } else if !busy, order.isEmpty {
                    busy = true
                    granted.insert(ticket)
                    lock.unlock()
                    continuation.resume()
                } else {
                    order.append(ticket)
                    waiters[ticket] = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = waiters.removeValue(forKey: ticket)
            lock.unlock()
            continuation?.resume()
        }
        let claimed = lock.withLock { granted.remove(ticket) != nil }
        guard claimed else { return }
        do {
            if !Task.isCancelled { try await body() }
        } catch {
            finishChunk()
            throw error
        }
        // 片间让出：触摸/滚动先行；连续第 8 片额外多让一口气，避免
        // 多路数据持续到达时 8ms 间隔仍然把主线程排在满载状态。
        let breath = lock.withLock { () -> Bool in
            chunksSinceBreath += 1
            if chunksSinceBreath >= 8 { chunksSinceBreath = 0; return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(breath ? 45 : 12))
        finishChunk()
    }

    private func finishChunk() {
        lock.lock()
        var nextContinuation: CheckedContinuation<Void, Never>?
        while !order.isEmpty {
            let next = order.removeFirst()
            guard let continuation = waiters.removeValue(forKey: next) else { continue }
            granted.insert(next)
            nextContinuation = continuation
            break
        }
        if nextContinuation == nil { busy = false }
        lock.unlock()
        nextContinuation?.resume()
    }
}

/// 单平台超时隔离：慢/挂的平台到时放弃（取消其任务并记日志），
/// 不拖住错峰队列与后面的平台。被放弃的加载其闸门记失败、短 TTL
/// 内不重试，手动刷新（force）可绕过。
///
/// `withTaskGroup` joins every child task on scope exit even after
/// `cancelAll()`: when the inner plugin call ignored cancellation, a
/// 25s timeout returned after the inner work finally finished (often
/// minutes) and kept its load gate slot. Here timeout resumes at once
/// and cancels the work task without waiting for it.
enum PlatformTimeout {
    private final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var work: Task<Void, Never>?
        private var timer: Task<Void, Never>?
        private var settled = false
        private var settledValue = false

        func setContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
            lock.lock()
            if settled {
                let value = settledValue
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func setWork(_ work: Task<Void, Never>) {
            lock.lock()
            self.work = work
            let shouldCancel = settled
            lock.unlock()
            if shouldCancel { work.cancel() }
        }

        func setTimer(_ timer: Task<Void, Never>) {
            lock.lock()
            self.timer = timer
            let shouldCancel = settled
            lock.unlock()
            if shouldCancel { timer.cancel() }
        }

        func finish(timedOut: Bool) {
            let pending = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                if settled { return (nil, nil, nil) }
                settled = true
                settledValue = timedOut
                return (continuation, timer, work)
            }
            guard let continuation = pending.0 else { return }
            pending.1?.cancel()
            continuation.resume(returning: timedOut)
            if timedOut { pending.2?.cancel() }
        }

        func cancelAll() {
            let pending = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                if settled { return (nil, nil, nil) }
                settled = true
                settledValue = false
                return (continuation, work, timer)
            }
            pending.1?.cancel()
            pending.2?.cancel()
            pending.0?.resume(returning: false)
        }
    }

    @MainActor
    static func run(seconds: TimeInterval, label: String,
                    body: @escaping @MainActor () async -> Void) async {
        let race = Race()
        let timedOut = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                race.setContinuation(continuation)
                let work = Task { @MainActor in
                    await body()
                    race.finish(timedOut: false)
                }
                race.setWork(work)
                let timer = Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .seconds(seconds))
                    if !Task.isCancelled { race.finish(timedOut: true) }
                }
                race.setTimer(timer)
            }
        } onCancel: {
            race.cancelAll()
        }
        if timedOut {
            DiagFlags.mark("平台加载超时隔离 \(label) 超过 \(Int(seconds))s 已取消并释放名额")
        }
    }
}
