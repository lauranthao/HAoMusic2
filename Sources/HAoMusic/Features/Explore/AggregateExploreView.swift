// AggregateExploreView.swift — the aggregate explore page: the
// all-platform toplists shelf, then one two-row shelf per merged
// category, each card badged with its platform.
//
// (Phase 6, N5: the aggregate explore. Category shelves load their
// first page lazily, when the shelf scrolls into view — the page never
// fires ~20 category fetches at once. A platform that fails degrades to
// its own footnote + retry, never to a blank page. Chart cards reuse
// ToplistGrid's cell values (140pt cover, name, frequency, top-3
// previews, 10pt card padding) in a horizontal two-row shelf.)
import SwiftUI

struct AggregateExploreView: View {
    @ObservedObject private var model = AggregateExploreModel.shared
    @ObservedObject private var mode = AggregateMode.shared
    @Environment(\.openDestination) private var openDestination
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if mode.providers.count > 1 {
                    AggregateModePicker(label: "精选", isAggregate: $mode.isAggregateExplore)
                }
                toplistsShelf
                ForEach(model.categories, id: \.title) { category in
                    AggregateCategoryShelf(category: category)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.pageTopPadding)
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        #if os(macOS)
        .navigationTitle("精选")
        #endif
        .task {
            await model.sync()
            await model.loadToplists()
        }
        .onChange(of: mode.browsingProviders) { _ in
            Task {
                await model.sync()
                await model.loadToplists()
            }
        }
    }

    private var toplistsShelf: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "排行榜", action: { openDestination(.aggregateToplists) }, largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            if model.toplistsLoading && model.toplists.isEmpty {
                ExploreToplistSkeleton()
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if model.toplists.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "暂无榜单")
                    .padding(.vertical, Theme.Layout.emptyStateInset)
            } else {
                // Two rows of chart cards, scrolling horizontally.
                let columns = stride(from: 0, to: model.toplists.count, by: 2)
                    .map { Array(model.toplists[$0..<min($0 + 2, model.toplists.count)]) }
                let cardHeight: CGFloat = 140 + 20
                SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                   rowHeight: cardHeight * 2 + Theme.Spacing.component) {
                    ForEach(columns.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                            ForEach(columns[index]) { item in
                                AggregateToplistCard(item: item)
                            }
                        }
                    }
                }
            }
            if !model.toplistsFailedProviders.isEmpty {
                HStack(spacing: Theme.Spacing.small) {
                    Text("\(model.toplistsFailedProviders.map(\.name).joined(separator: "、"))榜单加载失败")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        Task { await model.loadToplists(force: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minHeight: 44)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }
}

/// One chart card in the toplists shelf: the ToplistGrid cell (140pt
/// cover, name, frequency, top-3 previews) at a fixed 300pt width, with
/// a provider-scoped link.
private struct AggregateToplistCard: View {
    let item: AggregateToplistItem

    /// "1. 歌名 - 歌手", with whichever half the service left out
    /// dropped instead of a dangling " - " (the ToplistGrid rule).
    private func previewLine(index: Int, preview: ToplistTrackPreview) -> String {
        let parts = [preview.first, preview.second].filter { !$0.isEmpty }
        return "\(index + 1). \(parts.joined(separator: " - "))"
    }

    var body: some View {
        NavigationLink(value: Destination.playlist(item.toplist.id, item.provider)) {
            HStack(spacing: Theme.Spacing.component) {
                CachedAsyncImage(url: item.toplist.coverImgUrl?.resizedImageURL(384))
                    .frame(width: 140, height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    HStack(spacing: Theme.Spacing.small) {
                        Text(item.toplist.name)
                            .font(Theme.Typography.homeCardTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(item.provider.shortName)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                    if let frequency = item.toplist.updateFrequency, !frequency.isEmpty {
                        Text(frequency)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.tertiary)
                    }
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        ForEach(Array(item.toplist.tracks.prefix(3).enumerated())
                            .filter { !$0.element.first.isEmpty || !$0.element.second.isEmpty },
                                id: \.offset) { i, preview in
                            Text(previewLine(index: i, preview: preview))
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: 300)
    }
}

/// One merged category's two-row shelf. Its first page loads lazily,
/// when the shelf scrolls into view.
private struct AggregateCategoryShelf: View {
    let category: ExploreCategory

    @ObservedObject private var exploreModel = AggregateExploreModel.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        if let model = exploreModel.categoryModel(for: category.title) {
            shelf(model: model)
        }
    }

    @ViewBuilder
    private func shelf(model: ExploreCategoryModel) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: LocalizedStringKey(category.title),
                          action: { openDestination(.exploreCategory(category.title)) },
                          largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            if model.loading && model.playlists.isEmpty {
                // Skeleton mirroring the two-row shelf: square covers +
                // one title line per card.
                VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                    ForEach(0..<2, id: \.self) { _ in
                        HStack(spacing: Theme.Spacing.component) {
                            ForEach(0..<3, id: \.self) { _ in
                                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                                    SkeletonView()
                                        .aspectRatio(1, contentMode: .fit)
                                        .frame(width: 160)
                                    SkeletonView(cornerRadius: Theme.Radius.badge)
                                        .frame(width: 120, height: 22)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else if model.playlists.isEmpty {
                if model.errorMessage != nil {
                    ShelfErrorRow(message: "加载失败") {
                        Task { await model.loadInitial() }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, Theme.Layout.emptyStateInset)
                }
            } else {
                // Two rows of playlist covers, scrolling horizontally.
                let columns = stride(from: 0, to: model.playlists.count, by: 2)
                    .map { Array(model.playlists[$0..<min($0 + 2, model.playlists.count)]) }
                let size: CGFloat = Theme.Layout.cardSize
                let twoRowHeight = (size + Theme.Layout.coverCardTextHeight) * 2 + Theme.Spacing.component
                SectionShelfScroll(edgeInset: Theme.Layout.contentInset, rowHeight: twoRowHeight) {
                    ForEach(columns.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                            ForEach(columns[index]) { item in
                                playlistCard(item: item)
                            }
                        }
                    }
                }
                if let errorMessage = model.errorMessage {
                    HStack(spacing: Theme.Spacing.small) {
                        Text(errorMessage)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            Task { await model.retryFailed() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 44)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
            }
        }
        .task { await model.loadInitial() }
    }

    private func playlistCard(item: AggregatePlaylistItem) -> some View {
        NavigationLink(value: Destination.playlist(item.playlist.id, item.provider)) {
            CoverCardBody(
                coverURL: item.playlist.coverURL?.resizedImageURL(384),
                title: item.playlist.name,
                subtitle: item.playlist.copywriter,
                playCount: item.playlist.playCount,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                titleFont: Theme.Typography.homeCardTitle
            ) {
                playPlaylist(item.playlist.id, provider: item.provider)
            }
            .overlay(alignment: .topLeading) {
                Text(item.provider.shortName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(8)
            }
        }
        .buttonStyle(.plain)
    }

    /// Playlist detail + tracks, fetched in the playlist's own provider
    /// scope (the base provider never moves).
    private func playPlaylist(_ id: Int, provider: MusicProvider) {
        Task {
            let result: (String, [Track])? = await MusicProviderContext.scope(provider) {
                guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return nil }
                var tracks = detail.playlist.tracks
                if tracks.isEmpty, id >= 0 {
                    let ids = detail.playlist.trackIds.map(\.id)
                    tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
                }
                guard !tracks.isEmpty else { return nil }
                return (detail.playlist.name, tracks)
            }
            guard let (name, tracks) = result else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: name))
        }
    }
}

// MARK: - Aggregate explore pages

/// One merged category as a full grid, with load-more on scroll and
/// per-platform retry.
struct AggregateExploreCategoryPage: View {
    let title: String

    @ObservedObject private var exploreModel = AggregateExploreModel.shared
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        if let model = exploreModel.categoryModel(for: title) {
            page(model: model)
        } else {
            EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                .padding(.vertical, 56)
        }
    }

    @ViewBuilder
    private func page(model: ExploreCategoryModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: title)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if model.loading && model.playlists.isEmpty {
                    CardGrid(minWidth: 200) {
                        ForEach(0..<6, id: \.self) { _ in
                            ExploreCardSkeleton()
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else if model.playlists.isEmpty {
                    if model.errorMessage != nil {
                        ErrorStateView(message: model.errorMessage ?? "") {
                            Task { await model.loadInitial() }
                        }
                        .frame(minHeight: 300)
                    } else {
                        EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                            .padding(.vertical, 56)
                    }
                } else {
                    CardGrid(minWidth: 200) {
                        ForEach(Array(model.playlists.enumerated()), id: \.element.id) { index, item in
                            NavigationLink(value: Destination.playlist(item.playlist.id, item.provider)) {
                                CoverCardBody(
                                    coverURL: item.playlist.coverURL?.resizedImageURL(384),
                                    title: item.playlist.name,
                                    subtitle: item.playlist.copywriter,
                                    playCount: item.playlist.playCount,
                                    size: 200,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                    titleFont: Theme.Typography.homeCardTitle
                                ) {
                                    playPlaylist(item.playlist.id, provider: item.provider)
                                }
                                .overlay(alignment: .topLeading) {
                                    Text(item.provider.shortName)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.black.opacity(0.55), in: Capsule())
                                        .padding(8)
                                }
                            }
                            .buttonStyle(.plain)
                            .staggeredAppearance(index: index, id: "agg-explore-\(item.id)")
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if model.loadingMore {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.regular)
                            Spacer()
                        }
                        .padding(.vertical, Theme.Layout.sectionSpacing)
                    } else if model.hasMore, model.errorMessage == nil {
                        Color.clear
                            .frame(height: 1)
                            .onAppear { Task { await model.loadMore() } }
                    }
                    if let errorMessage = model.errorMessage {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(errorMessage)
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                            Button("重试") {
                                Task { await model.retryFailed() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .frame(minHeight: 44)
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(title)
        #endif
        .task { await model.loadInitial() }
    }

    /// Playlist detail + tracks, fetched in the playlist's own provider
    /// scope (the base provider never moves).
    private func playPlaylist(_ id: Int, provider: MusicProvider) {
        Task {
            let result: (String, [Track])? = await MusicProviderContext.scope(provider) {
                guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return nil }
                var tracks = detail.playlist.tracks
                if tracks.isEmpty, id >= 0 {
                    let ids = detail.playlist.trackIds.map(\.id)
                    tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
                }
                guard !tracks.isEmpty else { return nil }
                return (detail.playlist.name, tracks)
            }
            guard let (name, tracks) = result else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: name))
        }
    }
}

/// All platforms' charts, one section per platform, each in two
/// horizontal rows (the "榜单页按平台分两横排" rule).
struct AggregateToplistsPage: View {
    @ObservedObject private var model = AggregateExploreModel.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: "排行榜")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if model.toplistsLoading && model.toplistsByProviderList.isEmpty {
                    ExploreToplistSkeleton()
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else if model.toplistsByProviderList.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无榜单")
                        .padding(.vertical, 56)
                } else {
                    ForEach(model.toplistsByProviderList, id: \.provider) { entry in
                        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
                                Text(entry.provider.shortName)
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Theme.accentText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.12), in: Capsule())
                                SectionHeader(title: LocalizedStringKey(entry.provider.name),
                                              largeTitle: true)
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                            // Two horizontal rows of chart cards.
                            let columns = stride(from: 0, to: entry.items.count, by: 2)
                                .map { Array(entry.items[$0..<min($0 + 2, entry.items.count)]) }
                            let cardHeight: CGFloat = 140 + 20
                            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                               rowHeight: cardHeight * 2 + Theme.Spacing.component) {
                                ForEach(columns.indices, id: \.self) { index in
                                    VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                                        ForEach(columns[index]) { toplist in
                                            AggregateToplistCard(item: AggregateToplistItem(
                                                provider: entry.provider, toplist: toplist))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if !model.toplistsFailedProviders.isEmpty {
                    HStack(spacing: Theme.Spacing.small) {
                        Text("\(model.toplistsFailedProviders.map(\.name).joined(separator: "、"))榜单加载失败")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            Task { await model.loadToplists(force: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 44)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle("排行榜")
        #endif
        .task { await model.loadToplists() }
    }
}
