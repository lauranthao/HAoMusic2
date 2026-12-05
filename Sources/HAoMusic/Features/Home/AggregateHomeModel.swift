// AggregateHomeModel.swift — one home per enabled platform, loaded in
// parallel, plus the featured row that interleaves them.
//
// (Phase 6, N3: the aggregate home. Additive: per-platform homes stay
// exactly as they are — this model only adds the aggregate view on top
// (chen 2026-11-29 "每一个音乐的首页都不一样" + 方案 C). Every load runs
// inside MusicProviderContext.scope(provider), so the base provider never
// moves. The daily card, radars and discovery slots are per-account;
// guests see public content only (daily / radars / suggestions need a
// login, exactly like the per-platform home).
//
// The featured row interleaves platforms round-robin by position, so
// every platform's first card lands near the top. Covers are capped at
// 4 total (radars first, then featured playlists). While the first load
// is still in flight the row shows 5 placeholders, so the layout does
// not jump when content lands.)
import Combine
import Foundation

/// One aggregate-home section as a full page.
enum AggregateHomeSection: Hashable {
    case daily(provider: MusicProvider)
    case songs(provider: MusicProvider, title: String)
    case playlists(provider: MusicProvider, title: String)
    case albums(provider: MusicProvider)
    case artists(provider: MusicProvider)

    /// Daily and song shelves publish a queue to Cover Flow (Phase 9,
    /// N11); playlist/album/artist shelves open pages of their own and
    /// have no song row to show.
    var hasSongRows: Bool {
        switch self {
        case .daily, .songs: return true
        case .playlists, .albums, .artists: return false
        }
    }
}

/// One card in the aggregate featured row.
struct AggregateFeature: Identifiable {
    enum Kind { case daily, fm, scene, radar, playlist }

    let id: String
    let provider: MusicProvider
    let kind: Kind
    let title: String
    let subtitle: String?
    let detail: String?
    let coverURL: URL?
    let mood: ListeningModeMood
    /// Cover cards open this playlist; nil for mix cards.
    let playlistID: Int?
    /// Daily cards play these tracks; empty everywhere else.
    let tracks: [Track]
    /// Scene cards play this scene; nil everywhere else.
    let scene: QishuiListeningScene?
    var isPlaceholder = false

    var isMix: Bool { kind == .daily || kind == .fm || kind == .scene }
    var isCover: Bool { kind == .radar || kind == .playlist }
}

/// One platform's shelf of songs, for the grouped song sections.
struct AggregateSongShelf: Identifiable {
    let provider: MusicProvider
    let title: String
    let tracks: [Track]
    var id: String { "\(provider.rawValue)-\(title)" }
}

/// One platform's shelf of playlists, for the grouped playlist sections.
struct AggregatePlaylistShelf: Identifiable {
    let provider: MusicProvider
    let title: String
    let playlists: [PlaylistSummary]
    var id: String { "\(provider.rawValue)-\(title)" }
}

@MainActor
final class AggregateProviderHome: ObservableObject, Identifiable {
    let provider: MusicProvider
    /// "" = guest (no account on this platform).
    let userID: String
    var isSignedIn: Bool { !userID.isEmpty }
    var id: String { "\(provider.rawValue)-\(userID)" }

    /// This platform's own discovery slots, loaded inside scope(provider).
    let discovery = HomeDiscoveryModel()

    @Published var daily: [Track] = []
    @Published var dailyFailed = false
    @Published var radars: [HomeViewModel.RadarPlaylist] = []
    @Published var radarsFailed = false
    @Published var albums: [AlbumSummary] = []
    @Published var artists: [ArtistSummary] = []
    @Published var catalogFailed = false
    @Published var suggestions: [Track] = []
    @Published var scenes: [QishuiListeningScene] = []
    @Published var scenesFailed = false
    /// True once the first load finished (success or failure) — the
    /// featured row shows placeholders until then. Internal set (not
    /// private) so tests can drive featureSlots with canned homes.
    @Published var didLoad = false

    private let gate = PanelRefreshGate()
    private let scenesGate = PanelRefreshGate()
    private var previousSeeds: Set<Int> = []

    init(provider: MusicProvider, userID: String) {
        self.provider = provider
        self.userID = userID
        if provider == .qishui {
            // Guests show the static preferences; signed-in accounts
            // start from the last-known list while the server list loads.
            scenes = isSignedIn
                ? QishuiSceneCache.load(userID: userID)
                : QishuiListeningScene.preferences
        }
    }

