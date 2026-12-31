import Combine
import SwiftUI

/// A successful response alone makes a resource fresh. Tickets prevent superseded
/// or cancelled work from committing, including changes within the same account.
@MainActor
final class PanelRefreshGate {
    struct Ticket: Equatable { let id = UUID(); let key: String }
    private var current: Ticket?
    private var successfulKey: String?
    private var fetchedAt: Date?
    private var failedKey: String?
    private var failedAt: Date?

    func begin(key: String, lifetime: TimeInterval, force: Bool = false, now: Date = Date()) -> Ticket? {
        if !force {
            if current?.key == key { return nil }
            if successfulKey == key, let fetchedAt, now.timeIntervalSince(fetchedAt) < lifetime { return nil }
            // A failing module must not re-run the whole wave every
            // panel-refresh tick: short failure TTL.
            if failedKey == key, let failedAt, now.timeIntervalSince(failedAt) < min(lifetime, 120) { return nil }
        }
        let ticket = Ticket(key: key)
        current = ticket
        return ticket
    }

    var isBusy: Bool { current != nil }
    func isCurrent(_ ticket: Ticket) -> Bool { current == ticket }
    func accepts(_ ticket: Ticket) -> Bool { isCurrent(ticket) && !Task.isCancelled }
    func finish(_ ticket: Ticket, success: Bool) {
        guard current == ticket else { return }
        if success && !Task.isCancelled { successfulKey = ticket.key; fetchedAt = Date(); failedKey = nil }
        else if !Task.isCancelled { failedKey = ticket.key; failedAt = Date() }
        current = nil
    }
    func invalidate() { successfulKey = nil; fetchedAt = nil; failedKey = nil; failedAt = nil; current = nil }
}

extension Notification.Name {
    static let panelDataChanged = Notification.Name("Coda.panelDataChanged")
}

#if DEBUG
/// UI tests hold real initial loading states until their screenshot has been
/// captured. This gate is dormant without the explicit test launch flag and
/// releases automatically if a test disconnects; it never changes account data.
@MainActor
private enum SkeletonLayoutUITestGate {
    private static var pending: Set<String> = []
    private static var released: Set<String> = []
    private static let enabled: Bool = {
        guard ProcessInfo.processInfo.environment["CODA_UI_TEST_SKELETONS"] == "1" else { return false }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in releasePending() }
        }, "wow.caicai.coda.ui-tests.release-skeletons" as CFString, nil, .deliverImmediately)
        return true
    }()

    private static func releasePending() { released.formUnion(pending) }

    static func waitIfRequested(key: String) async -> Bool {
        let kind = String(key.prefix { $0 != ":" })
        guard enabled, ["home", "collections", "album", "artist"].contains(kind),
              !released.contains(kind) else { return !Task.isCancelled }
        pending.insert(kind)
        let deadline = Date().addingTimeInterval(60)
        while !released.contains(kind), Date() < deadline {
            do { try await Task.sleep(nanoseconds: 50_000_000) }
            catch { return false }
        }
        return !Task.isCancelled
    }
}
#endif

/// Exposes only `DownloadManager.network` so every page using `panelRefresh`
/// does not re-evaluate when download jobs or collections change.
@MainActor
private final class DownloadNetworkObserver: ObservableObject {
    static let shared = DownloadNetworkObserver()
    @Published private(set) var network: DownloadNetworkState

    private init() {
        let downloads = DownloadManager.shared
        network = downloads.network
        downloads.$network.removeDuplicates().assign(to: &$network)
    }
}

