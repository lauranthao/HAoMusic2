import SwiftUI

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

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()
    /// Qishui charts load through the same model on QishuiHomeView.
    static let qishui = HomeViewModel()

    enum State {
        case idle, loading, loaded
        case error(String)
    }

    /// The personalized radar family — global playlist IDs whose content is
    /// generated per logged-in account (same list YesPlayMusic special-cases).
    static let radarPlaylistIDs = [
        3_136_952_023, // 私人雷达
        2_829_883_282, // 华语私人雷达
        2_829_816_518, // 欧美私人雷达
        2_829_896_389, // 日系私人雷达
    ]

    struct RadarPlaylist: Identifiable, Hashable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    @Published var state: State = .idle
    @Published var recommendPlaylists: [PlaylistSummary] = []
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var trendingSongs: [Track] = []
    @Published var toplistTracks: [Int: [Track]] = [:]
    @Published var toplistPreviousRanks: [Int: [Int: Int]] = [:]
    @Published var toplistGrowthRatios: [Int: [Int: Double]] = [:]
    @Published var failedToplistIDs: Set<Int> = []
    private var toplistRequests: [Int: UUID] = [:]
    private var toplistFetchedAt: [Int: Date] = [:]
    /// The account this page was loaded for. A change clears every shelf
    /// before the new account's content loads, so stale lists can never
    /// survive a platform or account switch.
    private var authentication: String?
    /// When the current page finished loading. Same-account loads within
    /// 30 minutes reuse the page; only daily picks refresh.
    private var loadedAt: Date?
    /// The account dailySongs belongs to, so a different account on the
    /// same platform still gets its own daily picks.
    private var dailyAccount: String?
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []
    @Published var dailyFirstCover: String?
    /// Logged-in daily picks on QQ / KuGou / Bodian (NetEase keeps its own
    /// 每日推荐 card). QQ calls it 每日 30 首, the others 每日推荐.
    @Published var dailySongs: [Track] = []

    /// 最近播放 for the home shelf. Same rules as
    /// IOSMainWindow.loadRecents / RecentsView: hidden when signed out
    /// or on QQ (no recent-plays endpoint); a failed load surfaces the
    /// retry only when there are no rows on screen.
    @Published var recentPlays: [RecentPlay] = []
    @Published var recentsLoading = false
    @Published var recentsFailed = false
    /// The last recents failure, for the retry row; nil unless the latest
    /// load failed with nothing on screen.
    @Published var recentsErrorMessage: String?

    /// Home order: 飙升榜, 热歌榜, 新歌榜 first, the rest in API order.
    static let homeToplistLeadingIDs = [19_723_756, 3_778_678, 3_779_629]

    static func orderedToplists(_ charts: [ToplistItem]) -> [ToplistItem] {
        let leading = homeToplistLeadingIDs.compactMap { id in charts.first { $0.id == id } }
        let rest = charts.filter { !homeToplistLeadingIDs.contains($0.id) }
        return leading + rest
    }

    /// 地区热门: 全部 / 华语 / 欧美 / 日韩. 日韩 merges the Japanese (8) and
    /// Korean (16) lists, since the endpoint has no combined area.
    enum RegionalArea: Int, CaseIterable, Identifiable {
        case all = 0
        case chinese = 7
        case western = 96
        case japanKorea = -1

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .all: return String(localized: "全部")
            case .chinese: return String(localized: "华语")
            case .western: return String(localized: "欧美")
            case .japanKorea: return String(localized: "日韩")
            }
        }
    }

    @Published var regionalArea: RegionalArea = .all
    @Published var regionalSongs: [Track] = []
    @Published var regionalLoading = false
    @Published var regionalFailed = false
    private var regionalCache: [RegionalArea: [Track]] = [:]

    /// 喜欢的歌手推荐: songs similar to the top songs of the user's liked
    /// artists. Cached per liked-artist set; a refresh re-seeds it.
    @Published var likedArtistSongs: [Track] = []
    @Published var likedArtistLoading = false
    @Published var likedArtistFailed = false
    @Published var refreshNonce = 0
    private var likedArtistKey: String?
    private var previousArtistSeeds: Set<Int> = []

    /// Round-robin merge of per-source song lists, deduped, capped: every
    /// source stays represented instead of the fastest one filling the list.
    static func interleaveSongs(_ groups: [[Track]], excluding excluded: Set<Int> = [], limit: Int = 100) -> [Track] {
        var seen = excluded
        var result: [Track] = []
        let maxCount = groups.map(\.count).max() ?? 0
        for index in 0..<maxCount {
            for group in groups where group.indices.contains(index) {
                let track = group[index]
                if seen.insert(track.id).inserted { result.append(track) }
                if result.count == limit { return result }
            }
        }
        return result
    }

    /// Up to `limit` seeds, preferring ones the previous batch did not use.
    static func pickSeeds(from candidates: [Int], avoiding previous: Set<Int>, limit: Int = 3) -> [Int] {
        var seen = Set<Int>()
        let unique = candidates.filter { seen.insert($0).inserted }
        return Array((unique.filter { !previous.contains($0) } + unique.filter { previous.contains($0) }).prefix(limit))
    }

    func loadRegional(area: RegionalArea) async {
        if let cached = regionalCache[area] {
            regionalSongs = cached
            regionalFailed = false
            return
        }
        regionalLoading = true
        regionalFailed = false
        defer { regionalLoading = false }
        let songs: [Track]
        do {
            switch area {
            case .japanKorea:
                async let japanese = try? MusicAPI.homeTopSongs(areaID: 8)
                async let korean = try? MusicAPI.homeTopSongs(areaID: 16)
                let (jp, kr) = await (japanese, korean)
                songs = Self.interleaveSongs([jp ?? [], kr ?? []], limit: 100)
            default:
                songs = try await MusicAPI.homeTopSongs(areaID: area.rawValue)
            }
        } catch {
            regionalFailed = true
            return
        }
        // homeTopSongs always returns songs when it works; an empty answer
        // is a failed load, not a legitimate empty shelf.
        guard !songs.isEmpty else {
            regionalFailed = true
            return
        }
        regionalCache[area] = songs
        regionalFailed = false
        if regionalArea == area { regionalSongs = songs }
    }

    func loadLikedArtistSongs(artists: [ArtistSummary], excluding likedIDs: Set<Int>) async {
        let ids = artists.map(\.id).sorted()
        guard !ids.isEmpty else {
            likedArtistSongs = []
            likedArtistKey = nil
            return
        }
        let key = ids.map(String.init).joined(separator: ",")
        guard likedArtistKey != key else { return }
        likedArtistLoading = true
        likedArtistFailed = false
        defer { likedArtistLoading = false }
        let seeds = Self.pickSeeds(from: ids.shuffled(), avoiding: previousArtistSeeds)
        let groups = await withTaskGroup(of: [Track]?.self) { group in
            for id in seeds {
                group.addTask {
                    guard let top = try? await MusicAPI.artist(id: id).hotSongs.first else { return nil }
                    return try? await MusicAPI.similarSongs(id: top.id, limit: 12)
                }
            }
            var collected: [[Track]] = []
            for await songs in group { if let songs { collected.append(songs) } }
            return collected
        }
        guard !groups.isEmpty else {
            // Every seed fetch failed; an empty answer here is a failed
            // load, not a legitimate empty shelf.
            likedArtistFailed = true
            return
        }
        previousArtistSeeds = Set(seeds)
        likedArtistKey = key
        likedArtistSongs = Self.interleaveSongs(groups, excluding: likedIDs, limit: 36)
        likedArtistFailed = false
    }

    func load(loggedIn: Bool, force: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            recommendPlaylists = []
            radarPlaylists = []
            toplists = []
            trendingSongs = []
            newAlbums = []
            topArtists = []
            dailyFirstCover = nil
            dailySongs = []
            dailyAccount = nil
            toplistTracks = [:]
            toplistPreviousRanks = [:]
            toplistGrowthRatios = [:]
            failedToplistIDs = []
            toplistRequests = [:]
            toplistFetchedAt = [:]
            regionalCache = [:]
            regionalSongs = []
            regionalArea = .all
            likedArtistKey = nil
            likedArtistSongs = []
            regionalFailed = false
            likedArtistFailed = false
            recentPlays = []
            recentsLoading = false
            recentsFailed = false
            recentsErrorMessage = nil
            loadedAt = nil
            state = .idle
        } else if !force, case .loaded = state, let loadedAt, Date().timeIntervalSince(loadedAt) < 1800 {
            // Same account, fresh page: charts stay, but a fresh login may
            // have unlocked daily picks the guest load skipped.
            for chart in toplists.prefix(3) { await loadToplistTracks(id: chart.id) }
            if loggedIn, MusicProviderContext.shared.current != .netease {
                let key = AccountStore.shared.offlineScope
                if dailySongs.isEmpty || dailyAccount != key {
                    dailyAccount = key
                    dailySongs = (try? await PlatformMusicAPI.shared.dailySongs()) ?? []
                }
            } else if loggedIn, MusicProviderContext.shared.current == .netease, dailyFirstCover == nil {
                if let daily = try? await MusicAPI.dailyRecommendSongs() {
                    dailyFirstCover = daily.first?.album.picUrl
                }
            }
            return
        }
        if toplists.isEmpty && newAlbums.isEmpty { state = .loading }

        // Non-NetEase platforms only get charts here; their shelves come
        // from HomeDiscoveryModel, and new albums / artists / radar /
        // regional / liked-artist shelves are NetEase-only by design.
        if MusicProviderContext.shared.current != .netease {
            async let chartsTask = try? MusicAPI.toplists()
            async let dailyTask: [Track]? = loggedIn ? try? PlatformMusicAPI.shared.dailySongs() : nil
            let charts = await chartsTask
            let daily = await dailyTask
            guard binding == MusicProviderContext.shared.authenticationKey, !Task.isCancelled else { return }
            if let charts { toplists = charts }
            if let daily {
                dailySongs = daily
                dailyAccount = AccountStore.shared.offlineScope
            }
            loadedAt = Date()
            state = toplists.isEmpty ? .error(String(localized: "网络连接失败")) : .loaded
            return
        }

        async let playlistsTask = fetchRecommendPlaylists(loggedIn: loggedIn)
        async let toplistsTask = try? MusicAPI.toplists()
        async let trendingTask = loadTrendingSongs()
        async let albumsTask = try? MusicAPI.newAlbums(limit: 20)
        async let artistsTask = try? MusicAPI.topArtists()

        let playlists = await playlistsTask
        let charts = await toplistsTask
        let trending = await trendingTask
        let albums = await albumsTask
        let artists = await artistsTask
        guard binding == MusicProviderContext.shared.authenticationKey, !Task.isCancelled else { return }
        recommendPlaylists = playlists
        if let charts {
            toplists = Self.orderedToplists(charts.filter {
                [19_723_756, 3_779_629, 2_884_035, 3_778_678, 60198].contains($0.id)
            })
        }
        trendingSongs = trending
        if let albums { newAlbums = albums }
        if let artists { topArtists = Array(artists.shuffled().prefix(6)) }

        if loggedIn {
            if let daily = try? await MusicAPI.dailyRecommendSongs() {
                guard binding == MusicProviderContext.shared.authenticationKey, !Task.isCancelled else { return }
                dailyFirstCover = daily.first?.album.picUrl
            }
            await loadRadarPlaylists()
            guard binding == MusicProviderContext.shared.authenticationKey, !Task.isCancelled else { return }
        }

        loadedAt = Date()
        state = playlists.isEmpty && newAlbums.isEmpty ? .error(String(localized: "网络连接失败")) : .loaded
    }

    func reload(loggedIn: Bool) async {
        state = .idle
        regionalCache = [:]
        regionalSongs = []
        regionalArea = .all
        trendingSongs = []
        dailySongs = []
        toplistTracks = [:]
        toplistPreviousRanks = [:]
        toplistGrowthRatios = [:]
        failedToplistIDs = []
        toplistFetchedAt = [:]
        likedArtistKey = nil
        likedArtistSongs = []
        regionalFailed = false
        likedArtistFailed = false
        recentPlays = []
        recentsFailed = false
        recentsErrorMessage = nil
        refreshNonce &+= 1
        await load(loggedIn: loggedIn, force: true)
    }

    /// 近期热播: the homepage-blocks trending slot first; when the homepage
    /// carries no trending block, the fallback is the area-0 new-songs list.
    private func loadTrendingSongs() async -> [Track] {
        if let songs = try? await MusicAPI.homeDiscoveryTrending(), !songs.isEmpty {
            return songs
        }
        return (try? await MusicAPI.homeTopSongs(areaID: 0)) ?? []
    }

    /// Cache previews and request additional charts only as they become visible.
    func loadToplistTracks(id: Int, force: Bool = false, now: Date = Date()) async {
        if !force {
            guard toplistRequests[id] == nil else { return }
            if let fetchedAt = toplistFetchedAt[id], now.timeIntervalSince(fetchedAt) >= 0,
               now.timeIntervalSince(fetchedAt) < 1800 { return }
        }
        let request = UUID()
        let binding = MusicProviderContext.shared.authenticationKey
        toplistRequests[id] = request
        defer { if toplistRequests[id] == request { toplistRequests[id] = nil } }
        do {
            // The entry point routes by platform; a preview fetched for the
            // old platform is dropped below instead of landing on the new one.
            let tracks = try await MusicAPI.toplistPreviewTracks(id: id)
            try Task.checkCancellation()
            guard toplistRequests[id] == request, binding == MusicProviderContext.shared.authenticationKey else { return }
            toplistGrowthRatios[id] = tracks.growthRatios
            toplistPreviousRanks[id] = tracks.previousRanks
            toplistTracks[id] = tracks.tracks
            toplistFetchedAt[id] = now
            failedToplistIDs.remove(id)
        } catch {
            if !Task.isCancelled, toplistRequests[id] == request,
               binding == MusicProviderContext.shared.authenticationKey { failedToplistIDs.insert(id) }
        }
    }

    func retryToplistTracks(id: Int) async {
        failedToplistIDs.remove(id)
        await loadToplistTracks(id: id, force: true)
    }

    /// 最近播放 for the home shelf, first 12. Data comes from
    /// `MusicAPI.recentSongs()`, which already dispatches per platform —
    /// no request is written here. Signed out or QQ clears the shelf
    /// instead of showing an empty one (same as IOSMainWindow /
    /// RecentsView). A failed refresh keeps rows already on screen; the
    /// error state only shows when there is nothing to show.
    func loadRecents() async {
        guard AccountStore.shared.hasAuthCookie else {
            recentPlays = []
            recentsFailed = false
            recentsErrorMessage = nil
            return
        }
        guard MusicProviderContext.shared.current != .qq else {
            recentPlays = []
            recentsFailed = false
            recentsErrorMessage = nil
            return
        }
        guard !recentsLoading else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        recentsLoading = true
        recentsFailed = false
        recentsErrorMessage = nil
        defer { recentsLoading = false }
        do {
            let plays = try await MusicAPI.recentSongs()
            guard !Task.isCancelled, binding == MusicProviderContext.shared.authenticationKey else { return }
            recentPlays = Array(plays.prefix(12))
        } catch {
            guard !Task.isCancelled, binding == MusicProviderContext.shared.authenticationKey else { return }
            recentsFailed = true
            recentsErrorMessage = error.localizedDescription
        }
    }

    private func loadRadarPlaylists() async {
        let briefs = await withTaskGroup(of: (Int, MusicAPI.PlaylistBrief.Body?).self) { group in
            for id in Self.radarPlaylistIDs {
                group.addTask {
                    (id, try? await MusicAPI.playlistBrief(id: id))
                }
            }
            var byID: [Int: MusicAPI.PlaylistBrief.Body] = [:]
            for await (id, brief) in group {
                if let brief { byID[id] = brief }
            }
            return byID
        }
        radarPlaylists = Self.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id], let rawName = brief.name, !rawName.isEmpty else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = rawName.components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : rawName
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
    }

    private func fetchRecommendPlaylists(loggedIn: Bool) async -> [PlaylistSummary] {
        if loggedIn {
            async let recommend = try? MusicAPI.recommendResource()
            async let personalized = try? MusicAPI.personalizedPlaylists(limit: 30)
            let head = await recommend ?? []
            let tail = await personalized ?? []
            var seen = Set<Int>()
            return (head + tail).filter { seen.insert($0.id).inserted }
        }
        return (try? await MusicAPI.personalizedPlaylists(limit: 30)) ?? []
    }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @StateObject private var model = HomeViewModel.shared
    @StateObject private var discovery = HomeDiscoveryModel.shared
    @State private var showingLogin = false
    /// Measured width of the 新碟上架 shelf, for sizing its two rows from
    /// the fitted card size (see loadedBody). Falls back to the screen
    /// width until the first measurement lands.
    @State private var newAlbumsWidth: CGFloat = 0
    /// Measured width of the song-column shelves, for sizing each song
    /// column (see songColumnShelf). Same fallback.
    @State private var songShelfWidth: CGFloat = 0

    var body: some View {
        if account.provider == .qishui {
            QishuiHomeView()
                .id(account.offlineScope)
        } else {
            ScrollView {
                switch model.state {
                case .idle, .loading:
                    loadingBody
                case .error(let message):
                    // 榜单挂了不等于首页没内容：该平台自己的发现栏
                    //（或每日）已加载出来时直接显示，不要整页只剩
                    // 报错（Coda 的首页也是这么渲染的）。什么都没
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
            .navigationTitle("推荐")
            .task(id: "\(account.sessionRevision)-\(account.isLoggedIn)") {
                await model.load(loggedIn: account.isLoggedIn)
                if account.provider != .netease {
                    await discovery.load(loggedIn: account.isLoggedIn)
                }
                await model.loadRecents()
            }
            // A play or a cut refreshes 最近播放 in place, the same as
            // RecentsView (LibraryPages.swift): the shelf stays current
            // while the user is on the page, not only on reopen.
            .onReceive(player.$currentTrack) { _ in
                Task { await model.loadRecents() }
            }
            .sheet(isPresented: $showingLogin) {
                PlatformLoginSheet(provider: account.provider)
            }
        }
    }

    private var loadingBody: some View {
        // Same insets as loadedBody (top pageTopPadding, bottom
        // contentInset − 8) so the page does not jump when content lands.
        // Skeleton mirrors the loaded page: greeting header + featured
        // card placeholders (same horizontal inset as the real ones —
        // the VStack's own contentInset padding), the feature-card row
        // plus one shelf per loaded section (recommend / radar /
        // toplists / recents / new albums / artists).
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            // Greeting placeholder: avatar circle + two text lines, the
            // same shape as HomeGreetingHeader.
            HStack(spacing: Theme.Spacing.control) {
                SkeletonView(cornerRadius: Theme.Radius.large)
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    SkeletonView(cornerRadius: Theme.Radius.badge)
                        .frame(width: 120, height: 34)
                    SkeletonView(cornerRadius: Theme.Radius.badge)
                        .frame(width: 80, height: 16)
                }
            }
            // Featured card placeholder: the same 160pt footprint as
            // FeaturedCard; the width matches the real card via the shared
            // insets, so loading swaps into content without a jump.
            FeaturedCardSkeleton()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.component) {
                    ForEach(0..<3, id: \.self) { _ in
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: 230, height: 132)
                    }
                }
            }
            SkeletonShelf()
            SkeletonShelf()
            SkeletonShelf()
            SkeletonShelf()
            SkeletonShelf()
            SkeletonShelf()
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
            featuredSection

            // NetEase keeps its own columns (雷达 / 地区热门 / 新碟 / 歌手 /
            // 每日推荐 / 私人漫游 / 心动模式). Other platforms only show
            // what they have; nothing NetEase-only is transplanted.
            if isNetease, account.isLoggedIn {
                // No top padding of its own: the greeting + featured card
                // above already separate it by sectionSpacing.
                featureCards
            }

            if isNetease, !model.recommendPlaylists.isEmpty {
                Shelf(title: "推荐歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(Array(model.recommendPlaylists.prefix(12).enumerated()), id: \.element.id) { index, playlist in
                        playlistCard(playlist)
                            .staggeredAppearance(index: index, id: "home-rec-\(playlist.id)")
                    }
                }
            }

            if isNetease, !model.radarPlaylists.isEmpty {
                Shelf(title: "雷达歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(model.radarPlaylists) { radar in
                        NavigationLink(value: Destination.radarPlaylist(radar.id)) {
                            CoverCardBody(
                                coverURL: radar.coverURL?.resizedImageURL(384),
                                title: radar.title,
                                subtitle: radar.subtitle,
                                titleLineLimit: Theme.Layout.shelfTitleLineLimit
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
                // (chen 2026-11-27). The width is measured in the
                // background so the section sizes itself — no GeometryReader
                // child to pin a height for.
                let width = newAlbumsWidth > 0 ? newAlbumsWidth : Platform.screenWidth
                let size = Theme.Layout.fittedShelfCardSize(availableWidth: width, leadingInset: Theme.Layout.contentInset)
                let twoRowHeight = (size + Theme.Layout.coverCardTextHeight) * 2 + Theme.Spacing.component
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "新碟上架")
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
                Shelf(title: "推荐歌手", rowHeight: Theme.Layout.artistShelfHeight) {
                    ForEach(model.topArtists) { artist in
                        ArtistCard(artist: artist) {
                            openDestination(.artist(artist.id))
                        }
                    }
                }
            }

            PlayerClearanceSpacer()
        }
        .padding(.top, Theme.Layout.pageTopPadding)
        .padding(.bottom, Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Time-of-day greeting + profile entry. Signed out it shows only
    /// the greeting with a default avatar, and a tap opens the login
    /// sheet. Signed in it opens the Settings sheet through the same
    /// `presentSettingsSheet` environment value the 我的 profile card
    /// uses — no new navigation, no new Destination.
    private var greetingHeader: some View {
        HomeGreetingHeader(
            greeting: HomeGreeting.text(),
            displayName: displayName,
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

    /// No profile, or an empty nickname, means greeting only.
    private var displayName: String? {
        guard let nickname = account.profile?.nickname, !nickname.isEmpty else { return nil }
        return nickname
    }

    /// Hero card for the first recommended playlist. NetEase takes the
    /// first recommended playlist; other platforms take the first list
    /// of their discovery `.playlists` slot. No list, no card — never
    /// a placeholder, never invented data.
    private var featuredSection: some View {
        Group {
            if let playlist = featuredPlaylist {
                FeaturedCard(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    subtitle: playlist.copywriter,
                    onPlay: { playPlaylist(playlist.id) },
                    onOpen: { openDestination(.playlist(playlist.id)) }
                )
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private var featuredPlaylist: PlaylistSummary? {
        if account.provider == .netease {
            return model.recommendPlaylists.first
        }
        if case .playlists(let lists) = discovery.contents[.playlists] {
            return lists.first
        }
        return nil
    }

    /// 最近播放, on the same rules as IOSMainWindow / RecentsView:
    /// hidden when signed out or on QQ (no endpoint), an error row with
    /// retry on failure, and hidden entirely when the load succeeds
    /// empty. Three songs per column, like 近期热播; the stock compact
    /// rows carry no extra copy.
    private var recentsSection: some View {
        Group {
            if account.isLoggedIn, account.provider != .qq,
               model.recentsLoading || model.recentsFailed || !model.recentPlays.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "最近播放") {
                        openDestination(.recents)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if model.recentsLoading && model.recentPlays.isEmpty {
                        SongRowsSkeleton()
                    } else if model.recentsFailed && model.recentPlays.isEmpty {
                        ShelfErrorRow(message: model.recentsErrorMessage ?? String(localized: "网络连接失败")) {
                            Task { await model.loadRecents() }
                        }
                    } else if !model.recentPlays.isEmpty {
                        songColumnShelf(tracks: model.recentPlays.map(\.song), rowsPerColumn: 3)
                    }
                }
            }
        }
    }

    /// Logged-in daily picks on QQ （每日 30 首） / KuGou / Bodian （每日推荐）.
    private var dailySection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: account.provider == .qq ? "每日 30 首" : "每日推荐")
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
        NavigationLink(value: Destination.playlist(playlist.id)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
            ) {
                playPlaylist(playlist.id)
            }
        }
        .buttonStyle(.plain)
    }

    private func albumCard(_ album: AlbumSummary, size: CGFloat) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                size: size,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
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
            SectionHeader(title: "近期热播") {
                openDestination(.trending(model.trendingSongs))
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            songColumnShelf(tracks: Array(model.trendingSongs.prefix(30)), rowsPerColumn: 3)
        }
    }

    private var regionalSection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "地区热门")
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
                        .buttonStyle(.chip(isSelected: model.regionalArea == area))
                    }
                    Spacer().frame(width: Theme.Layout.contentInset - 8)
                }
                .padding(.vertical, 2)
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
            SectionHeader(title: "喜欢的歌手推荐")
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

