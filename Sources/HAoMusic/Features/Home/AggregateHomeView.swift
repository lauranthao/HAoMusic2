// AggregateHomeView.swift — the aggregate home page: the featured row
// plus every enabled platform's sections, grouped (scenes, then songs,
// then playlists, then albums, then artists).
//
// (Phase 6, N3: the aggregate home. A failed platform degrades to its
// own retry row, never to a blank page. The mode switch sits under the
// title in-flow, mirroring the library's switch. The featured row and
// every shelf reuse the home's own components — Shelf/SectionShelfScroll,
// CoverCardBody, TrackListView, ArtistCard — with a provider badge
// (shortName) on each section header, so a row is never anonymous.)
import SwiftUI

/// The aggregate-mode switch, shared by the home and explore tabs:
/// "当前平台" keeps the per-platform page, "全部平台" shows the
/// aggregate page. Mirrors the library's switch (IOSLibraryView).
struct AggregateModePicker: View {
    let label: String
    @Binding var isAggregate: Bool

    var body: some View {
        Picker(label, selection: $isAggregate) {
            Text("当前平台").tag(false)
            Text("全部平台").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

/// Section header with the platform's shortName badge in front of the
/// title, so a shelf is never anonymous.
private struct AggregateSectionHeader: View {
    let provider: MusicProvider
    let title: String
    var seeAll: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
            Text(provider.shortName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.accent.opacity(0.12), in: Capsule())
            SectionHeader(title: LocalizedStringKey(title), action: seeAll, largeTitle: true)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

struct AggregateHomeView: View {
    @ObservedObject private var model = AggregateHomeModel.shared
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if mode.providers.count > 1 {
                    AggregateModePicker(label: "首页", isAggregate: $mode.isAggregateHome)
                }
                featuredRow
                ForEach(model.homes) { home in
                    homeSections(home)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.pageTopPadding)
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        #if os(macOS)
        .navigationTitle("推荐")
        #endif
        .task {
            await model.load()
        }
        .onChange(of: mode.browsingProviders) { _ in
            Task { await model.load() }
        }
    }

    private var featuredRow: some View {
        SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                           rowHeight: AggregateFeaturedCard.height) {
            ForEach(model.featureSlots) { feature in
                AggregateFeaturedCard(
                    feature: feature,
                    onOpen: { openFeature(feature) },
                    onPlay: { playFeature(feature) })
            }
        }
    }

    /// FM and scene cards have no detail page to push (FM is a tab;
    /// a scene plays straight from its tile, like the Qishui home):
    /// tapping one starts playback.
    private func openFeature(_ feature: AggregateFeature) {
        switch feature.kind {
        case .daily:
            openDestination(.aggregateHomeSection(.daily(provider: feature.provider)))
        case .fm, .scene:
            playFeature(feature)
        case .radar:
            if let id = feature.playlistID { openDestination(.radarPlaylist(id)) }
        case .playlist:
            if let id = feature.playlistID { openDestination(.playlist(id, feature.provider)) }
        }
    }

    private func playFeature(_ feature: AggregateFeature) {
        switch feature.kind {
        case .daily:
            player.play(tracks: feature.tracks, source: .daily, context: .daily)
        case .fm:
            player.startFM(provider: feature.provider)
        case .scene:
            if let scene = feature.scene { player.playQishuiScene(scene) }
        case .radar, .playlist:
            if let id = feature.playlistID { playPlaylist(id, provider: feature.provider) }
        }
    }

    @ViewBuilder
    private func homeSections(_ home: AggregateProviderHome) -> some View {
        if home.provider == .qishui {
            scenesSection(home)
        }
        if home.isSignedIn, !home.daily.isEmpty {
            songShelf(provider: home.provider, title: home.provider.dailySongsTitle,
                      tracks: home.daily,
                      section: .daily(provider: home.provider))
        }
        if !home.suggestions.isEmpty {
            songShelf(provider: home.provider, title: "为你推荐",
                      tracks: home.suggestions,
                      section: .songs(provider: home.provider, title: "为你推荐"))
        }
        ForEach(home.songShelves) { shelf in
            songShelf(provider: home.provider, title: shelf.title, tracks: shelf.tracks,
                      section: .songs(provider: home.provider, title: shelf.title))
        }
        ForEach(home.playlistShelves) { shelf in
            playlistShelf(provider: home.provider, title: shelf.title, playlists: shelf.playlists,
                          section: .playlists(provider: home.provider, title: shelf.title))
        }
        if !home.albums.isEmpty {
            albumShelf(home)
        }
        if !home.artists.isEmpty {
            artistShelf(home)
        }
        // A failed platform degrades to its own retry row, never to a
        // blank gap: daily/radars/catalog all failed, or discovery
        // failed with nothing to show.
        if (home.dailyFailed && home.daily.isEmpty)
            || home.catalogFailed
            || (!home.discovery.failedSlots.isEmpty && home.discovery.contents.isEmpty) {
            ShelfErrorRow(message: "\(home.provider.name)内容加载失败") {
                Task { await home.load(force: true) }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// Qishui scenes shelf (120x88 tiles, the Qishui home's own shape).
    /// The load is lazy: this .task only fires when the section scrolls
    /// into view, so users who never reach Qishui pay no scene request.
    private func scenesSection(_ home: AggregateProviderHome) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            AggregateSectionHeader(provider: home.provider, title: "听歌场景")
            SectionShelfScroll(edgeInset: Theme.Layout.contentInset, rowHeight: 88) {
                ForEach(home.scenes) { scene in
                    Button {
                        player.playQishuiScene(scene)
                    } label: {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            Image(systemName: icon(for: scene.mode))
                                .font(.system(size: 26, weight: .medium))
                                .foregroundStyle(Theme.accentText)
                            Text(scene.title)
                                .font(Theme.Typography.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .frame(width: 120, height: 88, alignment: .leading)
                        .padding(Theme.Spacing.control)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.detail,
                                                     style: .continuous).fill(.quaternary.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task { await home.loadScenesIfNeeded() }
    }

    /// Qishui mode icon (the Qishui home's own mapping: familiar and
    /// fresh have symbols, everything else is the waveform).
    private func icon(for mode: String) -> String {
        switch mode {
        case "familiar": return "heart.fill"
        case "fresh": return "sparkles"
        default: return "waveform"
        }
    }

    /// Songs per column, columns scrolling horizontally — the same shape
    /// as the home's song shelves (three songs per column).
    private func songShelf(provider: MusicProvider, title: String, tracks: [Track],
                           section: AggregateHomeSection) -> some View {
        let shown = Array(tracks.prefix(30))
        let columns = stride(from: 0, to: shown.count, by: 3)
            .map { Array(shown[$0..<min($0 + 3, shown.count)]) }
        let columnWidth = max(240, (Platform.screenWidth - Theme.Layout.contentInset * 2) * 0.86)
        return VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title,
                                   seeAll: { openDestination(.aggregateHomeSection(section)) })
            SectionShelfScroll(edgeInset: Theme.Layout.trackListInset) {
                ForEach(columns.indices, id: \.self) { index in
                    TrackListView(tracks: columns[index], style: .compact, source: .none)
                        .frame(width: columnWidth)
                }
            }
        }
    }

    private func playlistShelf(provider: MusicProvider, title: String,
                               playlists: [PlaylistSummary],
                               section: AggregateHomeSection) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title,
                                   seeAll: { openDestination(.aggregateHomeSection(section)) })
            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                               rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(Array(playlists.prefix(12).enumerated()), id: \.element.id) { index, playlist in
                    NavigationLink(value: Destination.playlist(playlist.id, provider)) {
                        CoverCardBody(
                            coverURL: playlist.coverURL?.resizedImageURL(384),
                            title: playlist.name,
                            subtitle: playlist.copywriter,
                            playCount: playlist.playCount,
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                            titleFont: Theme.Typography.homeCardTitle
                        ) {
                            playPlaylist(playlist.id, provider: provider)
                        }
                    }
                    .buttonStyle(.plain)
                    .staggeredAppearance(index: index,
                                         id: "agg-home-\(provider.rawValue)-\(playlist.id)")
                }
            }
        }
    }

    private func albumShelf(_ home: AggregateProviderHome) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            AggregateSectionHeader(provider: home.provider, title: "新碟上架",
                                   seeAll: { openDestination(.aggregateHomeSection(.albums(provider: home.provider))) })
            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                               rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(Array(home.albums.prefix(12).enumerated()), id: \.element.id) { index, album in
                    NavigationLink(value: Destination.album(album.id, home.provider)) {
                        CoverCardBody(
                            coverURL: album.picUrl?.resizedImageURL(384),
                            title: album.name,
                            subtitle: album.artistName,
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                            titleFont: Theme.Typography.homeCardTitle
                        ) {
                            playAlbum(album, provider: home.provider)
                        }
                    }
                    .buttonStyle(.plain)
                    .staggeredAppearance(index: index, id: "agg-home-album-\(album.id)")
                }
            }
        }
    }

    private func artistShelf(_ home: AggregateProviderHome) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            AggregateSectionHeader(provider: home.provider, title: "推荐歌手",
                                   seeAll: { openDestination(.aggregateHomeSection(.artists(provider: home.provider))) })
            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                               rowHeight: Theme.Layout.artistShelfHeight) {
                ForEach(home.artists) { artist in
                    ArtistCard(artist: artist, size: 160) {
                        openDestination(.artist(artist.id, home.provider))
                    }
                }
            }
        }
    }

    private func playPlaylist(_ id: Int, provider: MusicProvider) {
        Task {
            guard let (name, tracks) = await loadPlaylistTracks(id: id, provider: provider) else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: name))
        }
    }

    /// Playlist detail + tracks, fetched in the playlist's own provider
    /// scope (the base provider never moves).
    private func loadPlaylistTracks(id: Int, provider: MusicProvider) async -> (String, [Track])? {
        await MusicProviderContext.scope(provider) {
            guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return nil }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty, id >= 0 {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
            guard !tracks.isEmpty else { return nil }
            return (detail.playlist.name, tracks)
        }
    }

    private func playAlbum(_ album: AlbumSummary, provider: MusicProvider) {
        Task {
            let tracks = await MusicProviderContext.scope(provider) {
                try? await MusicAPI.album(id: album.id)
            }?.songs
            guard let tracks, !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .album(album.id),
                        context: .album(id: album.id, name: album.name))
        }
    }
}

