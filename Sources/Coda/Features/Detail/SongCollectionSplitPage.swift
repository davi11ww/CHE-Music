import SwiftUI

/// Measured geometry passed to a collection header when it occupies the fixed
/// left column of `SongCollectionSplitPage` on wide windows (Mac & iPad).
struct DetailSidebarLayout: Equatable {
    let width: CGFloat
    let availableHeight: CGFloat
}

private struct DetailSidebarLayoutKey: EnvironmentKey {
    static let defaultValue: DetailSidebarLayout? = nil
}

extension EnvironmentValues {
    var detailSidebarLayout: DetailSidebarLayout? {
        get { self[DetailSidebarLayoutKey.self] }
        set { self[DetailSidebarLayoutKey.self] = newValue }
    }
}

/// Shared two-column default layout for playlist, album, and library song pages.
///
/// - On wide windows (Mac & iPad, `!phoneLayout.isEnabled`): fixed left info
///   column (search bar at top, artwork/metadata/actions centered vertically)
///   beside an independently scrolling song list on the right whose column count
///   adapts automatically to the right pane's own width.
/// - On compact windows & iPhone (`phoneLayout.isEnabled`): preserves the
///   single vertical scroll layout with the hero above the tracks.
struct SongCollectionSplitPage<Sidebar: View, Content: View>: View {
    var phoneLayout = PhonePageLayout()
    /// Phone only: the header artwork runs under the status bar and the
    /// floating back button, Apple Music style, instead of starting below
    /// the navigation bar with an empty band above it.
    var bleedsToTop = false
    /// Phone artist page only: hide iOS 26's top scroll-edge blur/dimming so
    /// the hero photo's hair edge and top stay as crisp as Apple Music instead
    /// of getting the soft frosted cap. Default false keeps album/playlist
    /// bleeding headers unchanged.
    var hidesTopScrollEdge = false
    private let callerFile: StaticString
    private let callerLine: UInt
    @ViewBuilder var sidebar: () -> Sidebar
    @ViewBuilder var content: () -> Content

    init(bleedsToTop: Bool = false, hidesTopScrollEdge: Bool = false,
         file: StaticString = #fileID, line: UInt = #line,
         @ViewBuilder sidebar: @escaping () -> Sidebar,
         @ViewBuilder content: @escaping () -> Content) {
        self.bleedsToTop = bleedsToTop
        self.hidesTopScrollEdge = hidesTopScrollEdge
        self.callerFile = file
        self.callerLine = line
        self.sidebar = sidebar
        self.content = content
    }

    /// Sidebar width scales gently with the window while staying wide enough for
    /// the three-button action bar (min ~252pt inner) and leaving room on the
    /// right for single- or two-column song rows.
    static func sidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        guard totalWidth.isFinite, totalWidth > 0 else { return 340 }
        let proportional = (totalWidth * 0.32).rounded()
        let preferred = min(384, max(312, proportional))
        // Keep the right list usable even during narrow resize transition frames.
        return min(preferred, max(280, (totalWidth * 0.45).rounded()))
    }

    var body: some View {
        if phoneLayout.isEnabled {
            ScenePreservingScrollView(file: callerFile, line: callerLine) {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    sidebar()
                    content()
                    PlayerClearanceSpacer()
                }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            // Apple Music's soft scroll edge: content dissolves under
            // the bar instead of meeting a hard horizontal band when
            // the header name scrolls away.
            .modifier(SoftTopScrollEdge(enabled: bleedsToTop, hidden: hidesTopScrollEdge))
            #endif
            .modifier(BleedToTop(enabled: bleedsToTop))
        } else {
            GeometryReader { geometry in
                let leftWidth = Self.sidebarWidth(for: geometry.size.width)
                let rightWidth = max(1, geometry.size.width - leftWidth)
                #if os(macOS)
                let bottomClearance = LandscapeChromeBar.clearance
                #else
                // iPad wide windows already reserve bottom bar clearance via
                // IPadPlayerContentInset.
                let bottomClearance: CGFloat = 0
                #endif
                let sidebarHeight = max(200, geometry.size.height - bottomClearance)

                HStack(alignment: .top, spacing: 0) {
                    sidebar()
                        .environment(\.detailSidebarLayout,
                                     DetailSidebarLayout(width: leftWidth, availableHeight: sidebarHeight))
                        .frame(width: leftWidth, height: sidebarHeight, alignment: .top)
                        .padding(.bottom, bottomClearance)

                    ScenePreservingScrollView(file: callerFile, line: callerLine) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                            content()
                            PlayerClearanceSpacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    #if os(iOS)
                    .scrollDismissesKeyboard(.interactively)
                    #endif
                    .environment(\.musicLibraryContentWidth, rightWidth)
                    .frame(width: rightWidth, height: geometry.size.height, alignment: .top)
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            }
        }
    }
}

#if os(iOS)
/// iOS 26's soft top scroll-edge effect for bleeding header pages
/// (artist / album): the page scrolls as one piece under the bar and
/// dissolves into it, Apple Music style, with no abrupt band.
private struct SoftTopScrollEdge: ViewModifier {
    let enabled: Bool
    var hidden = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            if #available(iOS 26.0, *) {
                if hidden {
                    content.scrollEdgeEffectHidden(true, for: .top)
                } else {
                    content.scrollEdgeEffectStyle(.soft, for: .top)
                }
            } else {
                content
            }
        } else {
            content
        }
    }
}
#endif

/// Page opt-in consumed by `AppNavigationBarBackground` so the navigation
/// root's inherited soft top edge is also replaced by `hidden` while the phone
/// artist page is on top; other pages keep the default soft edge.
struct AppPageTopScrollEdgeHiddenKey: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Lets a phone page's header artwork bleed under the status bar and the
/// floating back button. The header itself adds the bar's height back into
/// its artwork, so the composition below it does not move.
private struct BleedToTop: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if enabled {
            content.ignoresSafeArea(.container, edges: .top)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