    /// Whether this home's content is being (re)loaded right now.
    var isLoading: Bool { gate.isBusy }

    /// Whether the daily mix is still awaited (for the featured-row
    /// placeholder): no daily yet, no failure recorded, first load pending.
    var awaitsDaily: Bool { !didLoad && daily.isEmpty && !dailyFailed }

    /// Whether the cover pool is still awaited: radars or the featured
    /// playlists have not landed yet and did not fail.
    var awaitsCovers: Bool {
        !didLoad && radars.isEmpty && !radarsFailed && featuredPlaylists.isEmpty
    }

    /// The discovery "推荐歌单" slot, the source of featured playlist
    /// covers (first two — the row caps covers at 4 total).
    var featuredPlaylists: [PlaylistSummary] {
        guard case let .playlists(lists) = discovery.contents[.playlists] else { return [] }
        return Array(lists.prefix(2))
    }

    /// Song shelves from the discovery slots, with tracks already shown
    /// in the daily list or the suggestions shelf removed (the repeats
    /// rule: a song keeps its earliest placement).
    var songShelves: [AggregateSongShelf] {
        let dailyIDs = Set(daily.map(\.id))
        let suggestionIDs = Set(suggestions.map(\.id))
        return Self.songShelves(from: discovery.contents, excludingDaily: dailyIDs,
                               excludingSuggestions: suggestionIDs)
            .map { AggregateSongShelf(provider: provider, title: $0.title, tracks: $0.tracks) }
    }

    /// Playlist shelves from the discovery slots, with the featured
    /// playlists removed (they already sit in the featured row).
    var playlistShelves: [AggregatePlaylistShelf] {
        let featuredIDs = Set(featuredPlaylists.map(\.id))
        return Self.playlistShelves(from: discovery.contents, excludingFeatured: featuredIDs)
            .map { AggregatePlaylistShelf(provider: provider, title: $0.title, playlists: $0.playlists) }
    }

    /// Pure: song shelves from discovery contents, minus the ids already
    /// shown earlier on the page. Kept static so tests can drive it
    /// without a network.
    static func songShelves(from contents: [HomeDiscoverySlot: HomeDiscoveryContent],
                            excludingDaily dailyIDs: Set<Int>,
                            excludingSuggestions suggestionIDs: Set<Int>)
        -> [(title: String, tracks: [Track])] {
        HomeDiscoverySlot.allCases.compactMap { slot in
            guard slot.showsSongRows,
                  case let .songs(songs) = contents[slot] else { return nil }
            let excluded = dailyIDs.union(suggestionIDs)
            let tracks = Array(songs.filter { !excluded.contains($0.id) }.prefix(30))
            guard !tracks.isEmpty else { return nil }
            return (slot.title, tracks)
        }
    }

    /// Pure: playlist shelves from discovery contents, minus the featured
    /// playlist ids.
    static func playlistShelves(from contents: [HomeDiscoverySlot: HomeDiscoveryContent],
                                excludingFeatured featuredIDs: Set<Int>)
        -> [(title: String, playlists: [PlaylistSummary])] {
        HomeDiscoverySlot.allCases.compactMap { slot in
            guard !slot.showsSongRows,
                  case let .playlists(lists) = contents[slot] else { return nil }
            let filteredLists = Array(lists.filter { !featuredIDs.contains($0.id) }.prefix(12))
            guard !filteredLists.isEmpty else { return nil }
            return (slot.title, filteredLists)
        }
    }