// MARK: - Aggregate section pages

/// One platform's daily list, with the same replace affordance as the
/// daily page (long-press a recommendation to swap it).
struct AggregateDailyPage: View {
    let provider: MusicProvider

    @ObservedObject private var model = AggregateHomeModel.shared
    private let player = PlayerService.shared

    var body: some View {
        let tracks = model.home(for: provider)?.daily ?? []
        TrackListScrollView(trackIDs: tracks.map(\.id)) {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: provider.dailySongsTitle)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(provider.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("根据你的音乐口味 · 每天 6:00 更新")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button {
                        player.play(tracks: tracks, source: .daily, context: .daily)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(minWidth: 116)
                            .frame(height: 56)
                            .foregroundStyle(.white)
                            .background(Theme.accentDeep, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)
                    .opacity(tracks.isEmpty ? 0.4 : 1)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if tracks.isEmpty {
                    EmptyStateView(icon: "calendar.badge.clock", title: "暂无每日推荐")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            TrackListView(
                tracks: tracks,
                source: .daily,
                context: .daily,
                recommendationContext: .daily,
                onRecommendationReplaced: { rejected, replacement in
                    model.replaceDaily(provider: provider, rejected: rejected, with: replacement)
                },
                layout: layout
            )
            .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(provider.dailySongsTitle)
        #endif
        // Landscape Cover Flow (Phase 9, N11): this platform's daily mix.
        .phoneCoverFlow(title: provider.dailySongsTitle, tracks: tracks,
                        isLoading: model.home(for: provider)?.isLoading ?? true,
                        cover: tracks.first?.album.picUrl,
                        source: .daily, context: .daily)
    }
}

/// One platform's song shelf as a full list.
struct AggregateSongsPage: View {
    let section: AggregateHomeSection

    @ObservedObject private var model = AggregateHomeModel.shared

    private var title: String {
        guard case let .songs(_, title) = section else { return "" }
        return title
    }

    private var provider: MusicProvider {
        guard case let .songs(provider, _) = section else { return .netease }
        return provider
    }

    private var tracks: [Track] {
        guard let home = model.home(for: provider) else { return [] }
        if title == "为你推荐" { return home.suggestions }
        return home.songShelves.first { $0.title == title }?.tracks ?? []
    }

    var body: some View {
        TrackListScrollView(trackIDs: tracks.map(\.id)) {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: title)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                Text(provider.name)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                if tracks.isEmpty {
                    EmptyStateView(icon: "music.note", title: "暂无歌曲")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            TrackListView(tracks: tracks, source: .none, layout: layout)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(title)
        #endif
        // Landscape Cover Flow (Phase 9, N11): this shelf's songs.
        .phoneCoverFlow(title: title, tracks: tracks,
                        isLoading: model.home(for: provider)?.isLoading ?? true,
                        cover: tracks.first?.album.picUrl,
                        source: .none, context: nil)
    }
}

/// One platform's playlist shelf as a full grid.
struct AggregatePlaylistsPage: View {
    let section: AggregateHomeSection

    @ObservedObject private var model = AggregateHomeModel.shared
    @EnvironmentObject private var player: PlayerService

    private var title: String {
        guard case let .playlists(_, title) = section else { return "" }
        return title
    }

    private var provider: MusicProvider {
        guard case let .playlists(provider, _) = section else { return .netease }
        return provider
    }

    private var playlists: [PlaylistSummary] {
        model.home(for: provider)?.playlistShelves.first { $0.title == title }?.playlists ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: title)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                Text(provider.name)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                if playlists.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, 56)
                } else {
                    CardGrid(minWidth: 200) {
                        ForEach(Array(playlists.enumerated()), id: \.element.id) { index, playlist in
                            NavigationLink(value: Destination.playlist(playlist.id, provider)) {
                                CoverCardBody(
                                    coverURL: playlist.coverURL?.resizedImageURL(384),
                                    title: playlist.name,
                                    playCount: playlist.playCount,
                                    size: 200,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                    titleFont: Theme.Typography.homeCardTitle
                                ) {
                                    playPlaylist(playlist.id)
                                }
                            }
                            .buttonStyle(.plain)
                            .staggeredAppearance(index: index,
                                                 id: "agg-home-list-\(playlist.id)")
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(title)
        #endif
    }

    private func playPlaylist(_ id: Int) {
        Task {
            let tracks: (String, [Track])? = await MusicProviderContext.scope(provider) {
                guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return nil }
                var tracks = detail.playlist.tracks
                if tracks.isEmpty, id >= 0 {
                    let ids = detail.playlist.trackIds.map(\.id)
                    tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
                }
                guard !tracks.isEmpty else { return nil }
                return (detail.playlist.name, tracks)
            }
            guard let (name, tracks) = tracks else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: name))
        }
    }
}

/// One platform's new albums as a full grid.
struct AggregateAlbumsPage: View {
    let provider: MusicProvider

