import SwiftUI

// MARK: - Cover card (playlists / albums)

struct CoverCard: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var onPlay: (() -> Void)?
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ZStack(alignment: .bottomLeading) {
                    CachedAsyncImage(url: coverURL)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        )
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.small)
                    }
                }
                .frame(width: size, height: size)

                Text(title)
                    .font(Theme.Typography.cardTitle)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Artist card (circular)

struct ArtistCard: View {
    let artist: ArtistSummary
    var size: CGFloat = 128
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(spacing: 10) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
            }
            .frame(width: size + 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}

// MARK: - Horizontal shelf

/// A horizontal scroll section whose track reaches the column edges;
/// the resting inset lives inside the HStack (kaset's slide-under trick).
struct Shelf<Content: View>: View {
    let title: LocalizedStringKey
    var seeAll: (() -> Void)?
    var spacing: CGFloat = Theme.Spacing.component
    /// Height of one row of cards.
    ///
    /// Supplying it lets the shelf build its cards lazily, which matters more
    /// than it sounds: a plain `HStack` instantiates every card in the shelf and
    /// keeps it in the responder tree, so hit testing walks all of them on every
    /// frame of a *vertical* scroll — including the ones scrolled off the side
    /// and never seen. Measured at roughly half the cost of scrolling the home
    /// page. It has to be stated rather than measured because a `LazyHStack`
    /// reports no height until something has been scrolled into view, which
    /// leaves the enclosing horizontal ScrollView with nothing to lay out
    /// against and collapses the whole page.
    var rowHeight: CGFloat?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: title, action: seeAll)
                .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                cards
                    .padding(.vertical, Theme.Layout.shelfVerticalBreathing)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
        }
    }

    private var edgeInset: some View {
        Color.clear.frame(width: max(0, Theme.Layout.contentInset - spacing), height: 1)
    }

    @ViewBuilder
    private var cards: some View {
        if let rowHeight {
            LazyHStack(alignment: .top, spacing: spacing) {
                edgeInset
                content()
                edgeInset
            }
            .frame(height: rowHeight)
        } else {
            HStack(alignment: .top, spacing: spacing) {
                edgeInset
                content()
                edgeInset
            }
        }
    }
}

// MARK: - Shared section scroll container

/// The one horizontal-scroll container every home section uses.
///
/// Encodes the section standard `Shelf` already follows: the track reaches
/// the column edges, the resting inset lives inside the stack, 6pt of
/// vertical breathing room so hover shadows and press scale never clip, and
/// scroll clipping stays off for the same reason.
///
/// `edgeInset` is the resting leading edge of the first item — `contentInset`
/// for cover cards, `trackListInset` for rows, whose own horizontal padding
/// puts their artwork on the same 24pt line as the section titles and the
/// cover cards. `rowHeight` pins the stack when the section sizes itself
/// from a fitted height (新碟上架); pass nil when the content sizes itself.
struct SectionShelfScroll<Content: View>: View {
    var edgeInset: CGFloat = Theme.Layout.contentInset
    var spacing: CGFloat = Theme.Spacing.component
    var rowHeight: CGFloat?
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: spacing) {
                content()
            }
            .frame(height: rowHeight)
            .padding(.horizontal, edgeInset)
            .padding(.vertical, Theme.Layout.shelfVerticalBreathing)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }
}

// MARK: - Adaptive card grid

/// Set by `CardGrid` on compact iOS so cards fill their (even) column instead
/// of staying a fixed 160pt — which on narrow iPhones only fit one per row.
private struct FlexibleCardWidthKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var flexibleCardWidth: Bool {
        get { self[FlexibleCardWidthKey.self] }
        set { self[FlexibleCardWidthKey.self] = newValue }
    }
}

struct CardGrid<Content: View>: View {
    var minWidth: CGFloat = Theme.Layout.cardSize
    @ViewBuilder var content: () -> Content

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var isCompact: Bool { horizontalSizeClass == .compact }
    #else
    private var isCompact: Bool { false }
    #endif

    private var columns: [GridItem] {
        isCompact
            ? [GridItem(.flexible(), spacing: Theme.Spacing.component, alignment: .top),
               GridItem(.flexible(), spacing: Theme.Spacing.component, alignment: .top)]
            : [GridItem(.adaptive(minimum: minWidth, maximum: minWidth + 40),
                        spacing: Theme.Spacing.section, alignment: .top)]
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: isCompact ? Theme.Spacing.section : Theme.Spacing.group) {
            content()
        }
        .environment(\.flexibleCardWidth, isCompact)
    }
}

// MARK: - Error / empty states

