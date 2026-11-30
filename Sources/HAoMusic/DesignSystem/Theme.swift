import SwiftUI

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// Accent red, tuned slightly warmer for macOS.
    static let accent = Color(red: 0.925, green: 0.286, blue: 0.286) // #EC4949
    static let accentDeep = Color(red: 0.788, green: 0.161, blue: 0.161) // #C92929

    /// Semantic green for success states.
    static let success = Color.green
    /// Semantic red for errors and destructive actions. The app red
    /// (Theme.accent #EC4949), NOT system .red.
    static let destructive = accent

    static let accentGradient = LinearGradient(
        colors: [Color(red: 0.973, green: 0.357, blue: 0.357), accentDeep],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    enum Radius {
        static let badge: CGFloat = 4
        static let small: CGFloat = 6
        static let standard: CGFloat = 8
        static let large: CGFloat = 12
        /// Wide-header artwork (detail headers); cover cards stay
        /// `standard` (8) and hero artwork stays `large` (12).
        static let detail: CGFloat = 16
        static let panel: CGFloat = 20
    }

    /// Shared spacing rhythm. Safe-area clearance and
    /// optical corrections live with their owning component rather than
    /// being rounded to this scale.
    enum Spacing {
        static let micro: CGFloat = 2
        static let tight: CGFloat = 4
        static let small: CGFloat = 8
        static let control: CGFloat = 12
        static let component: CGFloat = 16
        static let group: CGFloat = 24
        static let section: CGFloat = 20
    }

    /// Type roles. iOS follows Dynamic Type; desktop
    /// keeps a denser reading rhythm.
    enum Typography {
        #if os(iOS)
        static let pageTitle: Font = .largeTitle.bold()
        static let sectionTitle: Font = .title2.weight(.semibold)
        static let detailTitle: Font = .title2.bold()
        /// Detail-header hero title (28pt): playlist / album / artist
        /// headers only. `detailTitle` stays 22pt — it is shared with
        /// the 我的 profile nickname and the FM song title, which must
        /// not grow with the header. Never `.largeTitle` (34pt): it
        /// would collide with the navigation large title.
        static let detailHeroTitle: Font = .title.bold()
        static let cardTitle: Font = .headline
        static let body: Font = .body
        static let trackTitle: Font = .body.weight(.medium)
        static let secondary: Font = .subheadline
        static let caption: Font = .footnote
        static let badge: Font = .caption2.weight(.medium)
        #else
        static let pageTitle: Font = .system(size: 28, weight: .bold)
        static let sectionTitle: Font = .system(size: 22, weight: .semibold)
        static let detailTitle: Font = .system(size: 22, weight: .bold)
        /// Detail-header hero title, 28pt — see the iOS branch note:
        /// headers only, `detailTitle` stays 22pt.
        static let detailHeroTitle: Font = .system(size: 28, weight: .bold)
        static let cardTitle: Font = .system(size: 15, weight: .semibold)
        static let body: Font = .system(size: 13)
        static let trackTitle: Font = .system(size: 13, weight: .medium)
        static let secondary: Font = .system(size: 12)
        static let caption: Font = .system(size: 11)
        static let badge: Font = .system(size: 10, weight: .medium)
        #endif
    }

    /// Shadow scale, derived from the values already in the app:
    /// `card` is the hover shadow from InteractiveCardStyle
    /// (.black 0.15, radius 12, y 4); `elevated` is the denser shadow
    /// from PlayOverlayButton (.black 0.3, radius 8, y 3).
    enum Shadow {
        struct Level {
            let color: Color
            let radius: CGFloat
            let x: CGFloat
            let y: CGFloat
        }
        static let card = Level(color: .black.opacity(0.15), radius: 12, x: 0, y: 4)
        static let elevated = Level(color: .black.opacity(0.3), radius: 8, x: 0, y: 3)
    }

    enum Layout {
        static let contentInset: CGFloat = 24
        /// Horizontal padding inside a track row (TrackRow). Row-based
        /// shelves (charts, song columns) inset their scroll track by
        /// `trackListInset`, so the row artwork lands on `contentInset` —
        /// the same line as the section titles and the cover cards —
        /// instead of 10pt to its right.
        static let trackRowHorizontalInset: CGFloat = 10
        static var trackListInset: CGFloat { contentInset - trackRowHorizontalInset }
        /// Vertical breathing room inside a shelf's scroll view, so hover
        /// shadows and press scale never clip (see SectionShelfScroll).
        static let shelfVerticalBreathing: CGFloat = 6
        static let cardSize: CGFloat = 160
        static func fittedShelfCardSize(availableWidth: CGFloat, leadingInset: CGFloat, spacing: CGFloat = 16) -> CGFloat {
            let usableWidth = availableWidth - leadingInset - spacing
            // A zero-width proposal while the split view is resizing still needs one 1pt card.
            let visibleCount = max(1, Int(ceil((usableWidth + spacing) / (cardSize + spacing))))
            return max(1, (usableWidth - CGFloat(visibleCount - 1) * spacing) / CGFloat(visibleCount))
        }
        #if os(iOS)
        /// Row height for a shelf of cover cards: artwork, one line of title
        /// and one of subtitle. Shelf titles are single-line on iOS
        /// (`shelfTitleLineLimit`), so the row carries no slack below them.
        static let coverShelfHeight: CGFloat = 218
        /// Height of the text under a cover card: 8pt gap + headline title
        /// line (~22pt) + 8pt gap + subheadline subtitle line (~20pt).
        /// Mirrors CoverCard's VStack. Re-derived in Phase 2a when the card
        /// title/subtitle moved onto Typography.cardTitle/.secondary
        /// (was 46 for 13pt/11pt text). Shelves whose cards use a fitted size
        /// (smaller than `cardSize`) must size their rows from
        /// `size + coverCardTextHeight`, not from `coverShelfHeight` —
        /// otherwise the shelf reserves ~110pt of empty space on a phone
        /// (chen 2026-11-27: 新碟上架 below its cards was all blank).
        static let coverCardTextHeight: CGFloat = 58
        /// Row height for a shelf of artist cards: circular artwork, one name.
        static let artistShelfHeight: CGFloat = 160
        static let shelfTitleLineLimit = 1
        /// Top inset of a browsing page; the large navigation title already
        /// separates it from the status bar.
        static let pageTopPadding: CGFloat = 4
        #else
        /// Row height for a shelf of cover cards: artwork, then up to two lines
        /// of title and one of subtitle.
        static let coverShelfHeight: CGFloat = 226
        /// Row height for a shelf of artist cards: circular artwork, one name.
        static let artistShelfHeight: CGFloat = 196
        static let shelfTitleLineLimit = 2
        static let pageTopPadding: CGFloat = contentInset - 8
        #endif
        static let sidebarWidth: CGFloat = 220
        static let playerBarHeight: CGFloat = 56
        /// Gap between the floating player bar and the window's bottom edge.
        /// Must match the bar's own `.padding(.bottom,)` in PlayerBar.
        static let playerBarBottomMargin: CGFloat = 16
        /// Bottom inset pages need so scrolled content clears the floating bar.
        static var playerChromeClearance: CGFloat { playerBarHeight + playerBarBottomMargin }
        /// Extra breathing margin for scrollable content clearing chrome.
        static let scrollBreathingMargin: CGFloat = 8
        /// Padding around centred empty/error states (ErrorStateView,
        /// LibrarySectionView empty top). Phase 2a token, value 40.
        static let emptyStateInset: CGFloat = 40

        /// Vertical gap between the sections of a browsing page, and between a
        /// section header and its cards. iOS shows one column on a short
        /// screen, so its sections sit tighter than the desktop ones.
        #if os(iOS)
        static let sectionSpacing: CGFloat = 20
        static let sectionHeaderSpacing: CGFloat = 10
        #else
        static let sectionSpacing: CGFloat = 34
        static let sectionHeaderSpacing: CGFloat = 14
        #endif

        #if os(iOS)
        enum FloatingChrome {
            /// Total height of GlassTabBar: 56pt content + 2 * 4pt inset.
            static let tabBarHeight: CGFloat = 64
            /// Total height of legacy mini player bar: 44pt button + 2 * 4pt vertical padding.
            static let miniPlayerHeight: CGFloat = 52
            /// Spacing between mini player and tab bar in customTabInterface.
            static let barSpacing: CGFloat = 8
            /// Bottom padding under the tab bar.
            static let bottomMargin: CGFloat = 6
            /// Breathing margin ensuring content clears above the floating bars.
            static let extraPadding: CGFloat = 12

            /// Clearance needed when only the tab bar is visible.
            static var tabBarClearance: CGFloat {
                tabBarHeight + bottomMargin + extraPadding
            }

            /// Clearance needed when both mini player and tab bar are visible.
            static var fullChromeClearance: CGFloat {
                miniPlayerHeight + barSpacing + tabBarHeight + bottomMargin + extraPadding
            }
        }
        #endif
        static let minWindowWidth: CGFloat = 1020
        static let minWindowHeight: CGFloat = 640
        static let defaultWindowWidth: CGFloat = 1200
        static let defaultWindowHeight: CGFloat = 780
    }
}

