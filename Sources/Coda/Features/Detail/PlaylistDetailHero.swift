// Adapted from MeloX's PlaylistDetailContent.swift at
// 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import Foundation
import SwiftUI

/// Shared collection header: search above the hero on both iPhone and iPad,
/// or a fixed centered sidebar column inside `SongCollectionSplitPage`.
struct PlaylistHeader<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    @Environment(\.detailSidebarLayout) private var sidebarLayout
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    @Binding var filter: String
    @Binding var searchFocused: Bool
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    /// Phone only: keep the search field hidden until revealed (pull-down),
    /// then show it below the action row instead of above the hero.
    var searchBelowActions = false
    var searchRevealed = true
    var zoomDestination: Destination? = nil
    var circularArtwork = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if let sidebarLayout {
            SplitDetailSidebarHeader(
                layout: sidebarLayout,
                artworkURL: artworkURL,
                title: title,
                subtitle: subtitle,
                avatarURL: avatarURL,
                metadataText: metadataText,
                searchText: $filter,
                searchFocused: $searchFocused,
                searchPlaceholder: searchPlaceholder,
                isLoading: isLoading,
                actions: actions
            )
        } else {
            Group {
                if usesWideDetailHeader {
                    IPadDetailHeader(artworkURL: artworkURL, title: title,
                                         subtitle: subtitle, avatarURL: avatarURL,
                                         metadataText: metadataText, searchText: $filter,
                                         searchFocused: $searchFocused, searchPlaceholder: searchPlaceholder,
                                         isLoading: isLoading, actions: actions)
                } else {
                    VStack(spacing: 0) {
                        if !searchBelowActions {
                            // Search is static page chrome. Keep its actual geometry rather
                            // than presenting it as the first, cover-like skeleton block.
                            PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                                  placeholder: searchPlaceholder)
                                .disabled(isLoading)
                            .padding(.horizontal, phoneLayout.contentInset)
                            .padding(.top, Theme.Spacing.small)
                        }

                        PlaylistDetailHero(artworkURL: artworkURL, title: title,
                                               subtitle: subtitle, avatarURL: avatarURL,
                                               metadataText: metadataText,
                                               circularArtwork: circularArtwork,
                                               isLoading: isLoading,
                                               bottomPadding: 0,
                                               zoomDestination: zoomDestination) {
                            VStack(spacing: Theme.Spacing.component) {
                                actions()
                                if searchBelowActions {
                                    RevealedPlaylistSearch(text: $filter, isFocused: $searchFocused,
                                                           placeholder: searchPlaceholder,
                                                           revealed: searchRevealed)
                                }
                            }
                        }
                    }
                }
            }
            // The page's stack spacing and the song panel's own inset already separate
            // the header from its rows; pull the rows closer to the actions.
            .padding(.bottom, -Theme.Spacing.small)
        }
    }
}

/// Fixed left info column for wide song-collection pages: search pinned at top
/// (when the page filters its songs), cover artwork, title/metadata, and
/// primary actions centered vertically below.
private struct SplitDetailSidebarHeader<Actions: View>: View {
    let layout: DetailSidebarLayout
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var searchText: Binding<String>? = nil
    var searchFocused: Binding<Bool>? = nil
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    @ViewBuilder var actions: () -> Actions

    @ScaledMetric(relativeTo: .title2) private var titleLineHeight: CGFloat = 26
    @ScaledMetric(relativeTo: .subheadline) private var subtitleLineHeight: CGFloat = 20
    @ScaledMetric(relativeTo: .subheadline) private var metadataLineHeight: CGFloat = 18

    private var leadingInset: CGFloat { Theme.Layout.contentInset }
    private var trailingInset: CGFloat { Theme.Spacing.component }
    private var innerWidth: CGFloat { max(220, layout.width - leadingInset - trailingInset) }
    private var isShortViewport: Bool { layout.availableHeight < 480 }

    private var coverSize: CGFloat {
        let searchChrome = searchText == nil
            ? Theme.Spacing.control * 2
            : Theme.Layout.controlHeight + Theme.Spacing.small + Theme.Spacing.control * 2
        let textAndActionsAllowance: CGFloat = isShortViewport ? 196 : 228
        let heightLimited = max(112, layout.availableHeight - searchChrome - textAndActionsAllowance)
        let widthLimited = min(280, (innerWidth * 0.86).rounded())
        return max(112, min(widthLimited, heightLimited))
    }

