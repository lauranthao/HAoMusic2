import Combine
import SwiftUI

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()
    /// Qishui charts load through the same model on QishuiHomeView.
    static let qishui = HomeViewModel()

    init() {
        bindLocalRecents()
    }

    /// Local 最近播放 drives the home shelf by default (Phase 1):
    /// the store publishes every record, so the shelf follows it
    /// without a network round-trip. Cloud mode keeps the old
    /// network path (`loadRecents`).
    private var recentsCancellables = Set<AnyCancellable>()

    private func bindLocalRecents() {
        // The initial emission is the initial fill: the store loads
        // synchronously, so the shelf has its rows from the start.
        LocalPlaybackHistory.shared.$records
            .sink { [weak self] _ in
                Task { @MainActor in self?.applyLocalRecents() }
            }
            .store(in: &recentsCancellables)
        // dropFirst: the initial value is not a change, and answering
        // it would fire a cloud fetch at init.
        RecentsSource.shared.$kind
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.applyRecentsSourceChange() }
            }
            .store(in: &recentsCancellables)
    }

    /// Sync the shelf from the local store. Only when the effective
    /// source is local; in cloud mode the network load owns the shelf.
    private func applyLocalRecents() {
        guard RecentsSource.shared.effectiveKind(for: MusicProviderContext.shared.current) == .local else { return }
        recentPlays = Array(LocalPlaybackHistory.shared.records.prefix(12).map {
            RecentPlay(song: $0.song, playedAt: $0.playedAt)
        })
        recentsLoading = false
        recentsFailed = false
        recentsErrorMessage = nil
    }

    /// The source toggle flipped: local applies at once from the
    /// store; cloud clears the shelf and fetches the platform's
    /// records (forced — the user explicitly asked for them).
    private func applyRecentsSourceChange() {
        if RecentsSource.shared.effectiveKind(for: MusicProviderContext.shared.current) == .local {
            applyLocalRecents()
        } else {
            recentPlays = []
            recentsFailed = false
            recentsErrorMessage = nil
            Task { await loadRecents(force: true) }
        }
    }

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

    /// 最近播放 for the home shelf. In local mode (the default) the
    /// rows come from `LocalPlaybackHistory` — shown while signed out
    /// and on QQ, which has no recent-plays endpoint. In cloud mode
    /// the old rules apply (hidden when signed out or on QQ, same as
    /// IOSMainWindow.loadRecents / RecentsView); a failed load
    /// surfaces the retry only when there are no rows on screen.
    @Published var recentPlays: [RecentPlay] = []
    @Published var recentsLoading = false
    @Published var recentsFailed = false
    /// The last recents failure, for the retry row; nil unless the latest
    /// load failed with nothing on screen.
    @Published var recentsErrorMessage: String?
    /// When the last 最近播放 network refresh was issued. Track changes
    /// only prepend locally (see notePlayed); the network refresh runs
    /// at most once every 60 seconds (see loadRecents).
    private var lastRecentsRefresh: Date?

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
        defer { if !Task.isCancelled { regionalLoading = false } }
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
            guard !Task.isCancelled else { return }
            regionalFailed = true
            return
        }
        guard !Task.isCancelled else { return }
        // homeTopSongs always returns songs when it works; an empty answer
        // is a failed load, not a legitimate empty shelf.
        guard !songs.isEmpty else {
            regionalFailed = true
            return
        }
        regionalCache[area] = songs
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
        defer { if !Task.isCancelled { likedArtistLoading = false } }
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
        guard !Task.isCancelled else { return }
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
            lastRecentsRefresh = nil
            // Local records survive a platform / account switch —
            // they are this device's history, not the account's — so
            // refill the shelf at once instead of leaving it empty
            // until the next loadRecents call.
            applyLocalRecents()
            loadedAt = nil
            state = .idle
        } else if !force, case .loaded = state, let loadedAt, Date().timeIntervalSince(loadedAt) < 1800 {
            // Same account, fresh page: charts stay, but a fresh login may
            // have unlocked daily picks the guest load skipped.
            // The three leading charts refresh in parallel (each still
            // honours its own 30-minute TTL inside loadToplistTracks, so
            // most revisits return immediately with no request at all).
            await withTaskGroup(of: Void.self) { group in
                for chart in toplists.prefix(3) {
                    group.addTask { await self.loadToplistTracks(id: chart.id) }
                }
            }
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
        lastRecentsRefresh = nil
        // Same as the reset in load(): local records survive a reload.
        applyLocalRecents()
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

    /// A track just started playing: put it at the head of the shelf from
    /// local data, no network. Same guards as loadRecents (signed out or
    /// QQ clears the shelf instead of showing a row), so the shelf never
    /// gains a row the network load would immediately remove. In local
    /// mode this is a no-op: the store drives the shelf (a record lands
    /// ~0.4s after the song is heard), and prepending here would put a
    /// second, cloud-shaped row on top of it.
    func notePlayed(track: Track) {
        guard RecentsSource.shared.effectiveKind(for: MusicProviderContext.shared.current) == .cloud else { return }
        guard AccountStore.shared.hasAuthCookie,
              MusicProviderContext.shared.current != .qq else { return }
        recentPlays.removeAll { $0.song.id == track.id }
        recentPlays.insert(RecentPlay(song: track, playedAt: Date()), at: 0)
        if recentPlays.count > 12 { recentPlays = Array(recentPlays.prefix(12)) }
    }

    /// 最近播放 for the home shelf, first 12. Data comes from
    /// `MusicAPI.recentSongs()`, which already dispatches per platform —
    /// no request is written here. Signed out or QQ clears the shelf
    /// instead of showing an empty one (same as IOSMainWindow /
    /// RecentsView). A failed refresh keeps rows already on screen; the
    /// error state only shows when there is nothing to show.
    ///
    /// Throttled: a network refresh runs at most once every 60 seconds.
    /// Track changes update the shelf locally via notePlayed, so the
    /// throttle never leaves the shelf stale — it only skips the
    /// round-trip. `force` is for the explicit retry row.
    func loadRecents(force: Bool = false) async {
        // Local mode: the shelf follows the store, no network. The
        // store subscription already applies every change; this covers
        // the explicit calls from the view (appear / return to tab /
        // retry), which otherwise would hit the signed-out guard below
        // and clear a shelf that has rows.
        if RecentsSource.shared.effectiveKind(for: MusicProviderContext.shared.current) == .local {
            applyLocalRecents()
            return
        }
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
        if !force, let last = lastRecentsRefresh, Date().timeIntervalSince(last) < 60 { return }
        let binding = MusicProviderContext.shared.authenticationKey
        recentsLoading = true
        recentsFailed = false
        recentsErrorMessage = nil
        lastRecentsRefresh = Date()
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