/// Motion tokens. Only two curves: `quick` for feedback, `spring` for
/// movement. (bouncy/standard/smooth/snappy were deleted in Phase 2a;
/// call sites elsewhere still using them are compile errors for the
/// parent's gate to surface.)
enum AppAnimation {
    static let quick = Animation.easeOut(duration: 0.15)
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)

    static let staggerDelay = 0.04
    static let maxStaggerDelay = 0.4

    static func stagger(for index: Int) -> Double {
        min(Double(index) * staggerDelay, maxStaggerDelay)
    }
}

extension View {
    /// `scrollClipDisabled` is iOS 17 / macOS 14; older systems clip normally.
    @ViewBuilder
    func compatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { scrollClipDisabled() } else { self }
    }

    /// Hides the toolbar background; `toolbarBackgroundVisibility` is
    /// macOS 15+/iOS 18+, so iOS 17 falls back to `toolbarBackground`.
    @ViewBuilder
    func compatHiddenToolbarBackground() -> some View {
        #if os(macOS)
        toolbarBackgroundVisibility(.hidden, for: .automatic)
        #else
        if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .automatic)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

    /// Glass background with a graceful material fallback on macOS 15.
    @ViewBuilder
    func compatGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
        #elseif os(iOS)
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
        #else
        self.background(.ultraThinMaterial, in: shape)
        #endif
    }
}
