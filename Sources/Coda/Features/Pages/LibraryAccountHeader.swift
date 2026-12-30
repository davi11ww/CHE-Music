import SwiftUI

/// One signed-in platform's account as the library header shows it.
struct LibraryAccountEntry: Identifiable, Equatable {
    let provider: MusicProvider
    let nickname: String
    let avatarURL: String?
    var id: MusicProvider { provider }

    init(provider: MusicProvider, nickname: String, avatarURL: String?) {
        self.provider = provider
        self.nickname = nickname
        // Plain-http avatars are blocked by ATS and render as empty
        // circles; the same hosts serve https.
        self.avatarURL = avatarURL.map {
            $0.hasPrefix("http://") ? "https://" + $0.dropFirst(7) : $0
        }
    }
}

extension LibraryAccountEntry {
    /// Every signed-in, enabled account, in the user's platform order.
    @MainActor static var enabled: [LibraryAccountEntry] {
        let mode = AggregateMode.shared, account = AccountStore.shared
        return mode.providers.compactMap { provider in
            if provider == account.provider, let profile = account.profile {
                return LibraryAccountEntry(provider: provider, nickname: profile.nickname, avatarURL: profile.avatarUrl)
            }
            guard let item = mode.account(of: provider) else { return nil }
            return LibraryAccountEntry(provider: provider, nickname: item.nickname, avatarURL: item.avatarURL)
        }
    }
}

/// A shortcut beyond cloud, recents and downloads: a labeled capsule where the
/// header has room, else an item of its "more" menu.
struct LibraryShortcut: Identifiable {
    let title: String
    let icon: String
    let action: () -> Void
    var id: String { icon }
}