    func load(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        guard let ticket = gate.begin(key: Self.dailyPeriod(), lifetime: 1800, force: force) else { return }
        var success = true
        defer { gate.finish(ticket, success: success) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.loadDaily() }
            group.addTask { await self.loadRadars() }
            group.addTask { await self.loadCatalog() }
            group.addTask { await self.loadSuggestions() }
            group.addTask { await self.loadDiscovery(force: force) }
        }
        // A load that produced nothing (and was not cancelled) is a
        // failure, not a fresh success: the gate must not block the next
        // attempt for 30 minutes after a transient network failure.
        success = !Task.isCancelled
            && (!daily.isEmpty || !radars.isEmpty || !albums.isEmpty || !artists.isEmpty
                || !suggestions.isEmpty || !discovery.contents.isEmpty)
        didLoad = true
    }

    /// Scenes load lazily — only when the scenes shelf scrolls into view
    /// (the view calls this from the section's .task), never on every
    /// aggregate-home open for users who never reach Qishui. The cached
    /// list shows immediately; a stale one refetches in the background.
    func loadScenesIfNeeded() async {
        guard provider == .qishui, isSignedIn, !Task.isCancelled else { return }
        guard let ticket = scenesGate.begin(key: "scenes", lifetime: 900) else { return }
        var success = false
        defer { scenesGate.finish(ticket, success: success) }
        do {
            let fresh = try await QishuiMusicAPI.shared.listeningScenes()
            guard !Task.isCancelled, scenesGate.accepts(ticket) else { return }
            scenes = fresh
            scenesFailed = false
            QishuiSceneCache.save(fresh, userID: userID)
            success = true
        } catch {
            guard !Task.isCancelled else { return }
            scenesFailed = true
        }
    }

    func replaceDaily(_ rejected: Track, with replacement: Track) {
        _ = daily.replaceRecommendation(rejected, with: replacement)
    }

    /// The daily period: content refreshes at 6:00, so the gate key
    /// changes at 6:00 and a stale daily is never served past it.
    static func dailyPeriod(now: Date = Date()) -> String {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: now)
        let day = hour < 6 ? calendar.date(byAdding: .day, value: -1, to: now) ?? now : now
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func loadDaily() async {
        guard isSignedIn, provider.supports(.dailySongs), !Task.isCancelled else { return }
        do {
            let songs = try await MusicProviderContext.scope(provider) {
                if provider == .netease {
                    try await MusicAPI.dailyRecommendSongs()
                } else {
                    try await PlatformMusicAPI.shared.dailySongs()
                }
            }
            guard !Task.isCancelled else { return }
            daily = songs
            dailyFailed = false
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            dailyFailed = true
        }
    }

    private func loadRadars() async {
        guard isSignedIn, provider == .netease, !Task.isCancelled else { return }
        let briefs = await withTaskGroup(of: (Int, MusicAPI.PlaylistBrief.Body?).self) { group in
            for id in HomeViewModel.radarPlaylistIDs {
                group.addTask { (id, try? await MusicAPI.playlistBrief(id: id)) }
            }
            var byID: [Int: MusicAPI.PlaylistBrief.Body] = [:]
            for await (id, brief) in group {
                if let brief { byID[id] = brief }
            }
            return byID
        }
        guard !Task.isCancelled else { return }
        radars = HomeViewModel.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id], let rawName = brief.name, !rawName.isEmpty else { return nil }
            let parts = rawName.components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : rawName
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return HomeViewModel.RadarPlaylist(id: id, title: title, subtitle: subtitle,
                                               coverURL: brief.coverImgUrl)
        }
        radarsFailed = radars.isEmpty
    }

    private func loadCatalog() async {
        guard !Task.isCancelled else { return }
        // Children report failure and their data as their return value;
        // the shared `failed` flag and the `albums`/`artists` stores are
        // only touched in the sequential collect loop below — two
        // concurrent child tasks must never mutate shared state (a
        // TaskGroup child is non-isolated, so it cannot read
        // `self.provider` or write a @MainActor property either; the
        // provider is hoisted into a local first).
        let provider = self.provider
        let (failed, albums, artists) = await withTaskGroup(
            of: (failed: Bool, albums: [AlbumSummary]?, artists: [ArtistSummary]?).self
        ) { group in
            if provider.supports(.newAlbums) {
                group.addTask {
                    do {
                        let albums = try await MusicProviderContext.scope(provider) {
                            try await MusicAPI.newAlbums(limit: 30)
                        }
                        guard !Task.isCancelled else { return (false, nil, nil) }
                        return (false, albums, nil)
                    } catch {
                        return (!(error is CancellationError), nil, nil)
                    }
                }
            }
            if provider.supports(.topArtists) {
                group.addTask {
                    do {
                        let artists = try await MusicProviderContext.scope(provider) {
                            try await MusicAPI.topArtists(limit: 60)
                        }
                        guard !Task.isCancelled else { return (false, nil, nil) }
                        return (false, nil, artists)
                    } catch {
                        return (!(error is CancellationError), nil, nil)
                    }
                }
            }
            var failed = false
            var albums: [AlbumSummary]? = nil
            var artists: [ArtistSummary]? = nil
            for await child in group {
                failed = failed || child.failed
                if let childAlbums = child.albums { albums = childAlbums }
                if let childArtists = child.artists { artists = childArtists }
            }
            return (failed, albums, artists)
        }
        guard !Task.isCancelled else { return }
        if let albums { self.albums = albums }
        if let artists { self.artists = artists }
        catalogFailed = failed && self.albums.isEmpty && self.artists.isEmpty
    }

    private func loadSuggestions() async {
        guard isSignedIn, provider.supports(.personalizedSuggestions), !Task.isCancelled else { return }
        do {
            let liked = try await MusicProviderContext.scope(provider) {
                try await PlatformMusicAPI.shared.collectionArtists()
            }
            guard !Task.isCancelled else { return }
            let ids = liked.map(\.id).sorted()
            guard !ids.isEmpty else { suggestions = []; return }
            let seeds = HomeViewModel.pickSeeds(from: ids.shuffled(), avoiding: previousSeeds)
            // The child tasks are non-isolated, so they cannot read
            // `self.provider` — hoist it into a local first.
            let provider = self.provider
            let groups = await withTaskGroup(of: [Track]?.self) { group in
                for id in seeds {
                    group.addTask {
                        await MusicProviderContext.scope(provider) {
                            guard let top = try? await MusicAPI.artist(id: id).hotSongs.first else { return nil }
                            return try? await MusicAPI.similarSongs(id: top.id, limit: 12)
                        }
                    }
                }
                var collected: [[Track]] = []
                for await songs in group { if let songs { collected.append(songs) } }
                return collected
            }
            guard !Task.isCancelled else { return }
            previousSeeds = Set(seeds)
            suggestions = HomeViewModel.interleaveSongs(groups, excluding: Set(daily.map(\.id)), limit: 30)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            // Suggestions are a bonus shelf: a failure leaves the shelf
            // empty instead of failing the page.
            suggestions = []
        }
    }

    private func loadDiscovery(force: Bool) async {
        await MusicProviderContext.scope(provider) {
            await discovery.load(loggedIn: isSignedIn, force: force)
        }
    }
}