/// Runs only while the page is mounted and active. Every resource decides its
/// own expiry; foreground/network transitions merely ask it to check freshness.
private struct PanelRefreshModifier: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.tabVisibility) private var tabVisibility
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var networkObserver = DownloadNetworkObserver.shared
    @State private var revision = 0
    @State private var tabVisible = true
    @State private var wasBackgrounded = false
    @State private var inflight = Inflight()
    let key: String

    /// Models skip a request while an identical one is in flight. A context change
    /// cancels that request, so the next pass must wait for it to unwind; otherwise
    /// the new pass is skipped and the cancelled one discards its results.
    @MainActor private final class Inflight {
        var task: Task<Void, Never>?
        var isForce = false
        var needsForce = false
        var generation = 0
        var lastRevisionRun = Date.distantPast
    }

    /// `.panelDataChanged`（喜欢、历史、播放上报等）只发节流后的普通
    /// 刷新请求，不再通过改 `revision` 触发 `.task(id:)` 取消重启。
    /// 之前每次通知都会改变 `context` 字符串：在飞任务被 cancel，新
    /// `.task` 立刻又 `run()`，多个面板在十几秒数据集中到达时反复
    /// 取消-重启-排队，放大主线程发布与加载风暴。
    @MainActor
    private func runForRevision() async {
        guard phase == .active, tabVisible else { return }
        let now = Date()
        guard now.timeIntervalSince(inflight.lastRevisionRun) >= 8 else { return }
        inflight.lastRevisionRun = now
        await run()
    }

    /// Plain passes join the work in flight; a force pass (pull to
    /// refresh) cancels a plain pass and takes over instead of running a
    /// second copy beside it.
    ///
    /// 关键改动（build 218）：**绝不 `await previous.value`**。上一轮 work 里
    /// 可能挂着不响应取消的非结构化刷新（平台波次 / 闸门冷却 / 歌单同步），
    /// 旧代码会让新一轮 run()（以及所有在这里等待的面板）无限期挂在旧的
    /// work 上：切页/滑动的 `.task(id:)` 取消重启只会叠出更多等待者，30 秒
    /// 后主线程被刷新链的发布挤死。现在旧的被取消就立即放手（代际号让旧
    /// 一轮回来时不再清理新状态），force 若撞上在飞的 force 则记 `needsForce`
    /// 待其收尾后再补跑一轮。
    @MainActor
    private func run(force: Bool = false) async {
        if let previous = inflight.task {
            // 上一轮的宿主 `.task` 已被取消（切 tab / 页面换上下文）或本次是
            // force 接管：立刻放手开新一轮，不等旧 work 收尾。
            if previous.isCancelled || (force && !inflight.isForce) {
                previous.cancel()
                inflight.task = nil
                inflight.isForce = false
            } else {
                if force { inflight.needsForce = true }
                return
            }
        }
        guard !Task.isCancelled else { return }
        inflight.generation += 1
        let generation = inflight.generation
        let work = Task { await action(force) }
        inflight.task = work
        inflight.isForce = force
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard inflight.generation == generation else { return }
        inflight.task = nil
        inflight.isForce = false
        if inflight.needsForce, !Task.isCancelled {
            inflight.needsForce = false
            await run(force: true)
        }
    }
    let action: (Bool) async -> Void

    private var context: String {
        "\(key):\(account.offlineScope ?? "pending"):\(phase):\(networkObserver.network.connected)"
    }

    func body(content: Content) -> some View {
        content
            .refreshable { await run(force: true) }
            .onReceive(NotificationCenter.default.publisher(for: .panelDataChanged)) { _ in revision += 1 }
            .onChange(of: revision) { Task { await runForRevision() } }
            .onChange(of: phase) { _, newPhase in
                if newPhase == .background { wasBackgrounded = true }
            }
            .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
            // All four tab roots stay mounted in the custom pager. Only the
            // tab actually on screen may run automatic refresh work; a hidden
            // tab cancels its in-flight pass and refreshes when it becomes
            // visible again. Pull-to-refresh still runs on demand.
            .task(id: "\(context)|visible:\(tabVisible)") {
                guard phase == .active, tabVisible else { return }
                // Foreground recovery tiers: the first frame belongs to the
                // current screen/player/lyrics. Automatic panel refreshes
                // that were parked while backgrounded are spread over
                // 40...390 ms by a stable key-derived slot (and stay
                // cancellable/coalesced), instead of all firing in the same
                // run-loop turn as the return transition. Initial launch
                // (never backgrounded) keeps its existing zero-delay path so
                // the build 230 cold-start cache-first home flow is unchanged.
                if wasBackgrounded {
                    wasBackgrounded = false
                    let slot = key.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % 6
                    let delayMS = 40 + slot * 70
                    do { try await Task.sleep(nanoseconds: UInt64(delayMS) * 1_000_000) }
                    catch { return }
                    guard phase == .active, tabVisible else { return }
                }
                repeat {
                    #if DEBUG
                    guard await SkeletonLayoutUITestGate.waitIfRequested(key: key) else { return }
                    #endif
                    await run()
                    guard !Task.isCancelled else { return }
                    guard !networkObserver.network.isKnown || networkObserver.network.connected else { return }
                    do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    catch { return }
                } while !Task.isCancelled
            }
    }
}