    @ObservedObject private var model = AggregateHomeModel.shared
    @EnvironmentObject private var player: PlayerService

    private var albums: [AlbumSummary] {
        model.home(for: provider)?.albums ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: "新碟上架")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                Text(provider.name)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                if albums.isEmpty {
                    EmptyStateView(icon: "music.note", title: "暂无新碟")
                        .padding(.vertical, 56)
                } else {
                    CardGrid(minWidth: 200) {
                        ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                            NavigationLink(value: Destination.album(album.id, provider)) {
                                CoverCardBody(
                                    coverURL: album.picUrl?.resizedImageURL(384),
                                    title: album.name,
                                    subtitle: album.artistName,
                                    size: 200,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                    titleFont: Theme.Typography.homeCardTitle
                                ) {
                                    playAlbum(album)
                                }
                            }
                            .buttonStyle(.plain)
                            .staggeredAppearance(index: index, id: "agg-home-album-\(album.id)")
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle("新碟上架")
        #endif
    }

    private func playAlbum(_ album: AlbumSummary) {
        Task {
            let tracks = await MusicProviderContext.scope(provider) {
                try? await MusicAPI.album(id: album.id)
            }?.songs
            guard let tracks, !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .album(album.id),
                        context: .album(id: album.id, name: album.name))
        }
    }
}

/// One platform's top artists as a full grid.
struct AggregateArtistsPage: View {
    let provider: MusicProvider

    @ObservedObject private var model = AggregateHomeModel.shared
    @Environment(\.openDestination) private var openDestination

    private var artists: [ArtistSummary] {
        model.home(for: provider)?.artists ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                PageTitleHeader(title: "推荐歌手")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                Text(provider.name)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                if artists.isEmpty {
                    EmptyStateView(icon: "person.crop.circle", title: "暂无歌手")
                        .padding(.vertical, 56)
                } else {
                    CardGrid(minWidth: 160) {
                        ForEach(artists) { artist in
                            ArtistCard(artist: artist, size: 160) {
                                openDestination(.artist(artist.id, provider))
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle("推荐歌手")
        #endif
    }
}
