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
                    .font(.system(size: 15, weight: .medium))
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
    /// Home shelves use the 28pt section title; everywhere else keeps
    /// the 22pt default. Opt-in only.
    var largeTitle: Bool = false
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
            SectionHeader(title: title, action: seeAll, largeTitle: largeTitle)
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

/// Full-width hero card, Apple Music style: the cover fills the whole
/// card, a bottom gradient carries a large title + subtitle in white,
/// and a 48pt play button sits bottom-trailing.
///
/// Width comes from the parent; height is `cardHeight` (340pt). White
/// text needs no cover-luminance flip: the gradient runs to black 0.78
/// at the bottom, so the title stays readable on any cover. No cover
/// URL falls back to the accent gradient (same fallback as FeatureCard).
/// The inner play button wins taps inside its 48pt circle; the card
/// opens elsewhere.
struct FeaturedCard: View {
    let coverURL: URL?
    let title: String
    let subtitle: String?
    let onPlay: () -> Void
    let onOpen: () -> Void

    /// Full-width hero height.
    static let cardHeight: CGFloat = 340
    /// 48pt play button, larger than the 44pt app-wide minimum, so the
    /// hero's play action reads at a glance.
    private static let playButtonSize: CGFloat = 48

    /// Play glyph proportion from PlayOverlayButton (size × 0.38).
    private var playIconSize: CGFloat { Self.playButtonSize * 0.38 }

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .bottomLeading) {
                if let coverURL {
                    // CachedAsyncImage is resizable + fill, so it crops
                    // to the card frame like a full-bleed photo.
                    CachedAsyncImage(url: coverURL)
                        .frame(maxWidth: .infinity, minHeight: Self.cardHeight, maxHeight: Self.cardHeight)
                } else {
                    Theme.accentGradient
                        .frame(maxWidth: .infinity, minHeight: Self.cardHeight, maxHeight: Self.cardHeight)
                }
                LinearGradient(
                    colors: [.black.opacity(0), .black.opacity(0.25), .black.opacity(0.78)],
                    startPoint: .top, endPoint: .bottom)
                HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(title)
                            .font(Theme.Typography.detailHeroTitle)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(.white)
                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(Theme.Typography.secondary)
                                .lineLimit(2)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                    Spacer(minLength: Theme.Spacing.control)
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: playIconSize, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: Self.playButtonSize, height: Self.playButtonSize)
                            .compatGlass(in: Circle())
                            .shadow(color: Theme.Shadow.elevated.color, radius: Theme.Shadow.elevated.radius, x: Theme.Shadow.elevated.x, y: Theme.Shadow.elevated.y)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("播放")
                }
                .padding(Theme.Spacing.section)
            }
            .frame(height: Self.cardHeight)
            // Local 18pt radius: Radius.detail (16) is shared with the
            // detail Hero, Explore and 汽水首页, so it must not change.
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}

/// Loading placeholder for FeaturedCard: the same 340pt footprint,
/// width from the parent.
struct FeaturedCardSkeleton: View {
    var body: some View {
        SkeletonView(cornerRadius: 18)
            .frame(height: FeaturedCard.cardHeight)
    }
}