@MainActor
final class AggregateHomeModel: ObservableObject {
    static let shared = AggregateHomeModel()

    @Published private(set) var homes: [AggregateProviderHome] = []
    @Published private(set) var isLoading = false

    /// The featured row: per-platform cards interleaved round-robin by
    /// position, so every platform's first card lands near the top.
    var featureSlots: [AggregateFeature] { Self.featureSlots(for: homes) }

    func home(for provider: MusicProvider) -> AggregateProviderHome? {
        homes.first { $0.provider == provider }
    }

    func replaceDaily(provider: MusicProvider, rejected: Track, with replacement: Track) {
        home(for: provider)?.replaceDaily(rejected, with: replacement)
    }

    /// Rebuilds the home list for the current browsing providers, keeping
    /// the homes (and their loaded data) whose (provider, userID) still
    /// matches. Called on appear and whenever the account set changes.
    func sync() {
        let mode = AggregateMode.shared
        let wanted = mode.browsingProviders.map { ($0, mode.userID(of: $0) ?? "") }
        var kept: [AggregateProviderHome] = []
        for (provider, userID) in wanted {
            if let existing = homes.first(where: { $0.provider == provider && $0.userID == userID }) {
                kept.append(existing)
            } else {
                kept.append(AggregateProviderHome(provider: provider, userID: userID))
            }
        }
        homes = kept
    }

    func load(force: Bool = false) async {
        sync()
        isLoading = true
        defer { isLoading = false }
        await withTaskGroup(of: Void.self) { group in
            for home in homes {
                group.addTask { await home.load(force: force) }
            }
        }
    }

    /// Pure: the featured row for a set of homes. Kept static so tests
    /// can drive it with canned homes and no network.
    static func featureSlots(for homes: [AggregateProviderHome]) -> [AggregateFeature] {
        guard !homes.isEmpty else { return [] }
        guard homes.contains(where: \.didLoad) else {
            // Nothing has landed yet: five placeholders keep the row's
            // height stable instead of collapsing to nothing.
            return (0..<5).map { placeholder(id: "placeholder-\($0)", isMix: $0 == 0) }
        }
        // Per-platform lists: mixes first, then covers. Round-robin by
        // index interleaves the platforms.
        let perHome = homes.map { mixes(for: $0) + covers(for: $0) }
        var slots: [AggregateFeature] = []
        let maxCount = perHome.map(\.count).max() ?? 0
        for index in 0..<maxCount {
            for list in perHome where list.indices.contains(index) {
                slots.append(list[index])
            }
        }
        // Covers cap at 4 total (radars first, then featured playlists):
        // drop the excess covers, keeping every mix.
        var keptCovers = 0
        slots = slots.filter { feature in
            guard feature.isCover else { return true }
            guard keptCovers < 4 else { return false }
            keptCovers += 1
            return true
        }
        // Placeholders for parts still in flight, in place so the row
        // does not shift when they land.
        if homes.contains(where: \.awaitsDaily) {
            slots.insert(placeholder(id: "placeholder-daily", isMix: true), at: 0)
        }
        if homes.contains(where: \.awaitsCovers), keptCovers < 4 {
            for index in keptCovers..<4 {
                slots.append(placeholder(id: "placeholder-cover-\(index)", isMix: false))
            }
        }
        return slots
    }

