import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// The default accent red (#EC4949), tuned slightly warmer for macOS.
    static let defaultAccentHex = "EC4949"
    static let defaultAccent = Color(red: 0.925, green: 0.286, blue: 0.286) // #EC4949
    /// Deep end of the default accent gradient (#C92929).
    static let defaultAccentDeep = Color(red: 0.788, green: 0.161, blue: 0.161) // #C92929
    /// Light end of the default accent gradient (#F75959).
    static let defaultAccentLight = Color(red: 0.973, green: 0.357, blue: 0.357) // #F75959

    /// The app's accent color (chen 2026-12-02: customizable in
    /// 设置 → 外观 → 强调色). Reads the stored custom color; without one
    /// it is the default red. Every call site reads it live, so picking a
    /// color re-tints the app at once: the settings object re-renders the
    /// root when the stored color changes. Reads UserDefaults through
    /// `storedCustomAccentHex`, not the @MainActor singleton — a nonisolated
    /// static cannot touch MainActor-isolated state (primary #74).
    static var accent: Color { resolveAccent(customHex: SettingsManager.storedCustomAccentHex) }

    /// Pure resolver so tests can cover it without the settings singleton.
    static func resolveAccent(customHex: String?) -> Color {
        customHex.flatMap { Color(hex: $0) } ?? defaultAccent
    }

    /// Deep end of the accent. The fixed deep red for the default accent
    /// (unchanged look); a derived darkening for a custom accent.
    static var accentDeep: Color {
        SettingsManager.hasStoredCustomAccent ? accent.darker(by: 0.15) : defaultAccentDeep
    }

    /// Text-safe accent: the color for accent *text and icons* — every
    /// `.foregroundStyle(Theme.accent)` that renders glyphs. The raw accent
    /// fails WCAG AA on light backgrounds (default red #EC4949 vs white is
    /// 3.74:1; green preset 2.28:1), so this token darkens the accent on
    /// light schemes and keeps it (lightening only when needed) on dark
    /// schemes. It resolves per trait collection, so pages that force dark
    /// (the now-playing page: `.preferredColorScheme(.dark)`) and pages
    /// that follow the artwork scheme get the dark variant automatically;
    /// everywhere else it follows the system scheme. Dark-mode values are
    /// identical to the raw accent for all 5 presets + default red (all
    /// already >= 5.6:1 vs black), so dark mode looks unchanged. The
    /// derivation lives in `Color.textSafeComponents(for:darkBackground:)`
    /// (DesignSystem/AccentColor.swift): internal target 5.6:1 vs pure
    /// white/black, so real surfaces (grouped #F2F2F7 / #1C1C1E, 12%
    /// accent washes) still clear 4.5:1. Fills, strokes and white-on-accent
    /// buttons keep using `Theme.accent` — this token is only for glyphs.
    static var accentText: Color { textColor(baseHex: effectiveAccentHex) }

    /// Text-safe destructive red: the same derivation as `accentText` but
    /// always from the default red — destructive actions never follow the
    /// custom accent (see `Theme.destructive`).
    static var destructiveText: Color { textColor(baseHex: defaultAccentHex) }

    /// The effective accent as a hex string: the stored custom hex when it
    /// parses, else the default red.
    private static var effectiveAccentHex: String {
        if let hex = SettingsManager.storedCustomAccentHex, Color(hex: hex) != nil {
            return hex
        }
        return defaultAccentHex
    }

    /// Builds a scheme-aware Color from the light/dark text-safe variants
    /// of a base hex, resolving per trait collection on each platform.
    private static func textColor(baseHex: String) -> Color {
        let light = Color.textSafeComponents(for: baseHex, darkBackground: false)
        let dark = Color.textSafeComponents(for: baseHex, darkBackground: true)
        #if os(macOS)
        return Color(NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
        })
        #else
        return Color(UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
        })
        #endif
    }

    /// Semantic green for success states.
    static let success = Color.green

    /// Semantic red for errors and destructive actions. The app red
    /// (Theme.defaultAccent #EC4949), NOT system .red — and NOT the custom
    /// accent: deleting something must stay red whatever the accent is.
    static let destructive = defaultAccent

    /// Accent gradient for prominent buttons. Exact default colors while
    /// no custom accent is set; derived ends for a custom accent.
    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [
                SettingsManager.hasStoredCustomAccent
                    ? accent.lighter(by: 0.08) : defaultAccentLight,
                accentDeep,
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }

    /// One-tap accent presets for 设置 → 外观 → 强调色. No purple.
    static let accentPresets: [(name: String, hex: String)] = [
        ("默认红", defaultAccentHex),
        ("橙", "F97316"),
        ("绿", "22C55E"),
        ("蓝", "0EA5E9"),
        ("粉", "EC4899"),
    ]

    enum Radius {
        static let badge: CGFloat = 4
        static let small: CGFloat = 6
        static let standard: CGFloat = 8
        static let medium: CGFloat = 10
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
        static let sectionTitle: Font = .title2.bold()
        static let detailTitle: Font = .title2.bold()
        /// Detail-header hero title (22pt): playlist / album / artist
        /// headers only. `detailTitle` stays 22pt — it is shared with
        /// the 我的 profile nickname and the FM song title, which must
        /// not grow with the header. Never `.largeTitle` (34pt): it
        /// would collide with the navigation large title.
        static let detailHeroTitle: Font = .title2.bold()
        static let cardTitle: Font = .headline
        static let body: Font = .body
        /// Track/song titles in rows, queue and player lists: 17pt
        /// semibold on iOS (chen 2026-12-01: 歌名 17 半粗). Was
        /// `.medium` — the token lagged the decision; the 14 call
        /// sites are all track names (one reuse: the commenter name
        /// in SongCommentsView, which reads fine semibold too).
        static let trackTitle: Font = .body.weight(.semibold)
        /// Artist name under a circular ArtistCard: 15pt medium.
        /// Deliberately not `secondary` (15pt regular) — the name
        /// carries more weight than the artist line under a song.
        static let artistName: Font = .system(size: 15, weight: .medium)
        static let secondary: Font = .subheadline
        static let caption: Font = .footnote
        static let badge: Font = .caption2.weight(.medium)
        #else
        static let pageTitle: Font = .system(size: 28, weight: .bold)
        static let sectionTitle: Font = .system(size: 22, weight: .bold)
        static let detailTitle: Font = .system(size: 22, weight: .bold)
        /// Detail-header hero title, 22pt — see the iOS branch note:
        /// headers only, `detailTitle` stays 22pt.
        static let detailHeroTitle: Font = .system(size: 22, weight: .bold)
        static let cardTitle: Font = .system(size: 15, weight: .semibold)
        static let body: Font = .system(size: 13)
        /// Track/song titles: semibold on macOS too — same role as the
        /// iOS branch (chen 2026-12-01: 歌名半粗); only the size is
        /// denser (13pt vs 17pt).
        static let trackTitle: Font = .system(size: 13, weight: .semibold)
        /// Artist name under a circular ArtistCard: 15pt medium
        /// (same value as iOS — the card is platform-independent).
        static let artistName: Font = .system(size: 15, weight: .medium)
        static let secondary: Font = .system(size: 12)
        static let caption: Font = .system(size: 11)
        static let badge: Font = .system(size: 10, weight: .medium)
        #endif

        /// Lyric main line (standing scale): 28 semibold while sung, 22
        /// regular otherwise. One source of truth for the three full-size
        /// lyric lists (classic, immersive, landscape karaoke); the
        /// minimal column uses its own smaller scale (20/17) by design.
        static let lyricMainActiveSize: CGFloat = 28
        static let lyricMainActiveWeight: Font.Weight = .semibold
        static let lyricMainInactiveSize: CGFloat = 22
        static let lyricMainInactiveWeight: Font.Weight = .regular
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
        /// One width for every horizontal song-list column (home, discovery,
        /// aggregate home): 86% of the available width with a 240pt floor,
        /// so the next column always peeks in. HAo's own value — the
        /// formula used to be inlined at three call sites.
        static func songShelfColumnWidth(availableWidth: CGFloat) -> CGFloat {
            max(240, (availableWidth - contentInset * 2) * 0.86)
        }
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
        /// Mirrors CoverCardBody's VStack. Re-derived in Phase 2a when the card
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
        /// Height of the text under a cover card on macOS: 8pt gap +
        /// two title lines (~19pt each at 15pt semibold) + 8pt gap +
        /// one subtitle line (~14pt at 11pt). Derived from the shelf
        /// reserve, not guessed: `coverShelfHeight` (226) − `cardSize`
        /// (160) = 66 for this same stack — the two-row 新碟上架 shelf
        /// sizes itself from this token, so it must match the single-row
        /// reserve on the same platform (Phase 9; the old local 58 was
        /// the iOS value and under-reserved macOS by 8pt).
        static let coverCardTextHeight: CGFloat = 66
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
        /// Icon size of the centred empty/error states (ErrorStateView,
        /// EmptyStateView): 40pt. One token so the two never drift.
        static let emptyStateIconSize: CGFloat = 40
        /// Diameter of the shared 56pt account avatar (HomeGreetingHeader,
        /// AccountAvatarImage, PageTitleHeader). Distinct from
        /// `playerBarHeight` (also 56) — that is the player bar, not
        /// an avatar; the two must never be merged into one constant.
        static let avatarSize: CGFloat = 56

        /// Vertical gap between the sections of a browsing page, and between a
        /// section header and its cards. iOS 28pt; macOS 34pt.
        #if os(iOS)
        static let sectionSpacing: CGFloat = 28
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
