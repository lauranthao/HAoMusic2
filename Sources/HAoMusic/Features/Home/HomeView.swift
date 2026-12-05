import SwiftUI

/// Whether the tab hosting HomeView is currently selected. Set by
/// IOSMainWindow's pre-iOS 26 tab interface (where every tab stays in the
/// hierarchy and opacity alone hides it); the default is true, so the
/// iOS 26 TabView — which only mounts the selected tab — and macOS are
/// unaffected. HomeView uses it to skip the 最近播放 network refresh
/// while the page is hidden behind another tab.
struct HomeTabSelectedEnvironmentKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isSelectedTab: Bool {
        get { self[HomeTabSelectedEnvironmentKey.self] }
        set { self[HomeTabSelectedEnvironmentKey.self] = newValue }
    }
}

/// Measured width of the 新碟上架 shelf, reported by its background
/// GeometryReader so the two-row height can be sized from the fitted card
/// size (see HomeView.loadedBody).
private struct NewAlbumsWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Measured width of a song-pair shelf （地区热门 / 喜欢的歌手推荐）,
/// reported the same way so each two-song column can size itself.
private struct SongShelfWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.isSelectedTab) private var isSelectedTab
    @Environment(\.openDestination) private var openDestination
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @StateObject private var model = HomeViewModel.shared
    @StateObject private var discovery = HomeDiscoveryModel.shared
    /// The aggregate-mode switches (Phase 6): the home shows the
    /// aggregate page when isAggregateHome is on and more than one
    /// platform is signed in.
    @ObservedObject private var mode = AggregateMode.shared
    /// The recents source the shelf follows (local by default); the
    /// section gate below reads it, so the shelf appears while signed
    /// out and on QQ in local mode.
    @ObservedObject private var recentsSource = RecentsSource.shared
    @State private var showingLogin = false
    /// Scroll position for the root ScrollView (pop-back jump): the
    /// `.scrollPosition` anchor (build 6) did not hold on device, so the
    /// page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper. The probe sits on `loadedBody`'s stack (the
    /// content that carries the detail-pushing cards); the loading
    /// skeleton has no detail links, so it needs none. Songs are not
    /// anchored: tapping a song plays it, it never pushes a detail.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()
    /// Measured width of the 新碟上架 shelf, for sizing its two rows from
    /// the fitted card size (see loadedBody). Falls back to the screen
    /// width until the first measurement lands.
    @State private var newAlbumsWidth: CGFloat = 0
    /// Measured width of the song-column shelves, for sizing each song
    /// column (see songColumnShelf). Same fallback.
    @State private var songShelfWidth: CGFloat = 0

    /// Cover rows use the shared `Theme.Layout.coverShelfHeight`
    /// (218pt iOS / 226pt macOS) directly — the old local copy duplicated
    /// the token. Artist rows keep a local height on iOS (190pt: 160pt
    /// artwork + 10pt gap + one name line); the token's 160pt fits only
    /// the 128pt cells Search / artist detail use. Section spacing comes
    /// from the shared `Theme.Layout.sectionSpacing` (28pt iOS / 34pt macOS).
    #if os(iOS)
    private static let homeArtistShelfHeight: CGFloat = 190
    #else
    private static let homeArtistShelfHeight: CGFloat = Theme.Layout.artistShelfHeight
    #endif
    var body: some View {
        if account.provider == .qishui {
            QishuiHomeView()
                .id(account.offlineScope)
        } else if mode.isAggregateHome, mode.providers.count > 1 {
            // Aggregate home (Phase 6, N3): the featured row plus every
            // enabled platform's sections. The per-platform home below
            // stays the default; this branch is opt-in via the switch.
            AggregateHomeView()
        } else {
            ScrollView {
                switch model.state {
                case .idle, .loading:
                    loadingBody
                case .error(let message):
                    // 榜单挂了不等于首页没内容：该平台自己的发现栏
                    //（或每日）已加载出来时直接显示，不要整页只剩
                    // 报错（榜单只是首页的一部分）。什么都没
                    // 加载出来时才保留整页报错和重试。
                    if !discovery.contents.isEmpty || !model.dailySongs.isEmpty || discovery.isLoading {
                        loadedBody
                    } else {
                        ErrorStateView(message: message) {
                            Task {
                                await model.reload(loggedIn: account.isLoggedIn)
                                if account.provider != .netease {
                                    await discovery.load(loggedIn: account.isLoggedIn, force: true)
                                }
                            }
                        }
                        .frame(minHeight: 400)
                    }
                case .loaded:
                    loadedBody
                }
            }
            // No system title on iOS: the 34pt greeting below is the page
            // title, and it sits on the 24pt content edge — the system
            // large title's frame starts at the nav bar's 16pt margin,
            // which put its ink ~4pt left of the content (measured
            // 21.3pt vs 24pt, 2026-12-01). macOS keeps the title: the
            // desktop band reads it from the window title.
            #if os(macOS)
            .navigationTitle("推荐")
            #endif
            .task(id: "\(account.sessionRevision)-\(account.isLoggedIn)") {
                await model.load(loggedIn: account.isLoggedIn)
                if account.provider != .netease {
                    await discovery.load(loggedIn: account.isLoggedIn)
                }
                await model.loadRecents()
            }
            // A play or a cut updates 最近播放 in place, the same as
            // RecentsView (LibraryPages.swift): the new track goes to the
            // head of the shelf from local data at once, and the network
            // refresh only runs while this tab is selected and at most
            // once every 60 seconds (HomeViewModel.loadRecents) — an
            // auto-advance no longer costs one round-trip per song.
            .onReceive(player.$currentTrack) { track in
                if let track { model.notePlayed(track: track) }
                guard isSelectedTab else { return }
                Task { await model.loadRecents() }
            }
            .onChange(of: isSelectedTab) { selected in
                // Returning to the tab refreshes the shelf if the 60-second
                // throttle has expired; the local rows stay on screen
                // meanwhile, so this never flashes.
                guard selected else { return }
                Task { await model.loadRecents() }
            }
            .sheet(isPresented: $showingLogin) {
                UnifiedLoginSheet(initialProvider: account.provider)
            }
        }
    }

    private var loadingBody: some View {
        // Same insets as loadedBody (top pageTopPadding, bottom
        // contentInset − 8) so the page does not jump when content lands.
        // Skeleton mirrors the loaded page: greeting header, the
        // feature-card row plus one shelf per loaded section (recommend
        // / radar / toplists / recents / new albums / artists).
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            // Greeting placeholder: avatar circle + two text lines, the
            // same shape as HomeGreetingHeader.
            HStack(spacing: Theme.Spacing.component) {
                SkeletonView(cornerRadius: Theme.Radius.large)
                    .frame(width: Theme.Layout.avatarSize, height: Theme.Layout.avatarSize)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    // Bar heights match the real line heights (34pt
                    // pageTitle ≈ 41, 17pt body ≈ 22) so the page does
                    // not jump when the greeting lands.
                    SkeletonView(cornerRadius: Theme.Radius.badge)
                        .frame(width: 120, height: 41)
                    SkeletonView(cornerRadius: Theme.Radius.badge)
                        .frame(width: 100, height: 22)
                }
            }
            // Same switch as the loaded page, so the mode stays
            // reachable while the home is still loading.
            if mode.providers.count > 1 {
                AggregateModePicker(label: "首页", isAggregate: $mode.isAggregateHome)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.component) {
                    ForEach(0..<3, id: \.self) { _ in
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: 280, height: 160)
                    }
                }
            }
            // Title bar matches the real 22pt section-title line (≈ 28),
            // so the shelf does not jump when its content lands.
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
            SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
        }
        .padding(.top, Theme.Layout.pageTopPadding)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.bottom, Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var loadedBody: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            let isNetease = account.provider == .netease
            greetingHeader

            // Aggregate-mode switch (Phase 6): under the greeting, in
            // flow like the library's switch — reachable in both modes.
            if mode.providers.count > 1 {
                AggregateModePicker(label: "首页", isAggregate: $mode.isAggregateHome)
            }

            // NetEase keeps its own columns (雷达 / 地区热门 / 新碟 / 歌手 /
            // 每日推荐 / 私人漫游 / 心动模式). Other platforms only show
            // what they have; nothing NetEase-only is transplanted.
            if isNetease, account.isLoggedIn {
                // No top padding of its own: the greeting above already
                // separates it by sectionSpacing.
                featureCards
            }

            if isNetease, !model.recommendPlaylists.isEmpty {
                Shelf(title: "推荐歌单", largeTitle: true, rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(Array(model.recommendPlaylists.prefix(12).enumerated()), id: \.element.id) { index, playlist in
                        playlistCard(playlist)
                            .staggeredAppearance(index: index, id: "home-rec-\(playlist.id)")
                    }
                }
            }

            if isNetease, !model.radarPlaylists.isEmpty {
                Shelf(title: "雷达歌单", largeTitle: true, rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(model.radarPlaylists) { radar in
                        NavigationLink(value: Destination.radarPlaylist(radar.id)) {
                            CoverCardBody(
                                coverURL: radar.coverURL?.resizedImageURL(384),
                                title: radar.title,
                                subtitle: radar.subtitle,
                                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                titleFont: Theme.Typography.homeCardTitle
                            ) {
                                playPlaylist(radar.id)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !model.toplists.isEmpty {
                HomeToplistsSection(model: model)
            }

            recentsSection

            if isNetease {
                if !model.trendingSongs.isEmpty {
                    trendingSection
                }

                regionalSection

                if !account.likedArtists.isEmpty {
                    likedArtistSection
                }
            } else {
                if account.isLoggedIn, !model.dailySongs.isEmpty {
                    dailySection
                }

                HomeDiscoverySections(model: discovery, provider: account.provider, isLoggedIn: account.isLoggedIn,
                                      onLogin: { showingLogin = true },
                                      playPlaylist: { playPlaylist($0) })
            }

            if isNetease, !model.newAlbums.isEmpty {
                // Two rows like the new-albums shelf: each column stacks
                // two album cards, and the columns scroll horizontally. Same
                // cards, same data, same tap. The rows are sized from the
                // fitted card size, not from coverShelfHeight (which assumes
                // 160pt cards): on a phone the cards are ~106pt, so the old
                // height left ~110pt of blank space under the shelf
                // (chen 2026-11-27). W1 floors the card at 160pt, so the
                // shelf reads at the same size as 推荐歌单 / 雷达歌单;
                // the text height is the home 20pt-title height. The width
                // is measured in the background so the section sizes
                // itself — no GeometryReader child to pin a height for.
                let width = newAlbumsWidth > 0 ? newAlbumsWidth : Platform.screenWidth
                let size = max(160, Theme.Layout.fittedShelfCardSize(availableWidth: width, leadingInset: Theme.Layout.contentInset))
                let twoRowHeight = (size + Theme.Layout.coverCardTextHeight) * 2 + Theme.Spacing.component
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "新碟上架", largeTitle: true)
                        .padding(.horizontal, Theme.Layout.contentInset)
                    SectionShelfScroll(rowHeight: twoRowHeight) {
                        ForEach(0..<(model.newAlbums.count + 1) / 2, id: \.self) { column in
                            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                                albumCard(model.newAlbums[column * 2], size: size)
                                if column * 2 + 1 < model.newAlbums.count {
                                    albumCard(model.newAlbums[column * 2 + 1], size: size)
                                }
                            }
                        }
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: NewAlbumsWidthKey.self, value: proxy.size.width)
                        }
                    )
                }
                .onPreferenceChange(NewAlbumsWidthKey.self) { newAlbumsWidth = $0 }
            }

            if isNetease, !model.topArtists.isEmpty {
                Shelf(title: "推荐歌手", largeTitle: true, rowHeight: Self.homeArtistShelfHeight) {
                    ForEach(model.topArtists) { artist in
                        ArtistCard(artist: artist, size: 160) {
                            openDestination(.artist(artist.id, nil))
                        }
                    }
                }
            }

            PlayerClearanceSpacer()
        }
        .padding(.top, Theme.Layout.pageTopPadding)
        .padding(.bottom, Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .scrollOffsetKeeping(keeper: offsetKeeper)
    }

    /// Time-of-day greeting + profile entry. Signed out it shows only
    /// the greeting with a default avatar, and a tap opens the login
    /// sheet. Signed in it opens the Settings sheet through the same
    /// `presentSettingsSheet` environment value the 我的 profile card
    /// uses — no new navigation, no new Destination.
    private var greetingHeader: some View {
        HomeGreetingHeader(
            greeting: HomeGreeting.text(),
            avatarURL: account.profile?.avatarUrl.flatMap { URL(string: $0) },
            onPersonalTap: {
                if account.isLoggedIn {
                    presentSettingsSheet()
                } else {
                    showingLogin = true
                }
            }
        )
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// 最近播放, on the same rules as IOSMainWindow / RecentsView:
    /// hidden when signed out or on QQ (no endpoint), an error row with
    /// retry on failure, and hidden entirely when the load succeeds
    /// empty. Loaded, it is Apple Music "Recently Played": a horizontal
    /// row of square cards, not song-row columns; the header's see-all
    /// still opens the full list.
    private var recentsSection: some View {
        Group {
            if showsRecentsSection {
                if model.recentsLoading && model.recentPlays.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        SectionHeader(title: "最近播放", action: { openDestination(.recents) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                        SongRowsSkeleton()
                    }
                } else if model.recentsFailed && model.recentPlays.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        SectionHeader(title: "最近播放", action: { openDestination(.recents) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                        ShelfErrorRow(message: model.recentsErrorMessage ?? String(localized: "网络连接失败")) {
                            Task { await model.loadRecents(force: true) }
                        }
                    }
                } else if !model.recentPlays.isEmpty {
                    RecentPlaysShelf(tracks: model.recentPlays.map(\.song),
                                     seeAll: { openDestination(.recents) }) { track in
                        player.play(tracks: model.recentPlays.map(\.song), source: .none,
                                    startAt: track, context: .recents)
                    }
                }
            }
        }
    }

    /// Local mode needs no login and no endpoint, so the shelf shows
    /// whenever it has rows (signed out and on QQ included); cloud
    /// mode keeps the old gate (signed in, not QQ, and loading /
    /// failed / non-empty).
    private var showsRecentsSection: Bool {
        if recentsSource.effectiveKind(for: account.provider) == .local {
            return model.recentsLoading || !model.recentPlays.isEmpty
        }
        return account.isLoggedIn && account.provider != .qq
            && (model.recentsLoading || model.recentsFailed || !model.recentPlays.isEmpty)
    }

    /// Logged-in daily picks on QQ （每日 30 首） / KuGou / Bodian （每日推荐）.
    private var dailySection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: account.provider == .qq ? "每日 30 首" : "每日推荐", largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            songColumnShelf(tracks: Array(model.dailySongs.prefix(30)), rowsPerColumn: 3)
        }
    }

    // MARK: - Feature cards

    private var featureCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.component) {
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
                if account.isLoggedIn {
                    NavigationLink(value: Destination.daily) {
                        FeatureCard(
                            title: "每日推荐",
                            icon: "calendar",
                            coverURL: model.dailyFirstCover?.resizedImageURL(512),
                            showsDate: true
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        player.startFM()
                    } label: {
                        FeatureCard(
                            title: "私人漫游",
                            icon: "wave.3.right.circle.fill"
                        )
                    }
                    .buttonStyle(.interactiveCard)

                    Button {
                        startHeartbeatMode()
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            icon: "heart.circle.fill"
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
            }
            .padding(.vertical, Theme.Layout.shelfVerticalBreathing)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }

    private func startHeartbeatMode() {
        guard let likedList = account.likedSongsPlaylist else { return }
        Task {
            guard let seed = account.likedTrackIDs.randomElement() else {
                ToastCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"))
                return
            }
            do {
                let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(likedList.id),
                            context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Cards

    private func playlistCard(_ playlist: PlaylistSummary) -> some View {
        NavigationLink(value: Destination.playlist(playlist.id, nil)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                titleFont: Theme.Typography.homeCardTitle
            ) {
                playPlaylist(playlist.id)
            }
        }
        .buttonStyle(.plain)
    }

    private func albumCard(_ album: AlbumSummary, size: CGFloat) -> some View {
        NavigationLink(value: Destination.album(album.id, nil)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                size: size,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                titleFont: Theme.Typography.homeCardTitle
            ) {
                Task {
                    if let detail = try? await MusicAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 地区热门 / 喜欢的歌手推荐 / 近期热播

    /// Songs per column, columns scrolling horizontally — the same shape
    /// as 新碟上架 (two album cards per column). Each column is one
    /// TrackListView, so rows keep their play, download and menu behaviour.
    /// A column is most of the content width with the next one peeking in,
    /// so the shelf reads as swipeable. Song shelves stack 3 rows
    /// per column; the regional and liked-artist shelves keep 2.
    private func songColumnShelf(tracks: [Track], rowsPerColumn: Int = 2) -> some View {
        let columns = stride(from: 0, to: tracks.count, by: rowsPerColumn)
            .map { Array(tracks[$0..<min($0 + rowsPerColumn, tracks.count)]) }
        let width = songShelfWidth > 0 ? songShelfWidth : Platform.screenWidth
        let columnWidth = max(240, (width - Theme.Layout.contentInset * 2) * 0.86)
        return SectionShelfScroll(edgeInset: Theme.Layout.trackListInset) {
            ForEach(columns.indices, id: \.self) { index in
                TrackListView(tracks: columns[index], style: .compact, source: .none)
                    .frame(width: columnWidth)
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: SongShelfWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(SongShelfWidthKey.self) { songShelfWidth = $0 }
    }

    /// 近期热播 (trending slot): three songs per column, swiping
    /// horizontally like the other song shelves. The header opens the full list.
    private var trendingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "近期热播", action: { openDestination(.trending(model.trendingSongs)) }, largeTitle: true)
            .padding(.horizontal, Theme.Layout.contentInset)
            songColumnShelf(tracks: Array(model.trendingSongs.prefix(30)), rowsPerColumn: 3)
        }
    }

    private var regionalSection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "地区热门", largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.small) {
                    Spacer().frame(width: Theme.Layout.contentInset - 8)
                    ForEach(HomeViewModel.RegionalArea.allCases) { area in
                        Button {
                            model.regionalArea = area
                        } label: {
                            Text(area.title)
                        }
                        .buttonStyle(.largeChip(isSelected: model.regionalArea == area))
                    }
                    Spacer().frame(width: Theme.Layout.contentInset - 8)
                }
                // Same 8pt vertical breathing as the Explore / Search
                // chips rows, so the row is the same height everywhere.
                .padding(.vertical, Theme.Spacing.small)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
            if model.regionalLoading && model.regionalSongs.isEmpty {
                SongRowsSkeleton()
            } else if model.regionalFailed && model.regionalSongs.isEmpty {
                ShelfErrorRow(message: String(localized: "网络连接失败")) {
                    Task { await model.loadRegional(area: model.regionalArea) }
                }
            } else if !model.regionalSongs.isEmpty {
                songColumnShelf(tracks: Array(model.regionalSongs.prefix(10)))
            }
        }
        .task(id: "\(model.refreshNonce)-\(model.regionalArea.rawValue)") {
            await model.loadRegional(area: model.regionalArea)
        }
    }

    private var likedArtistSection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "喜欢的歌手推荐", largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            if model.likedArtistLoading && model.likedArtistSongs.isEmpty {
                SongRowsSkeleton()
            } else if model.likedArtistFailed && model.likedArtistSongs.isEmpty {
                ShelfErrorRow(message: String(localized: "网络连接失败")) {
                    Task { await model.loadLikedArtistSongs(artists: account.likedArtists, excluding: account.likedTrackIDs) }
                }
            } else if !model.likedArtistSongs.isEmpty {
                songColumnShelf(tracks: Array(model.likedArtistSongs.prefix(10)))
            }
        }
        .task(id: "\(model.refreshNonce)-\(account.likedArtists.map(\.id))") {
            await model.loadLikedArtistSongs(artists: account.likedArtists, excluding: account.likedTrackIDs)
        }
    }

    private func playPlaylist(_ id: Int) {
        Task {
            let detail: MusicAPI.PlaylistDetailResponse?
            if id < 0 {
                // Platform playlist: detail already carries every track.
                detail = try? await PlatformMusicAPI.shared.playlistDetail(id: id)
            } else {
                detail = try? await MusicAPI.playlistDetail(id: id)
            }
            guard let detail else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty, id >= 0 {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}