    var body: some View {
        let cover = coverSize
        VStack(spacing: 0) {
            if let searchText {
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: Theme.Layout.controlHeight / 2)
                            .frame(height: Theme.Layout.controlHeight)
                    } else {
                        PlaylistSearchBar(text: searchText, isFocused: searchFocused ?? .constant(false),
                                          placeholder: searchPlaceholder)
                    }
                }
                #if os(macOS)
                .padding(.top, Theme.Spacing.small)
                #else
                .pageHeaderTopPadding(Theme.Spacing.small)
                #endif
            }

            Spacer(minLength: Theme.Spacing.control)

            VStack(spacing: 0) {
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: circularArtwork ? cover / 2 : 16)
                    } else if circularArtwork {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(1024), animated: false)
                    } else {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(1024), animated: false) {
                            Theme.LikedMusic.cover
                        }
                    }
                }
                .frame(width: cover, height: cover)
                .clipShape(RoundedRectangle(cornerRadius: circularArtwork ? cover / 2 : 16, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 18, y: 10)
                .accessibilityHidden(true)

                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: min(innerWidth * 0.72, 200), height: titleLineHeight)
                    } else {
                        Text(title)
                            .font(Theme.Typography.detailTitle)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .accessibilityAddTraits(.isHeader)
                            .appMainTitle()
                    }
                }
                .padding(.top, isShortViewport ? Theme.Spacing.control : Theme.Spacing.component)

                HStack(spacing: Theme.Spacing.small) {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 112, height: subtitleLineHeight)
                    } else {
                        if let avatarURL {
                            CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 22, height: 22)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                        }
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .padding(.top, Theme.Spacing.small)

                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 168, height: metadataLineHeight)
                    } else {
                        Text(metadataText)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, Theme.Spacing.tight)

                actions()
                    .padding(.top, isShortViewport ? Theme.Spacing.component : Theme.Spacing.page)
            }
            .frame(maxWidth: .infinity)

            Spacer(minLength: Theme.Spacing.control)
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("musicLibraryHeader")
    }
}

/// The same search surface above phone heroes and iPad detail headers.
struct PlaylistSearchBar: View {
    @ScaledMetric(relativeTo: .body) private var controlHeight = Theme.Layout.controlHeight
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String = String(localized: "在歌单中搜索")

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
            PlaylistInlineSearchField(text: $text, isFocused: $isFocused,
                                      placeholder: placeholder)
            #if os(macOS)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
            #endif
        }
        .padding(.horizontal, Theme.Spacing.component)
        // A UIKit text field can accept extra vertical space from the
        // scroll header. Give the capsule a concrete control height.
        .frame(height: controlHeight)
        .compatGlass(interactive: true, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playlistSearchBar")
    }
}

/// The in-playlist search field, hidden until a pull-down reveals it
/// below the action row. It grows out of the row above it (height,
/// opacity and a short slide together) instead of hard-cutting in, and
/// collapses the same way when hidden again.
struct RevealedPlaylistSearch: View {
    var phoneLayout = PhonePageLayout()
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String = String(localized: "在歌单中搜索")
    let revealed: Bool

    var body: some View {
        Group {
            if revealed {
                PlaylistSearchBar(text: $text, isFocused: $isFocused,
                                  placeholder: placeholder)
                    .padding(.horizontal, phoneLayout.contentInset)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity.combined(with: .move(edge: .top))))
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: revealed)
    }
}

