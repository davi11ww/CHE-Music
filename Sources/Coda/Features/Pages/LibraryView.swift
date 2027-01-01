import SwiftUI

// The same library page is used by phone tabs and compact windows.

struct LibraryView: View {
    @Binding var showLogin: Bool
    @Environment(\.openDestination) private var openDestination
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var history = LocalPlaybackHistory.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showSettings = false

    var phoneLayout = PhonePageLayout()
    private var isPhone: Bool { phoneLayout.isEnabled }

    var body: some View {
        libraryPage
        .background {
            // Pure aurora behind the library on phone (the page itself is
            // transparent there); iPad/Mac keep the artwork backdrop.
            // Its own view: the home model publishes often while loading,
            // and observing it here rebuilt the whole library page (and
            // froze it) on every home update.
            if isPhone {
                LibraryAuroraBackground()
            }
        }
        .textCase(nil)
        .onAppear { DiagFlags.mark("音乐库 appear") }
        .appTabRootNavigationTitle(String(localized: "音乐库"))
        // key 只跟账号会话走。之前把 libraryRevision / playbackRevision 拼进
        // key：每次资料库刷新、每次播放上报（云历史 0.25s 一条）、收藏/歌单
        // 变动都会改 context → `.task(id:)` 取消并重启整个音乐库刷新链。30 秒
        // 反复切页/滑动后，上一轮还没收尾的新一轮又叠上来，发布风暴把主线程
        // 挤死。资料库变化仍会经 `.panelDataChanged` → 8s 节流 `runForRevision`
        // 触发刷新，不需要靠换 key 来强制重启。
        .panelRefresh(key: "ios-library:\(account.sessionRevision)") { force in
            await refresh(force: force)
            // 收藏排在歌单之后，不抢全局加载预算。
            await AggregateCollections.shared.refresh(force: force)
        }
        .toolbar {
            if isPhone {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .navigationTitle("设置")
                    .navigationDestination(for: Destination.self) { destination in
                        // Settings only links to its own pages; the rest goes through openDestination below.
                        if case .settings(let page) = destination { SettingsPageView(page: page) }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                showSettings = false
                            }
                        }
                    }
            }
            .modifier(SettingsDestinationRouting { destination in
                showSettings = false
                openDestination(destination)
            })
        }
    }

    private func refresh(force: Bool) async {
        DiagFlags.mark("library.refresh force=\(force)")
        guard !Task.isCancelled else { return }
        // 正式功能，不受诊断开关控制。缓存先行，手动刷新/进入页面
        // 的自动触发由 PanelRefreshModifier 在页面可见时才启动。
        // Opening the library always asks for its data. The old
        // profile-statistics shortcut returned after the sublists, so
        // playlists depended on bootstrap/home having loaded them —
        // arriving here first (or after a slow cold start) showed
        // zeros and 「暂无歌单」. The refresh gates keep repeats cheap.
        // 进音乐库优先各平台歌单：缓存先行摆出来，错峰激活提前
        // （仍逐个、间隔 4s），其他平台歌单与基准一起刷新。
        aggregate.seedCachedLibraries()
        PluginManager.shared.kickStaggeredActivation(reason: "进入音乐库", initialDelay: 0, interval: 4)
        async let historyLoad: Void = LocalPlaybackHistory.shared.load()
        await account.refreshLibrary(force: force)
        // 音乐库要看全量歌单：首批截断的从缓存展开（无请求）。
        aggregate.expandLibraries()
        if account.provider.supports(.collectionArtists) { await account.refreshSublists(force: force) }
        await historyLoad
    }

    private var libraryPage: some View {
        let entries = LibraryAccountEntry.enabled
        return ProfileDetailPage(artworkBackdropURL: isPhone ? nil : entries.first?.avatarURL,
                                 usesArtworkBackdrop: !isPhone,
                                 transparentBackground: isPhone) {
            // Its own stack, so the title can lift it on phone/compact; same spacing as the page's.
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                // The section spacing, then the account header's top padding.
                AppTabRootTitleHeader(pageGapBelow: Theme.Spacing.section + Theme.Spacing.component)
                accountHeader(entries: entries)
                    .padding(.horizontal, phoneLayout.contentInset)
                    .padding(.top, Theme.Spacing.component)
                if !aggregate.providers.isEmpty { AggregateLibrarySections() }
                PlayerClearanceSpacer()
                if isPhone {
                    // The floating player bar plus tab bar cover the
                    // last platform rows; the iOS 26 safe-area inset
                    // alone does not clear both, so leave room to
                    // scroll the final row fully above them.
                    Color.clear.frame(height: 140)
                }
            }
            .appTabRootTitleLift()
        }
    }

    /// QQ 音乐式个人卡：头像/昵称/功能行框进一张卡，虚线下是真实数据
    /// （最近播放、下载、关联平台数），不造会员中心一类假功能。
    @ViewBuilder
    private func accountHeader(entries: [LibraryAccountEntry]) -> some View {
        if isPhone {
            VStack(alignment: .leading, spacing: 14) {
                accountHeaderContent(entries: entries)
                Divider().overlay(.white.opacity(0.14))
                HStack(spacing: 0) {
                    profileStat(value: history.records.count, label: "本地最近")
                    profileStat(value: downloads.downloadedTracks.count, label: "已下载")
                    profileStat(value: entries.count, label: "关联平台")
                }
            }
            .padding(18)
            // A plain translucent fill, not a material: a live blur over
            // the drifting aurora re-blurs every frame and the page
            // stutters while it loads.
            .background(.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        } else {
            accountHeaderContent(entries: entries)
        }
    }

    private func profileStat(value: Int, label: String) -> some View {
        VStack(alignment: .center, spacing: 2) {
            Text("\(value)")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func accountHeaderContent(entries: [LibraryAccountEntry]) -> some View {
        LibraryAccountHeader(
            entries: entries,
            hasCloud: aggregate.hasCloud,
            onLogin: { showLogin = true },
            onCloud: { openPhoneShortcut(.cloud) },
            onRecents: { openPhoneShortcut(.recents, requiresLogin: false) },
            onDownloads: { openPhoneShortcut(.downloaded, requiresLogin: false) },
            extras: profileExtras,
            phoneCard: isPhone
        )
    }

    private func openPhoneShortcut(_ destination: Destination, requiresLogin: Bool = true) {
        if requiresLogin && !account.hasAuthCookie {
            showLogin = true
        } else {
            openDestination(destination)
        }
    }

    private var profileExtras: [LibraryShortcut] {
        var extras: [LibraryShortcut] = []
        if !aggregate.providers.isEmpty {
            extras.append(LibraryShortcut(title: String(localized: "我的收藏"), icon: "star") {
                openPhoneShortcut(.collections, requiresLogin: false)
            })
        }
        if account.provider.supports(.playRanking), isPhone {
            extras.append(LibraryShortcut(title: String(localized: "播放排行"), icon: "chart.bar") {
                openPhoneShortcut(.playRanking)
            })
        }
        extras.append(LibraryShortcut(title: String(localized: "听歌报告"), icon: "chart.pie") {
            openPhoneShortcut(.listeningReport, requiresLogin: false)
        })
        return extras
    }
}

/// Hands the settings sheet a navigation action that stays equal across body
/// passes. The router is held here, not as `LibraryView`'s own `@State`:
/// `LibraryView` is a tab root rebuilt on every window body pass, and a fresh
/// reference-typed initial value made each copy differ from the last. The
/// iOS 26 TabView then reconfigured itself on every pass, swapping in a new,
/// still empty mini player accessory, so opening the player found no zoom
/// source and grew it out of the middle of the screen.
private struct SettingsDestinationRouting: ViewModifier {
    let handler: (Destination) -> Void
    @State private var router = DestinationRouter()

    func body(content: Content) -> some View {
        content.environment(\.openDestination, router.action(handler))
    }
}

/// The library's aurora, observing the home model by itself so home
/// loading updates never rebuild the library page.
private struct LibraryAuroraBackground: View {
    @ObservedObject private var homeModel = AggregateHomeModel.shared

    var body: some View {
        AuroraBackdropView(coverURLs: homeModel.ambientCoverURLs, module: "音乐库")
    }
}
