import SwiftUI

/// Home ranking section: horizontally swiping chart cards, each with
/// its cover header and ten ranked rows. Charts load their tracks lazily as
/// their card appears; the header opens the all-charts page.
struct HomeToplistsSection: View {
    @ObservedObject var model: HomeViewModel
    @Environment(\.openDestination) private var openDestination
    private let player = PlayerService.shared

    /// Widest a chart card gets on a phone: the column minus the peek of
    /// the next card. (Local constant — no Theme token exists for it.)
    private static let maxChartCardWidth: CGFloat = 357

    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var chartRowHeight: CGFloat = 68
    /// Chart header row, taller than a song row so its 60pt cover and
    /// 22pt name breathe. The ten song rows keep `chartRowHeight`.
    @ScaledMetric(relativeTo: .body) private var chartHeaderHeight: CGFloat = 76
    #else
    private var chartRowHeight: CGFloat { 56 }
    private var chartHeaderHeight: CGFloat { 68 }
    #endif

    /// Divider plus the space above and below it.
    private var dividerBlockHeight: CGFloat { Theme.Layout.shelfVerticalBreathing * 2 + 0.5 }

    /// Chart header row, its divider block, then ten song rows 1pt apart.
    private var toplistHeight: CGFloat {
        chartHeaderHeight + dividerBlockHeight + chartRowHeight * 10 + 9
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "排行榜", action: { openDestination(.toplists) }, largeTitle: true)
            .padding(.horizontal, Theme.Layout.contentInset)

            GeometryReader { geometry in
                // Same column geometry as the song shelves: the track is
                // inset by trackListInset, so the chart artwork lands on
                // the contentInset line like the cover cards.
                let available = geometry.size.width - 2 * Theme.Layout.trackListInset
                #if os(iOS)
                let peek: CGFloat = UIDevice.current.userInterfaceIdiom == .phone && model.toplists.count > 1 ? Theme.Spacing.section : 0
                #else
                let peek: CGFloat = 0
                #endif
                let width = max(1, min(Self.maxChartCardWidth, available - peek))
                SectionShelfScroll(edgeInset: Theme.Layout.trackListInset) {
                    ForEach(model.toplists) { chart in
                        chartCard(chart, width: width)
                    }
                }
            }
            // The card carries 10pt of padding on each side (see
            // HomeToplistPreview) and the container adds 6pt of breathing
            // room above and below; the reserved height grows by the same.
            .frame(height: model.toplists.isEmpty ? 0 : toplistHeight + 20 + 2 * Theme.Layout.shelfVerticalBreathing)
        }
    }

    /// One chart card, extracted so `body` stays type-checkable: the
    /// full HomeToplistPreview initializer plus `.equatable` / `.frame` /
    /// `.task` in the ForEach made the compiler give up on the whole
    /// body ("unable to type-check this expression in reasonable time",
    /// #119). (The old `.id` pop-back anchor lived here too; the home
    /// page now keeps its offset with ScrollOffsetKeeper instead.)
    private func chartCard(_ chart: ToplistItem, width: CGFloat) -> some View {
        HomeToplistPreview(
            chart: chart,
            rowHeight: chartRowHeight,
            headerHeight: chartHeaderHeight,
            reservedHeight: toplistHeight,
            tracks: model.toplistTracks[chart.id],
            previousRanks: model.toplistPreviousRanks[chart.id] ?? [:],
            growthRatios: model.toplistGrowthRatios[chart.id] ?? [:],
            failed: model.failedToplistIDs.contains(chart.id),
            onRetry: { Task { await model.retryToplistTracks(id: chart.id) } },
            onOpen: { openDestination(.playlist(chart.id, nil)) },
            onPlay: { track, tracks in
                player.play(tracks: tracks, source: .playlist(chart.id), startAt: track,
                            context: .playlist(id: chart.id, name: chart.name))
            }
        )
        .equatable()
        .frame(width: width)
        .task { await model.loadToplistTracks(id: chart.id) }
    }
}