struct ErrorStateView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("加载失败").font(Theme.Typography.cardTitle)
            Text(message)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重试", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Layout.emptyStateInset)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(Theme.Typography.cardTitle)
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Featured card

/// Wide featured card, Apple Music style: large cover, title, subtitle
/// and play button on a background tinted from the cover itself.
///
/// Width comes from the parent; height follows the artwork
/// (`coverSize` + 2 × `Spacing.component` = 160pt). The tint reuses the
/// detail-page machinery, not a second extractor: `DetailArtworkProvider`
/// (160px download, 1×1 average, 80-entry cache, off the main thread)
/// plus `DetailArtworkMath` (dark/light mix, luminance flip, fallback).
/// The card flips its own `colorScheme` by the artwork luminance — the
/// same flip DetailArtworkBackground applies to a page — so the title
/// and subtitle use plain `.primary` / `.secondary` and stay readable
/// on any cover. Before the tint lands the fallback follows the system
/// scheme, so the card matches the page it sits on. A failed tint load
/// keeps the fallback; it never blocks the card.
struct FeaturedCard: View {
    let coverURL: URL?
    let title: String
    let subtitle: String?
    let onPlay: () -> Void
    let onOpen: () -> Void

    /// Large card artwork: ArtistCard's artwork size.
    static let coverSize: CGFloat = 128
    /// 44pt tap target, the app-wide minimum (HomeLoginPrompt, toplist retry).
    private static let playButtonSize: CGFloat = 44

    /// Play glyph proportion from PlayOverlayButton (size × 0.38).
    private var playIconSize: CGFloat { Self.playButtonSize * 0.38 }

    @Environment(\.colorScheme) private var systemScheme
    @State private var assets: DetailArtworkAssets?

    /// Mixed tint + luminance flag; the system-scheme fallback while
    /// the tint is loading or the cover has no URL.
    private var palette: DetailArtworkAssets {
        assets ?? .fallback(dark: systemScheme == .dark)
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Theme.Spacing.component) {
                cover
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(title)
                        .font(Theme.Typography.cardTitle)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .lineLimit(2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.Spacing.component)
            .background { tintedBackground }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .task(id: coverURL) {
            guard let coverURL else { return }
            let provider = DetailArtworkProvider.shared
            if let cached = await provider.cachedAssets(for: coverURL) {
                assets = cached
                return
            }
            guard let loaded = await provider.assets(for: coverURL),
                  !Task.isCancelled else { return }
            let animation: Animation? = Platform.isReduceMotionEnabled ? nil : AppAnimation.quick
            withAnimation(animation) {
                assets = loaded
            }
        }
    }

    /// Cover with the play button overlaid on its bottom-trailing
    /// corner, so the text column keeps its full width. The inner
    /// button wins taps inside its 44pt circle; the card opens elsewhere.
    /// (CoverCard nests its play button the same way on macOS.)
    private var cover: some View {
        ZStack(alignment: .bottomTrailing) {
            CachedAsyncImage(url: coverURL)
                .frame(width: Self.coverSize, height: Self.coverSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
            Button(action: onPlay) {
                Image(systemName: "play.fill")
                    .font(.system(size: playIconSize, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: Self.playButtonSize, height: Self.playButtonSize)
                    .background(Theme.accent, in: Circle())
                    .shadow(color: Theme.Shadow.elevated.color, radius: Theme.Shadow.elevated.radius, x: Theme.Shadow.elevated.x, y: Theme.Shadow.elevated.y)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放")
            .padding(Theme.Spacing.small)
        }
        .frame(width: Self.coverSize, height: Self.coverSize)
    }

    /// DetailArtworkBackground's artwork layer, scoped to the card:
    /// mixed tint + blurred cover at 0.22 + the same top-to-bottom
    /// scrim (dark art gets black, light art white).
    private var tintedBackground: some View {
        ZStack {
            palette.background
            if let image = palette.blurredImage {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 18)
                    .opacity(0.22)
            }
            LinearGradient(
                colors: palette.isDark
                    ? [.black.opacity(0.08), .black.opacity(0.24), .black.opacity(0.40)]
                    : [.white.opacity(0.06), .white.opacity(0.16), .white.opacity(0.30)],
                startPoint: .top, endPoint: .bottom)
        }
    }
}

/// Loading placeholder for FeaturedCard: the same footprint
/// (`coverSize` + 2 × `Spacing.component` = 160pt tall), width from
/// the parent.
struct FeaturedCardSkeleton: View {
    var body: some View {
        SkeletonView(cornerRadius: Theme.Radius.detail)
            .frame(height: FeaturedCard.coverSize + Theme.Spacing.component * 2)
    }
}