/// Collection header with the author avatar and actions.
struct PlaylistDetailHero<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var isLoading = false
    var bottomPadding: CGFloat = Theme.Spacing.small
    var zoomDestination: Destination? = nil
    @ViewBuilder var actions: () -> Actions

    @State private var availableWidth: CGFloat = 320
    @ScaledMetric(relativeTo: .title2) private var titleLineHeight: CGFloat = 26
    @ScaledMetric(relativeTo: .title3) private var subtitleLineHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var metadataLineHeight: CGFloat = 18
    @Environment(\.detailSidebarLayout) private var sidebarLayout

    var body: some View {
        if let sidebarLayout {
            SplitDetailSidebarHeader(layout: sidebarLayout, artworkURL: artworkURL, title: title,
                                     subtitle: subtitle, avatarURL: showsAvatar ? avatarURL : nil,
                                     metadataText: metadataText, circularArtwork: circularArtwork,
                                     isLoading: isLoading, actions: actions)
        } else if usesWideDetailHeader {
            IPadDetailHeader(artworkURL: artworkURL, title: title,
                                 subtitle: subtitle, avatarURL: avatarURL,
                                 metadataText: metadataText, circularArtwork: circularArtwork,
                                 showsAvatar: showsAvatar, isLoading: isLoading, actions: actions)
        } else {
            phoneHero
        }
    }

    private var phoneHero: some View {
        VStack(spacing: 0) {
            artwork
                .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
                .accessibilityHidden(true)

            Group {
                if isLoading {
                    SkeletonView(cornerRadius: 4)
                        .frame(width: min(availableWidth - 48, 220), height: titleLineHeight)
                } else {
                    Text(title)
                        .font(Theme.Typography.detailTitle)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .padding(.top, Theme.Spacing.page)
            .padding(.horizontal, phoneLayout.contentInset)

            HStack(spacing: Theme.Spacing.small) {
                if showsAvatar {
                    Group {
                        if isLoading {
                            SkeletonView(cornerRadius: 12)
                        } else {
                            CachedAsyncImage(url: avatarURL?.resizedImageURL(80), animated: false) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 24, height: 24)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
                }
                if isLoading {
                    SkeletonView(cornerRadius: 4).frame(width: 112, height: subtitleLineHeight)
                } else {
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.top, Theme.Spacing.small)
            .padding(.horizontal, phoneLayout.contentInset)

            Group {
                if isLoading {
                    SkeletonView(cornerRadius: 4).frame(width: 180, height: metadataLineHeight)
                } else {
                    Text(metadataText)
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.top, Theme.Spacing.small)
            .padding(.horizontal, phoneLayout.contentInset)

            actions()
                .padding(.top, Theme.Spacing.component)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.section)
        .padding(.bottom, bottomPadding)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }

    @ViewBuilder
    private var artwork: some View {
        let size = min(availableWidth * 0.68, 300)
        let radius: CGFloat = circularArtwork ? size / 2 : 12
        let base = Group {
            if isLoading {
                // Size the skeleton itself, independently of an empty image's proposal.
                SkeletonView(cornerRadius: radius)
            } else {
                CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
            }
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        if let zoomDestination {
            base.sharedZoomDestination(destination: zoomDestination, cornerRadius: radius)
        } else {
            base
        }
    }
}

/// One tablet layout for every collection/profile hero. Page callers supply
/// content and actions; search placement and bottom alignment live here.
private struct IPadDetailHeader<Actions: View>: View {
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var searchText: Binding<String>? = nil
    var searchFocused: Binding<Bool>? = nil
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        MusicLibraryHeaderLayout(title: title, icon: nil, coverURL: artworkURL,
                                 circularCover: circularArtwork, isLoading: isLoading, usesPlaylistActions: true,
                                 searchText: searchText, searchFocused: searchFocused,
                                 searchPlaceholder: searchPlaceholder) {
            EmptyView()
        } metadata: {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    if showsAvatar, let avatarURL {
                        CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                    }
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .lineLimit(2)
                }
                Text(metadataText)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            actions()
        }
    }
}

private enum PlaylistActionMetrics {
    static let height = Theme.Layout.detailActionHeight
}

/// Three-button action row with playlist subscription.
struct PlaylistPrimaryActions<More: View>: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let isSaved: Bool
    let canSave: Bool
    let canPlay: Bool
    let isSaving: Bool
    let onToggleSaved: () -> Void
    let onPlayAll: () -> Void
    var leadingIcon: String? = nil
    var primaryTitle: LocalizedStringKey = "播放"
    var primaryIcon: String? = "play.fill"
    var showsSaveButton = true
    var saveAccessibilityLabel: String? = nil
    var saveAccessibilityIdentifier = "playlistSubscribe"
    var horizontalPadding: CGFloat? = nil
    /// A menu left of the play button.
    var leadingMenu: AnyView? = nil
    @ViewBuilder var more: () -> More

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if showsSaveButton {
                Button(action: onToggleSaved) {
                    Group {
                        if let leadingIcon {
                            Image(systemName: leadingIcon)
                        } else {
                            CollectionStarIcon(isSelected: isSaved)
                        }
                    }
                        .font(.title2.weight(.semibold))
                        .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                        .compatGlass(interactive: true, in: Circle())
                        // The legacy glass background does not participate in hit testing.
                        // Make the entire visible control tappable, including empty icon space.
                        .contentShape(Circle())
                }
                .disabled(!canSave || isSaving)
                .accessibilityLabel(saveAccessibilityLabel
                    ?? (isSaved ? String(localized: "取消收藏歌单") : String(localized: "收藏歌单")))
                .accessibilityIdentifier(saveAccessibilityIdentifier)
            }

            leadingMenu
                #if os(macOS)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif

            Button(action: onPlayAll) {
                Group {
                    if let primaryIcon {
                        Label(primaryTitle, systemImage: primaryIcon)
                    } else {
                        Text(primaryTitle)
                    }
                }
                    .font(Theme.Typography.cardTitle)
                    .frame(minWidth: 116, maxWidth: .infinity)
                    .frame(height: PlaylistActionMetrics.height)
                    .foregroundStyle(colorScheme == .dark ? .black : .white)
                    .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
            }
            .disabled(!canPlay)

            more()
                #if os(macOS)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .frame(maxWidth: 328)
        .padding(.horizontal, horizontalPadding ?? (usesWideDetailHeader ? 0 : phoneLayout.contentInset))
    }
}

struct PlaylistMoreLabel: View {
    var icon = "ellipsis"

    var body: some View {
        Image(systemName: icon)
            .font(.title2.weight(.semibold))
            .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
            #if os(macOS)
            // Let Menu own mouse tracking across the whole visible control.
            // An interactive glass label can capture clicks before NSMenu does.
            .compatGlass(in: Circle())
            .contentShape(Rectangle())
            #else
            .compatGlass(interactive: true, in: Circle())
            // The legacy glass (iOS 16–25) ignores hit testing, leaving only the
            // glyph tappable; a finger then snaps to the larger play button.
            .contentShape(Circle())
            #endif
    }
}

/// The shown history's platform, with the mark covers carry; nil is this device.
struct HistorySourceMenu: View {
    @Binding var selection: MusicProvider?
    let providers: [MusicProvider]
    /// What nil stands for: this device's history, or every platform's cloud.
    var allTitle = String(localized: "本地")
    var allIcon = "clock.fill"
    var title = String(localized: "记录来源")
    var accessibilityID = "recentsSourceMenu"

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                Text(allTitle).tag(MusicProvider?.none)
                ForEach(providers) { Text($0.name).tag(MusicProvider?.some($0)) }
            }
            .pickerStyle(.inline)
        } label: {
            icon
                .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                #if os(macOS)
                .compatGlass(in: Circle())
                .contentShape(Rectangle())
                #else
                .compatGlass(interactive: true, in: Circle())
                .contentShape(Circle())
                #endif
        }
        .accessibilityLabel(title)
        .accessibilityValue(selection?.name ?? allTitle)
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder
    private var icon: some View {
        if let selection {
            PlatformMark(provider: selection, size: 24)
        } else {
            Image(systemName: allIcon).font(.title2.weight(.semibold))
        }
    }
}