/// Every signed-in platform at the top of the library at once: the avatars on
/// the left, the platforms' marks and the first account's name on the right,
/// then the shortcuts. The accounts are shown, not tapped.
struct LibraryAccountHeader: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let hasCloud: Bool
    let onLogin: () -> Void
    let onCloud: () -> Void
    let onRecents: () -> Void
    let onDownloads: () -> Void
    /// Shortcuts that sit behind "more" where the row is narrow.
    let extras: [LibraryShortcut]
    /// Phone profile card: one modest avatar, name over the platform
    /// marks, and the four functions as an equal-width row below —
    /// the side-by-side layout squeezed everything into the right
    /// column and read as crooked on a phone.
    var phoneCard = false

    @ObservedObject private var history = LocalPlaybackHistory.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var width: CGFloat = 0
    @State private var shortcutsWidth: CGFloat = 0
    /// The labeled rows' natural widths, read off `shortcutRulers`.
    @State private var fullRowWidth: CGFloat = .infinity
    @State private var mainRowWidth: CGFloat = .infinity

    /// The avatar's side, which is also the right column's height: the platform
    /// line sits on the avatar's top edge and the shortcuts on its bottom edge.
    static var height: CGFloat { 100 }
    /// From this width on, every account's avatar is laid out side by side.
    private static let wideWidth: CGFloat = 600

    private var isWide: Bool { width >= Self.wideWidth }

    var body: some View {
        Group {
            if phoneCard {
                phoneBody
            } else {
                HStack(alignment: .center, spacing: Theme.Spacing.component) {
                    LibraryAvatarStack(entries: entries, side: Self.height, fansOut: isWide)
                    VStack(alignment: .leading, spacing: 0) {
                        platformLine
                        Spacer(minLength: 2)
                        nameLine
                        Spacer(minLength: 2)
                        shortcuts
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .frame(height: Self.height)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var phoneBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                LibraryAvatarStack(entries: Array(entries.prefix(1)), side: 64, fansOut: false)
                VStack(alignment: .leading, spacing: 6) {
                    nameLine
                    platformLine
                }
                Spacer(minLength: 0)
            }
            circleRow
        }
    }

    @ViewBuilder
    private var platformLine: some View {
        Group {
            if entries.count > 1 {
                HStack(spacing: 6) {
                    ForEach(entries) { PlatformMark(provider: $0.provider, size: 16) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(entries.map(\.provider.name).joined(separator: "、"))
            } else if let provider = entries.first?.provider {
                HStack(spacing: 6) {
                    PlatformMark(provider: provider, size: 16)
                    Text(provider.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 6) {
                    AppIconImage(cornerRadius: 4)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: "Coda")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(height: 16)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var nameLine: some View {
        if let first = entries.first {
            Text(first.nickname)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.tail)
        } else {
            Button(action: onLogin) {
                Text("登录 Coda")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .buttonStyle(.plain)
        }
    }

    /// The widest row that fits: every shortcut labeled, then the three main ones
    /// labeled with the rest behind "more", then four equally spaced circles.
    ///
    /// Not a `ViewThatFits`: it rebuilds its candidates on every measurement, and
    /// on iOS 18 a `Menu` among them invalidates the layout each time it is
    /// rebuilt. The library tab stays mounted, so that loop held the main thread
    /// at 100% CPU on every page from launch on. Static labels are measured
    /// instead, and only the row on screen is ever built.
    private var shortcuts: some View {
        Group {
            if fullRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: true)
            } else if mainRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: false)
            } else {
                circleRow
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        // `minWidth: 0` keeps a wide row from stretching the width it is chosen by.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shortcutsWidth = $0 }
        .background { shortcutRulers }
    }

    private var shortcutRulers: some View {
        ZStack {
            labeledRowRuler(includingExtras: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullRowWidth = $0 }
            labeledRowRuler(includingExtras: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { mainRowWidth = $0 }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// `labeledRow`'s size without its buttons, menu and glass.
    private func labeledRowRuler(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            LibraryShortcutCapsuleLabel(title: String(localized: "云盘"), icon: "icloud")
            LibraryShortcutCapsuleLabel(title: String(localized: "最近"), icon: "clock")
            LibraryShortcutCapsuleLabel(title: String(localized: "下载"), icon: "arrow.down")
            if includingExtras {
                ForEach(extras) { LibraryShortcutCapsuleLabel(title: $0.title, icon: $0.icon) }
            } else if !extras.isEmpty {
                Color.clear.frame(width: LibraryShortcutCapsule.height, height: LibraryShortcutCapsule.height)
            }
        }
        .fixedSize()
    }

    private static let labeledRowSpacing: CGFloat = 8

    // These push a page: static glass with a press scale, since interactive glass
    // keeps animating its touch response under the push on iOS 26.
    private func labeledRow(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            cloudButton { LibraryShortcutCapsule(title: String(localized: "云盘"), icon: "icloud") }
            Button(action: onRecents) { LibraryShortcutCapsule(title: String(localized: "最近"), icon: "clock") }
                .buttonStyle(.pressable)
            Button(action: onDownloads) { LibraryShortcutCapsule(title: String(localized: "下载"), icon: "arrow.down") }
                .buttonStyle(.pressable)
            if includingExtras {
                ForEach(extras) { extra in
                    Button(action: extra.action) { LibraryShortcutCapsule(title: extra.title, icon: extra.icon) }
                        .buttonStyle(.pressable)
                }
            } else if !extras.isEmpty {
                moreMenu(side: LibraryShortcutCapsule.height)
            }
        }
        .fixedSize()
    }

    /// QQ-Music-style function row: icon on top, name and count below.
    private var circleRow: some View {
        HStack(spacing: 0) {
            cloudButton { functionLabel(icon: "icloud", title: String(localized: "云盘"), count: nil) }
            if !phoneCard { Spacer(minLength: 8) }
            Button(action: onRecents) {
                functionLabel(icon: "clock", title: String(localized: "最近"), count: history.records.count)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("最近")
            if !phoneCard { Spacer(minLength: 8) }
            Button(action: onDownloads) {
                functionLabel(icon: "arrow.down", title: String(localized: "下载"), count: downloads.downloadedTracks.count)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("下载")
            if !extras.isEmpty {
                if !phoneCard { Spacer(minLength: 8) }
                Menu {
                    ForEach(extras) { extra in
                        Button(action: extra.action) { Label(extra.title, systemImage: extra.icon) }
                    }
                } label: {
                    functionLabel(icon: "ellipsis", title: String(localized: "更多"), count: nil)
                }
                .accessibilityLabel("更多操作")
            }
        }
    }

    private func functionLabel(icon: String, title: String, count: Int?) -> some View {
        VStack(spacing: 3) {
            // Fixed icon slot: short glyphs (ellipsis) otherwise sit
            // lower and crowd the title while taller icons align.
            Image(systemName: icon)
                .font(.system(size: 21, weight: .semibold))
                .frame(height: 26)
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .lineLimit(1)
        }
        .frame(minWidth: 56, maxWidth: phoneCard ? .infinity : nil)
        .contentShape(Rectangle())
    }

    private func cloudButton(@ViewBuilder label: () -> some View) -> some View {
        Button(action: onCloud, label: label)
            .buttonStyle(.pressable)
            .disabled(!hasCloud)
            .opacity(hasCloud ? 1 : 0.4)
            .accessibilityLabel("云盘")
            .accessibilityIdentifier("profileCloud")
    }

    private func moreMenu(side: CGFloat) -> some View {
        Menu {
            ForEach(extras) { extra in
                Button(action: extra.action) { Label(extra.title, systemImage: extra.icon) }
            }
        } label: {
            LibraryShortcutCircle(icon: "ellipsis", interactive: true, side: side)
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .accessibilityLabel("更多操作")
    }
}

/// One round icon-only shortcut.
private struct LibraryShortcutCircle: View {
    let icon: String
    /// Only the menu keeps the glass's own touch response; it opens in place.
    var interactive = false
    var side: CGFloat = 48

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: side * 20 / 48, weight: .semibold))
            .frame(width: side, height: side)
            .libraryGlass(in: Circle(), interactive: interactive)
    }
}

/// One shortcut as an icon and its name in a capsule, for wide headers.
private struct LibraryShortcutCapsule: View {
    static let height: CGFloat = 44
    let title: String
    let icon: String

    var body: some View {
        LibraryShortcutCapsuleLabel(title: title, icon: icon)
            .libraryGlass(in: Capsule())
    }
}

/// The capsule's content at its full size, without the glass.
private struct LibraryShortcutCapsuleLabel: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: LibraryShortcutCapsule.height)
    }
}

extension View {
    /// The one surface every button of the library page sits on. On iOS before 26
    /// the glass does not take taps, so the shape does (see AGENTS.md).
    func libraryGlass(in shape: some Shape, interactive: Bool = false) -> some View {
        #if os(macOS)
        compatGlass(in: shape)
            .contentShape(Rectangle())
        #else
        compatGlass(interactive: interactive, in: shape)
            .contentShape(shape)
        #endif
    }
}

/// Every signed-in account's avatar, the first one in front. Wide, they all sit
/// side by side; narrow, at most two peek out from behind the first. Shown only:
/// the stack takes no taps.
private struct LibraryAvatarStack: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let side: CGFloat
    let fansOut: Bool

    private var step: CGFloat { fansOut ? side * 0.4 : 14 }
    private var shownBehind: Int { min(max(entries.count - 1, 0), fansOut ? entries.count : 2) }

    var body: some View {
        let behind = shownBehind
        ZStack(alignment: .leading) {
            if entries.isEmpty {
                placeholder
                    .frame(width: side, height: side)
                    .clipShape(Circle())
            }
            ForEach(Array(entries.prefix(behind + 1).enumerated()), id: \.element.id) { depth, entry in
                avatar(entry)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: depth == 0 ? 1 : 2))
                    .scaleEffect(fansOut ? 1 : 1 - CGFloat(depth) * 0.12, anchor: .trailing)
                    .offset(x: CGFloat(depth) * step)
                    .opacity(fansOut || depth == 0 ? 1 : 0.75 - Double(depth) * 0.15)
                    .zIndex(Double(entries.count - depth))
            }
        }
        .frame(width: side + CGFloat(behind) * step, height: side, alignment: .leading)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: fansOut)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entries.isEmpty ? String(localized: "未登录") : entries.map(\.nickname).joined(separator: "、"))
    }

    @ViewBuilder
    private func avatar(_ entry: Entry) -> some View {
        // Some platforms hand back an empty or whitespace avatar URL;
        // treat those as missing so the placeholder shows instead of
        // an empty outlined circle.
        let raw = entry.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        CachedAsyncImage(url: raw.flatMap { $0.isEmpty ? nil : URL(string: $0) }) { placeholder }
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.primary.opacity(0.14))
            Image(systemName: "person.fill")
                .font(.system(size: side * 0.42))
                .foregroundStyle(.primary.opacity(0.55))
        }
    }
}