// MARK: - Feature card

struct FeatureCard: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let icon: String
    var coverURL: URL?
    var showsDate = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let coverURL {
                CachedAsyncImage(url: coverURL)
                    .frame(width: 230, height: 132)
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.68)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                // No cover: the shared red accent gradient, no hue faces,
                // no white halo (the halo was the only light on the card).
                Theme.accentGradient
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                ZStack {
                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white)
                    if showsDate {
                        Text("\(Calendar.current.component(.day, from: .now))")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(y: 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                // Subtitles were marketing copy ("根据你的口味生成" and
                // friends) — cut. Only factual text stays, so the card
                // carries icon + title; white on the red gradient under
                // the 0.68 black scrim is ~7:1.
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
            }
            .padding(Theme.Spacing.component)
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        }
        .frame(width: 230, height: 132)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var titleLineLimit = 2
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.small)
                    }
                }

            Text(title)
                .font(Theme.Typography.cardTitle)
                .lineLimit(titleLineLimit)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            }
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            CachedAsyncImage(url: coverURL)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL)
                .frame(width: size, height: size)
        }
    }
}

/// Skeleton for a song-row shelf (地区热门 / 喜欢的歌手推荐 / discovery
/// song slots): three rows of artwork + two text lines, the same shape as
/// the TrackListView rows that will replace it. Shared with
/// HomeDiscoverySections so every song shelf loads the same way.
struct SongRowsSkeleton: View {
    var rows = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: Theme.Spacing.control) {
                    SkeletonView(cornerRadius: Theme.Radius.small)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 160, height: 12)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 110, height: 10)
                    }
                    Spacer()
                }
                .padding(.horizontal, Theme.Spacing.small)
                #if os(iOS)
                .frame(height: 64)
                #else
                .frame(height: 52)
                #endif
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset - Theme.Spacing.small)
    }
}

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
    @ScaledMetric(relativeTo: .body) private var chartRowHeight: CGFloat = 64
    #else
    private var chartRowHeight: CGFloat { 52 }
    #endif

    /// Divider plus the space above and below it.
    private var dividerBlockHeight: CGFloat { Theme.Layout.shelfVerticalBreathing * 2 + 0.5 }

    /// Chart header row, its divider block, then ten song rows 1pt apart.
    private var toplistHeight: CGFloat {
        chartRowHeight + dividerBlockHeight + chartRowHeight * 10 + 9
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "排行榜") {
                openDestination(.toplists)
            }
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
                        HomeToplistPreview(
                            chart: chart,
                            rowHeight: chartRowHeight,
                            reservedHeight: toplistHeight,
                            tracks: model.toplistTracks[chart.id],
                            previousRanks: model.toplistPreviousRanks[chart.id] ?? [:],
                            growthRatios: model.toplistGrowthRatios[chart.id] ?? [:],
                            failed: model.failedToplistIDs.contains(chart.id),
                            onRetry: { Task { await model.retryToplistTracks(id: chart.id) } },
                            onOpen: { openDestination(.playlist(chart.id)) },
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
            }
            // The card carries 10pt of padding on each side (see
            // HomeToplistPreview) and the container adds 6pt of breathing
            // room above and below; the reserved height grows by the same.
            .frame(height: model.toplists.isEmpty ? 0 : toplistHeight + 20 + 2 * Theme.Layout.shelfVerticalBreathing)
        }
    }
}