struct MusicLibraryActionSkeleton: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    var showsSaveButton = true

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if showsSaveButton { SkeletonView(cornerRadius: 28).frame(width: 56, height: 56) }
            SkeletonView(cornerRadius: 28).frame(minWidth: 116, maxWidth: .infinity).frame(height: 56)
            SkeletonView(cornerRadius: 28).frame(width: 56, height: 56)
        }
        .frame(maxWidth: 328)
        .padding(.horizontal, usesWideDetailHeader ? 0 : phoneLayout.contentInset)
    }
}

/// Apple Music-style phone detail header: the artwork (motion video or
/// still) bleeds full-width to the top of the screen under the floating
/// back button, the title block sits centred over its dissolving bottom
/// edge, and the action row follows on the artwork's own colour, fading
/// into the page background. Used by the album and artist pages on the
/// phone layout; wide windows keep the sidebar / iPad headers above.
///
/// The page must opt into `SongCollectionSplitPage(bleedsToTop:)` for the
/// artwork to reach the top; the header adds the status-bar-plus-bar
/// height back into the artwork so nothing below shifts.
struct AMDetailHeader<Artwork: View, Actions: View>: View {
    /// Colour the artwork dissolves into. Nil derives it from
    /// `artworkURL`'s average colour, darkened until white text reads.
    var baseColor: Color? = nil
    var artworkURL: String? = nil
    let title: String
    var subtitle: String? = nil
    var metadata: String? = nil
    var zoomDestination: Destination? = nil
    @ViewBuilder var artwork: () -> Artwork
    @ViewBuilder var actions: () -> Actions