extension View {
    func panelRefresh(key: String, action: @escaping (Bool) async -> Void) -> some View {
        modifier(PanelRefreshModifier(key: key, action: action))
    }
}

@MainActor
final class PanelResource<Value>: ObservableObject {
    @Published private(set) var value: Value
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    private let empty: Value
    private var scope: String?
    private let gate = PanelRefreshGate()

    init(_ empty: Value) { self.empty = empty; value = empty }

    func invalidate() { gate.invalidate() }
    func reset() {
        gate.invalidate(); value = empty; error = nil; isLoading = false; scope = nil
    }

    func load(lifetime: TimeInterval, key: String = "", force: Bool = false,
              fetch: () async throws -> Value) async {
        let authentication = MusicProviderContext.shared.authenticationKey
        let accountScope = AccountStore.shared.offlineScope
        let identity = "\(accountScope ?? "pending"):\(authentication ?? "guest")"
        if scope != identity {
            gate.invalidate(); value = empty; error = nil; scope = identity
        }
        guard let ticket = gate.begin(key: identity + key, lifetime: lifetime, force: force) else { return }
        isLoading = true
        var succeeded = false
        defer {
            if gate.isCurrent(ticket) { isLoading = false }
            gate.finish(ticket, success: succeeded)
        }
        do {
            let fresh = try await fetch()
            guard gate.accepts(ticket), authentication == MusicProviderContext.shared.authenticationKey,
                  accountScope == AccountStore.shared.offlineScope else { return }
            value = fresh; error = nil; succeeded = true
        } catch {
            guard gate.accepts(ticket), authentication == MusicProviderContext.shared.authenticationKey else { return }
            self.error = error.localizedDescription
        }
    }
}

@MainActor
enum SidebarResources {
    // Survives unmounting the account page, unlike its local notification state.
    static private(set) var playbackRevision = UUID()
    /// Each account's history on its own platform.
    private static var recents: [String: PanelResource<[RecentSongPlayRecord]>] = [:]
    static func recents(_ provider: MusicProvider, userID: String) -> PanelResource<[RecentSongPlayRecord]> {
        let key = "\(provider.rawValue):\(userID)"
        if let resource = recents[key] { return resource }
        let resource = PanelResource<[RecentSongPlayRecord]>([])
        recents[key] = resource
        return resource
    }
    /// Each account's cloud drive on its own platform.
    private static var clouds: [String: PanelResource<CloudPage?>] = [:]
    static func cloud(_ provider: MusicProvider, userID: String) -> PanelResource<CloudPage?> {
        let key = "\(provider.rawValue):\(userID)"
        if let resource = clouds[key] { return resource }
        let resource = PanelResource<CloudPage?>(nil)
        clouds[key] = resource
        return resource
    }
    static let daily = PanelResource<[Track]>([])

    static func resetAccount() { recents.values.forEach { $0.reset() }; clouds.values.forEach { $0.reset() }; daily.reset() }

    static func libraryChanged() {
        AccountStore.shared.invalidateLibrary()
        NotificationCenter.default.post(name: .panelDataChanged, object: nil)
    }

    static func playbackChanged() {
        playbackRevision = UUID()
        recents.values.forEach { $0.invalidate() }
        NotificationCenter.default.post(name: .panelDataChanged, object: nil)
    }

    static func dailyPeriod(now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let shifted = now.addingTimeInterval(-6 * 3600)
        return String(calendar.startOfDay(for: shifted).timeIntervalSince1970)
    }
}

/// Keep stale content usable while making a failed background refresh visible.
struct PanelRefreshFailure: View {
    let message: String?
    let retry: () -> Void
    var body: some View {
        if let message {
            HStack(spacing: 12) {
                Label(message, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .font(.caption)
                    .lineLimit(2)
                Spacer()
                Button("重试", action: retry)
            }
            .padding(12)
            .background(.regularMaterial)
        }
    }
}