/// Equatable on its data only: one chart finishing its load must not rebuild
/// the ten rows of every other chart.
private struct HomeToplistPreview: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chart.id == rhs.chart.id && lhs.chart.name == rhs.chart.name
            && lhs.chart.coverImgUrl == rhs.chart.coverImgUrl
            && lhs.chart.updateFrequency == rhs.chart.updateFrequency
            && lhs.rowHeight == rhs.rowHeight && lhs.reservedHeight == rhs.reservedHeight
            && lhs.failed == rhs.failed
            && lhs.tracks?.map(\.id) == rhs.tracks?.map(\.id)
            && lhs.previousRanks == rhs.previousRanks && lhs.growthRatios == rhs.growthRatios
    }

    let chart: ToplistItem
    let rowHeight: CGFloat
    let reservedHeight: CGFloat
    let tracks: [Track]?
    let previousRanks: [Int: Int]
    let growthRatios: [Int: Double]
    let failed: Bool
    let onRetry: () -> Void
    let onOpen: () -> Void
    let onPlay: (Track, [Track]) -> Void

    static let dividerBlockHeight: CGFloat = Theme.Layout.shelfVerticalBreathing * 2 + 0.5

    private var contentMinHeight: CGFloat { reservedHeight - rowHeight - Self.dividerBlockHeight }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The chart header is laid out exactly like a song row.
            Button(action: onOpen) {
                HStack(spacing: Theme.Spacing.control) {
                    CachedAsyncImage(url: chart.coverImgUrl?.resizedImageURL(160), animated: false)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(chart.name)
                            .font(Theme.Typography.cardTitle)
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
                .frame(height: rowHeight)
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
                                .frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                SkeletonView(cornerRadius: Theme.Radius.badge)
                                    .frame(width: 160, height: 12)
                                SkeletonView(cornerRadius: Theme.Radius.badge)
                                    .frame(width: 110, height: 10)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, Theme.Spacing.small)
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
        TrackListScrollView(trackIDs: tracks.map(\.id)) {
            EmptyView()
        } rows: { layout in
            TrackListView(tracks: tracks, source: .none, layout: layout)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
        }
        .navigationTitle("近期热播")
        // Plain background: cover bleed lives only behind the player and
        // detail headers, never as a full-page tint.
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