    var phoneLayout = PhonePageLayout()
    @State private var availableWidth: CGFloat = 390
    @State private var derivedBase: Color?
    /// How far the page is pulled past its top, in points. The scroll
    /// view's own rubber-banding supplies the damping; the artwork zoom
    /// below just follows it, Apple Music style.
    @State private var overscroll: CGFloat = 0

    /// Status bar + navigation bar the artwork now runs under.
    private static var topBleed: CGFloat { 104 }

    private var base: Color { baseColor ?? derivedBase ?? .black }
    private var artworkHeight: CGFloat { min(availableWidth * 1.22, 540) + Self.topBleed }
    /// Zoom that keeps the artwork's top pinned to the screen top while
    /// its bottom edge rides down with the pulled content: scaling about
    /// the bottom edge by this factor lifts the top by exactly the pull.
    private var artworkZoom: CGFloat { (artworkHeight + overscroll) / artworkHeight }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                artwork()
                    .frame(width: availableWidth, height: artworkHeight)
                    .clipped()
                    .modifier(AMDetailHeaderZoomTarget(destination: zoomDestination))
                    .scaleEffect(artworkZoom, anchor: .bottom)
                // Dissolve into the base colour where the title sits.
                LinearGradient(stops: [.init(color: .clear, location: 0.50),
                                       .init(color: base.opacity(0.78), location: 0.80),
                                       .init(color: base, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                // Status bar and back button stay visible on bright art.
                // Pinned to the screen top while the page is pulled down,
                // so the shading does not drift away from the status bar.
                LinearGradient(colors: [.black.opacity(0.30), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 130)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .offset(y: -overscroll)
                    .allowsHitTesting(false)
                titleBlock
            }
            .frame(width: availableWidth, height: artworkHeight)

            actions()
                .padding(.top, Theme.Spacing.component)
                .padding(.bottom, Theme.Spacing.small)
                .frame(maxWidth: .infinity)
                .background(base)
            // Long dissolve from the header colour into the page, so
            // header, actions and content read as one scrolling piece
            // instead of ending in a colour band.
            LinearGradient(stops: [.init(color: base, location: 0),
                                   .init(color: base.opacity(0.45), location: 0.55),
                                   .init(color: base.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 72)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
        // The header bleeds to the screen top, so its resting global
        // minY is 0 and any positive minY is pull-down overscroll.
        // Scaling the artwork (a render transform) does not feed back
        // into this layout frame, so the measurement stays stable.
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.frame(in: .global).minY
        } action: { minY in
            let pull = max(0, minY)
            if abs(pull - overscroll) > 0.5 { overscroll = pull }
        }
        .task(id: artworkURL) {
            guard baseColor == nil, let artworkURL,
                  let url = URL(string: artworkURL),
                  let assets = await DetailArtworkProvider.shared.assets(for: url),
                  !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.45)) {
                derivedBase = Self.readableBase(assets)
            }
        }
    }

    private var titleBlock: some View {
        VStack(spacing: Theme.Spacing.tight) {
            Text(title)
                .font(.system(size: 28, weight: .bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
                .appMainTitle()
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let metadata, !metadata.isEmpty {
                Text(metadata)
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.top, Theme.Spacing.tight)
            }
        }
        .padding(.horizontal, phoneLayout.contentInset)
        .padding(.bottom, Theme.Spacing.component)
        .frame(maxWidth: .infinity)
    }

    /// The artwork's average colour scaled down to a relative luminance
    /// of 0.16, where white text keeps a contrast of 5:1.
    private static func readableBase(_ assets: DetailArtworkAssets) -> Color {
        let rgb = [assets.red, assets.green, assets.blue]
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1 / 2.2) : 1
        return Color(red: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale)
    }
}


private struct AMDetailHeaderZoomTarget: ViewModifier {
    let destination: Destination?

    func body(content: Content) -> some View {
        if let destination {
            content.sharedZoomDestination(destination: destination, cornerRadius: 12)
        } else {
            content
        }
    }
}