/// Equatable on its data only: one chart finishing its load must not rebuild
/// the ten rows of every other chart.
private struct HomeToplistPreview: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chart.id == rhs.chart.id && lhs.chart.name == rhs.chart.name
            && lhs.chart.coverImgUrl == rhs.chart.coverImgUrl
            && lhs.chart.updateFrequency == rhs.chart.updateFrequency
            && lhs.rowHeight == rhs.rowHeight && lhs.headerHeight == rhs.headerHeight
            && lhs.reservedHeight == rhs.reservedHeight
            && lhs.failed == rhs.failed
            && lhs.tracks?.map(\.id) == rhs.tracks?.map(\.id)
            && lhs.previousRanks == rhs.previousRanks && lhs.growthRatios == rhs.growthRatios
    }

    let chart: ToplistItem
    let rowHeight: CGFloat
    let headerHeight: CGFloat
    let reservedHeight: CGFloat
    let tracks: [Track]?
    let previousRanks: [Int: Int]
    let growthRatios: [Int: Double]
    let failed: Bool
    let onRetry: () -> Void
    let onOpen: () -> Void
    let onPlay: (Track, [Track]) -> Void

    static let dividerBlockHeight: CGFloat = Theme.Layout.shelfVerticalBreathing * 2 + 0.5

    private var contentMinHeight: CGFloat { reservedHeight - headerHeight - Self.dividerBlockHeight }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The chart header is laid out exactly like a song row.
            Button(action: onOpen) {
                HStack(spacing: Theme.Spacing.control) {
                    CachedAsyncImage(url: chart.coverImgUrl?.resizedImageURL(160), animated: false)
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(chart.name)
                            .font(Theme.Typography.detailTitle)
                            .lineLimit(1)
                        if let frequency = chart.updateFrequency, !frequency.isEmpty {
                            Text(frequency)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: TrackRow.chartRankColumnWidth)
                }
                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                .foregroundStyle(.primary)
                .frame(height: headerHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, Theme.Layout.shelfVerticalBreathing)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                .padding(.bottom, Theme.Layout.shelfVerticalBreathing)
            if let tracks, !tracks.isEmpty {
                LazyVStack(spacing: 1) {
                    ForEach(Array(tracks.prefix(10).enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track, index: index + 1, style: .compact,
                                 chartRank: index + 1, previousChartRank: previousRanks[track.id],
                                 chartGrowthRatio: growthRatios[track.id]) {
                            onPlay(track, tracks)
                        }
                        .accessibilityLabel("第 \(index + 1) 名，\(track.name)，\(track.artistNames)")
                    }
                }
            } else if failed {
                VStack(spacing: Theme.Spacing.control) {
                    Text("榜单歌曲加载失败")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                    Button("重试", action: onRetry)
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            } else if tracks != nil {
                Text("暂无榜单歌曲")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            } else {
                // One skeleton per card, not one "正在加载榜单" label per
                // card: up to five identical loading rows was the old look.
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(0..<10, id: \.self) { _ in
                        HStack(spacing: Theme.Spacing.control) {
                            SkeletonView(cornerRadius: Theme.Radius.small)
                                .frame(width: 52, height: 52)
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                SkeletonView(cornerRadius: Theme.Radius.badge)
                                    .frame(width: 160, height: 12)
                                SkeletonView(cornerRadius: Theme.Radius.badge)
                                    .frame(width: 110, height: 10)
                            }
                            Spacer()
                        }
                        // Same 10pt row inset as the real TrackRow, so the
                        // skeleton artwork lands on the same line.
                        .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                        .frame(height: rowHeight)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            }
        }
        // One card treatment for charts everywhere (see Explore
        // ToplistGrid): quiet .primary 0.04 fill. Radius 16 with 10pt of
        // padding leaves the 6pt artwork radius exactly on the nested
        // rule (16 − 10 = 6).
        .padding(10)
        .background(.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
    }
}

/// Full list for the 近期热播 shelf.
struct TrendingSongsView: View {
    let tracks: [Track]

    var body: some View {
        // Head/tail split (W2-③): the scroll view's single `spacing`
        // drives both the top gap and the rows→footer gap, so the two
        // standard values are composed here instead of sharing one
        // number — top is `pageTopPadding` (4pt iOS / 16pt macOS) via
        // `spacing`, and the rows→clearance gap reaches the 28pt section
        // spacing with the footer's top padding (28 − pageTopPadding);
        // 16pt sits below the spacer, the bottom breathing every
        // browsing page uses.
        TrackListScrollView(trackIDs: tracks.map(\.id), spacing: Theme.Layout.pageTopPadding) {
            #if os(iOS)
            // Big title + avatar on the 24pt content edge (see
            // PageTitleHeader); the title header carries the page-top
            // padding, and the 28pt section gap below it is composed
            // like the footer: this bottom padding plus the scroll
            // view's spacing (pageTopPadding).
            PageTitleHeader(title: "近期热播")
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Layout.pageTopPadding)
                .padding(.bottom, 28 - Theme.Layout.pageTopPadding)
            #else
            EmptyView()
            #endif
        } rows: { layout in
            TrackListView(tracks: tracks, source: .none, layout: layout)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.top, 28 - Theme.Layout.pageTopPadding)
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("近期热播")
        #endif
        // Plain background: cover bleed lives only behind the player and
        // detail headers, never as a full-page tint.
        // Landscape Cover Flow (Phase 9, N11): the trending list, which
        // arrives with its destination and never loads more.
        .phoneCoverFlow(title: String(localized: "近期热播"), tracks: tracks,
                        isLoading: false, cover: tracks.first?.album.picUrl,
                        source: .none, context: nil)
    }
}