    private static func mixes(for home: AggregateProviderHome) -> [AggregateFeature] {
        var mixes: [AggregateFeature] = []
        if !home.daily.isEmpty {
            mixes.append(AggregateFeature(
                id: "\(home.id)-daily",
                provider: home.provider,
                kind: .daily,
                title: home.provider.dailySongsTitle,
                subtitle: dailyDateString(),
                detail: nil,
                coverURL: nil,
                mood: ListeningModeMood.mood(forDate: Date()),
                playlistID: nil,
                tracks: home.daily,
                scene: nil))
        }
        switch home.provider {
        case .netease where home.isSignedIn:
            mixes.append(AggregateFeature(
                id: "\(home.id)-fm",
                provider: home.provider,
                kind: .fm,
                title: String(localized: "私人电台"),
                subtitle: home.provider.name,
                detail: nil,
                coverURL: nil,
                mood: ListeningModeMood.easy,
                playlistID: nil,
                tracks: [],
                scene: nil))
        case .qq where home.isSignedIn:
            // QQ FM with no scene pool is QQ's own "guess you like"
            // radio (QQMusicRecommendationMode.guessYouLike).
            mixes.append(AggregateFeature(
                id: "\(home.id)-fm",
                provider: home.provider,
                kind: .fm,
                title: String(localized: "猜你喜欢"),
                subtitle: home.provider.name,
                detail: nil,
                coverURL: nil,
                mood: ListeningModeMood.sweet,
                playlistID: nil,
                tracks: [],
                scene: nil))
        case .qishui:
            let scene = home.scenes.first ?? QishuiListeningScene.defaultRecommendation
            mixes.append(AggregateFeature(
                id: "\(home.id)-scene",
                provider: home.provider,
                kind: .scene,
                title: scene.title,
                subtitle: home.provider.name,
                detail: nil,
                coverURL: nil,
                mood: ListeningModeMood.mood(forModeName: scene.mode),
                playlistID: nil,
                tracks: [],
                scene: scene))
        default:
            break
        }
        return mixes
    }

    private static func covers(for home: AggregateProviderHome) -> [AggregateFeature] {
        var covers: [AggregateFeature] = []
        for radar in home.radars.prefix(3) {
            covers.append(AggregateFeature(
                id: "\(home.id)-radar-\(radar.id)",
                provider: home.provider,
                kind: .radar,
                title: radar.title,
                subtitle: radar.subtitle ?? home.provider.name,
                detail: nil,
                coverURL: radar.coverURL?.resizedImageURL(640),
                mood: ListeningModeMood.mood(forDate: Date()),
                playlistID: radar.id,
                tracks: [],
                scene: nil))
        }
        for playlist in home.featuredPlaylists {
            covers.append(AggregateFeature(
                id: "\(home.id)-playlist-\(playlist.id)",
                provider: home.provider,
                kind: .playlist,
                title: playlist.name,
                subtitle: playlist.copywriter ?? home.provider.name,
                detail: nil,
                coverURL: playlist.coverURL?.resizedImageURL(640),
                mood: ListeningModeMood.mood(forDate: Date()),
                playlistID: playlist.id,
                tracks: [],
                scene: nil))
        }
        return covers
    }

    private static func placeholder(id: String, isMix: Bool) -> AggregateFeature {
        AggregateFeature(
            id: id,
            provider: .netease,
            kind: isMix ? .daily : .playlist,
            title: "", subtitle: nil, detail: nil, coverURL: nil,
            mood: ListeningModeMood.easy,
            playlistID: nil, tracks: [], scene: nil,
            isPlaceholder: true)
    }

    /// Cached: building a DateFormatter on every body evaluation was
    /// wasted work on every scroll frame (same reason as DailySongsView).
    private static let dailyDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt
    }()

    private static func dailyDateString() -> String {
        dailyDateFormatter.string(from: .now)
    }
}
