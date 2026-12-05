import SwiftUI

/// Search history: the user's own submitted queries, most-recent-first,
/// kept on device (UserDefaults, cap 10). Nothing leaves the device.
@MainActor
final class SearchHistory: ObservableObject {
    static let shared = SearchHistory()
    private static let storageKey = "search.history"
    private static nonisolated let limit = 10

    @Published private(set) var records: [String] = []

    private init() {
        records = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
    }

    func record(_ query: String) {
        let next = Self.inserting(query, into: records)
        guard next != records else { return }
        records = next
        UserDefaults.standard.set(records, forKey: Self.storageKey)
    }

    /// Pure insert step behind record(_:): trim, drop empties, move a
    /// duplicate to the front instead of doubling it, cap at `limit`.
    /// Kept pure (no UserDefaults) so the history rules are unit-testable.
    /// nonisolated because it touches no actor state — a test must be
    /// able to call it without hopping to the main actor.
    static nonisolated func inserting(_ query: String, into records: [String]) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return records }
        var next = records.filter { $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > Self.limit { next = Array(next.prefix(Self.limit)) }
        return next
    }

    func clear() {
        records = []
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    /// Delete one record (the × on its chip). "清除" still removes all.
    func remove(_ record: String) {
        guard records.contains(record) else { return }
        records.removeAll { $0 == record }
        UserDefaults.standard.set(records, forKey: Self.storageKey)
    }
}

/// One search-suggestion row: a NetEase entity (song / artist / album)
/// or a QQ keyword. Tapping one runs a search for its title — suggestions
/// never navigate or play directly, so there is no dead end.
struct SearchSuggestion: Identifiable, Hashable {
    enum Kind { case song, artist, album, keyword }

    let id: String
    let title: String
    let subtitle: String?
    let kind: Kind
    let coverURL: URL?
}

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    var query: String
    @Published var tab: Tab = .all
    /// Which platforms the shown results come from: all five merged, or
    /// one platform's raw list. The picker lives under the kind tabs.
    /// The scope survives query changes (it is a view choice, not query
    /// state) and resets only when the page is rebuilt.
    enum Scope: Hashable {
        case all
        case provider(MusicProvider)
    }
    @Published var scope: Scope = .all {
        didSet { applyScope() }
    }
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    /// Versions of each shown song, keyed by every copy's id (not just
    /// the shown copy's): the long-press menu offers the other
    /// platforms' copies of the same recording.
    @Published var songVersions: [Int: [AggregateHit<Track>]] = [:]
    @Published var artistVersions: [Int: [AggregateHit<ArtistSummary>]] = [:]
    @Published var albumVersions: [Int: [AggregateHit<AlbumSummary>]] = [:]
    /// Which platform each shown playlist came from (playlists never
    /// merge): the merged scope shows it as the card subtitle.
    @Published var playlistProviders: [Int: MusicProvider] = [:]
    /// Platforms whose results are missing from what is shown (union
    /// across the kind engines of the current tab).
    @Published var failedProviders: Set<MusicProvider> = []
    /// True after the first results while a platform is still answering.
    @Published var isSettling: Bool = false
    @Published var loadedTabs: Set<Tab> = []
    @Published private var loadingTabs: Set<Tab> = []
    /// Tabs whose last load failed (network / 5s cap): the page shows a
    /// visible error row with retry instead of painting the failure as
    /// "no results". Cleared by setQuery and by a successful load.
    @Published var failedTabs: Set<Tab> = []
    /// Suggestion rows for the current query (NetEase entities / QQ
    /// keywords). Only shown while the tab has no results to show.
    @Published var suggestions: [SearchSuggestion] = []
    /// QQ hot search words (GetHotkeyForQQMusicMobile). Empty on every
    /// other platform: no callable hot-search endpoint exists there.
    @Published var hotWords: [String] = []
    /// The query suggestions were last fetched for; tab switches reuse them.
    private var suggestionsQuery = ""
    /// Bumped on every query change so responses to an older query are dropped.
    private var generation = 0
    /// The auth key the current results were loaded for. reloadForProviderChange
    /// is called by a .task(id:) that re-runs on every appear, so this is
    /// what tells a real provider/login change apart from a pop-back.
    private var authKeyForResults: String?
    /// The in-flight suggestions fetch, if any. It is a detached Task
    /// (created inside load), so the enclosing .task cannot cancel it —
    /// setQuery cancels it explicitly, and cancelPendingWork cancels it
    /// when the page goes away.
    private var suggestionsTask: Task<Void, Never>?
    /// Whether a suggestions fetch is actually running. The stored task
    /// alone cannot tell that (a completed task still sits in the var
    /// until it is replaced), and cancelPendingWork must only reset
    /// suggestionsQuery when a fetch was really in flight — otherwise
    /// every detail-page visit would cause a spurious refetch.
    private var suggestionsFetchInFlight = false
    /// The in-flight one-shot load started from onSubmit / runSearch.
    /// Structured .task loads are not stored here (SwiftUI cancels those
    /// itself); this one exists so leaving the page can cancel a submit
    /// that is still running.
    private var loadTask: Task<Void, Never>?
    /// The pending debounced re-query from typing. Stored so a new
    /// keystroke cancels the previous sleep instead of leaving it to
    /// fire on a stale value — and so leaving the page cancels it outright.
    private var debounceTask: Task<Void, Never>?

    /// Last snapshot per kind, so a scope switch re-derives the shown
    /// lists without refetching. Set by applySnapshot; cleared by setQuery.
    private var songSnapshot: AggregateSearchEngine<Track>.Snapshot?
    private var artistSnapshot: AggregateSearchEngine<ArtistSummary>.Snapshot?
    private var albumSnapshot: AggregateSearchEngine<AlbumSummary>.Snapshot?
    private var playlistSnapshot: AggregateSearchEngine<PlaylistSummary>.Snapshot?
    /// Kinds whose engine still has a platform in flight.
    private var settlingKinds: Set<LoadKind> = []
    /// Per-kind failures; failedProviders is their union.
    private var failedByKind: [LoadKind: Set<MusicProvider>] = [:]

    private enum LoadKind: Hashable { case songs, artists, albums, playlists }

    /// Whether the 综合 tab has nothing to show: all four lanes empty.
    /// (Was songs + artists only — an albums-only or playlists-only
    /// result showed the "没有找到相关结果" empty state under its own
    /// shelf, and kept the suggestion rows visible over real results.)
    /// nonisolated because it touches no actor state — a test must be
    /// able to call it without hopping to the main actor.
    static nonisolated func allTabIsEmpty(songs: [Track], artists: [ArtistSummary], albums: [AlbumSummary], playlists: [PlaylistSummary]) -> Bool {
        songs.isEmpty && artists.isEmpty && albums.isEmpty && playlists.isEmpty
    }

    var isLoading: Bool { !loadingTabs.isEmpty }

    init(query: String) {
        self.query = query
        // A query this page was opened with (macOS toolbar submit) is a
        // submitted search too.
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            SearchHistory.shared.record(query)
        }
    }

    /// A submitted search: record it, then run it like setQuery + load.
    func submit(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        SearchHistory.shared.record(trimmed)
        setQuery(trimmed)
    }

    func setQuery(_ newQuery: String, force: Bool = false) {
        guard force || newQuery != query else { return }
        query = newQuery
        generation &+= 1
        // The old query's detached work is useless now: cancel the
        // suggestions fetch and any one-shot submit load still running.
        // The debounce task is deliberately NOT cancelled here — the
        // debounce itself calls setQuery, and cancelling it mid-flight
        // would fail-mark the tab its own load is about to fill.
        suggestionsTask?.cancel()
        suggestionsTask = nil
        suggestionsFetchInFlight = false
        loadTask?.cancel()
        loadTask = nil
        loadedTabs.removeAll()
        loadingTabs.removeAll()
        failedTabs.removeAll()
        suggestions = []
        suggestionsQuery = ""
        songs = []
        artists = []
        albums = []
        playlists = []
        songVersions = [:]
        artistVersions = [:]
        albumVersions = [:]
        playlistProviders = [:]
        failedProviders = []
        failedByKind.removeAll()
        isSettling = false
        settlingKinds.removeAll()
        songSnapshot = nil
        artistSnapshot = nil
        albumSnapshot = nil
        playlistSnapshot = nil
    }

    /// Cancel the detached work the view's .task lifecycle cannot reach
    /// (suggestions fetch, one-shot submit load, debounce sleep). Called
    /// from the view's onDisappear, so leaving the page never leaves a
    /// request running for a page that is gone. A cancelled in-flight
    /// suggestions fetch resets suggestionsQuery, so the next load
    /// refetches them (load checks suggestions before its loadedTabs
    /// early-return); a completed fetch is untouched, so pushing a detail
    /// page and coming back does not cause a spurious refetch.
    func cancelPendingWork() {
        if suggestionsFetchInFlight { suggestionsQuery = "" }
        suggestionsTask?.cancel()
        suggestionsTask = nil
        suggestionsFetchInFlight = false
        loadTask?.cancel()
        loadTask = nil
        debounceTask?.cancel()
        debounceTask = nil
    }

    /// Typing debounce: wait 400ms of quiet, then run the query. Each
    /// keystroke cancels the previous sleep, so at most one sleep is ever
    /// pending. The sleep's CancellationError is swallowed by try?, so
    /// the isCancelled check after it is what actually stops a cancelled
    /// task from firing.
    func scheduleDebouncedSearch(_ query: String) {
        debounceTask?.cancel()
        // Weak self: the task is stored on the model, so a strong capture
        // would be a retain cycle (model -> task -> model) that outlives
        // the page. If the model is gone, the search is gone with it.
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            setQuery(query)
            await load(tab: tab)
        }
    }

    /// One-shot load from onSubmit / a chip tap. Stored so a later
    /// submit supersedes it (cancel + replace) and leaving the page can
    /// cancel it; the .task(id:) loads are not routed through here
    /// (SwiftUI cancels those itself).
    func startLoad(tab: Tab) {
        loadTask?.cancel()
        // Weak self: the task is stored on the model, so a strong capture
        // would be a retain cycle (model -> task -> model).
        loadTask = Task { [weak self] in
            guard let self else { return }
            await load(tab: tab)
        }
    }

    /// One-shot retry from the error row. Same stored-task treatment as
    /// startLoad, so leaving the page cancels a retry in flight.
    func startRetry(tab: Tab) {
        loadTask?.cancel()
        // Weak self: same retain-cycle reason as startLoad.
        loadTask = Task { [weak self] in
            guard let self else { return }
            await retry(tab: tab)
        }
    }

    /// Provider switched while the page is open. Merged results span
    /// all five platforms, so they stay on screen: clearing them would
    /// re-fetch every lane for a change that does not affect them.
    /// Only the suggestions are current-platform, so they refetch for
    /// the new platform on the next load (the suggestions check in
    /// load runs before the loadedTabs early-return).
    ///
    /// The .task(id: authenticationKey) that calls this re-runs on every
    /// appear, not only when the provider changes — so a same-key call
    /// must be a no-op. It used to clear every result and re-fetch them
    /// on every return to the page, which made the whole page jump.
    func reloadForProviderChange() {
        let key = MusicProviderContext.shared.authenticationKey
        guard key != authKeyForResults else { return }
        authKeyForResults = key
        if !Self.supports(tab, provider: MusicProviderContext.shared.current) {
            tab = .all
        }
        suggestionsQuery = ""
        suggestions = []
    }

    /// 当前平台支不支持这个 tab（SearchViewModel.supports）。
    /// nonisolated because it touches no actor state — a test must be
    /// able to call it without hopping to the main actor.
    static nonisolated func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    /// One platform's song batch for a merged search: its own real
    /// search API, nothing else's. NetEase goes through searchNetease
    /// (the dispatching search would follow the current platform);
    /// QQ / Kugou / Qishui / Bodian go through their own song search
    /// and the shared register step, exactly as the single-platform
    /// search does — so each returned Track carries its own platform
    /// handles and plays through its own platform. Qishui has no own
    /// platform object: its search IS the name search, anonymous
    /// (signedPCRequest, no login cookie needed). Bodian's search is
    /// anonymous too (uid -1, no token).
    private func providerSongs(provider: MusicProvider, keyword: String, limit: Int) async throws -> [Track] {
        switch provider {
        case .netease:
            return try await MusicAPI.searchNetease(keyword, type: .songs, limit: limit, offset: 0).songs ?? []
        case .qq:
            return try await PlatformMusicAPI.shared.tracks(QQMusicAPI.shared.searchSongs(keyword: keyword, limit: limit, offset: 0))
        case .kugou:
            return try await PlatformMusicAPI.shared.tracks(KugouMusicAPI.shared.searchSongs(keyword: keyword, limit: limit))
        case .qishui:
            return try await PlatformMusicAPI.shared.tracks(QishuiMusicAPI.shared.search(keyword: keyword, type: .songs, limit: limit, offset: 0).songs)
        case .bodian:
            return try await PlatformMusicAPI.shared.tracks(BodianMusicAPI.shared.searchSongs(keyword: keyword, limit: limit, offset: 0).songs)
        }
    }

    /// One platform's fetch with a 5s cap for every platform except
    /// NetEase (the old single-platform search capped non-NetEase
    /// searches the same way): a slow platform fails its own batch
    /// instead of holding the page. NetEase keeps its existing
    /// uncapped behavior. A timeout throws, so the platform lands in
    /// failedProviders instead of silently dropping its batch.
    private func cappedFetch<T>(_ provider: MusicProvider, _ work: @Sendable @escaping () async throws -> T) async throws -> T {
        guard provider != .netease else { return try await work() }
        let outcome = await withTaskGroup(of: Result<T, Error>?.self) { group in
            group.addTask {
                do { return .success(try await work()) } catch { return .failure(error) }
            }
            group.addTask {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return nil }
                return .failure(AggregateSearchError.providerTimeout(provider))
            }
            guard let first = await group.next() ?? nil else {
                return Result<T, Error>.failure(CancellationError())
            }
            group.cancelAll()
            return first
        }
        return try outcome.get()
    }

    /// One platform's search, routed by provider instead of the current
    /// platform: NetEase through searchNetease, the rest through the
    /// parameterized platform search.
    private func providerSearch(provider: MusicProvider, keyword: String, type: MusicAPI.SearchType,
                                limit: Int) async throws -> MusicAPI.SearchResult {
        if provider == .netease {
            return try await MusicAPI.searchNetease(keyword, type: type, limit: limit, offset: 0)
        }
        return try await PlatformMusicAPI.shared.search(provider: provider, keyword: keyword,
                                                        type: type, limit: limit, offset: 0)
    }

    /// Merged song search: all five platforms in parallel through the
    /// aggregate engine (strict identity + RRF order + 2.5s grace), each
    /// flush published into `songs` the moment it lands, so the first
    /// result does not wait for the slowest platform. Throws when all
    /// five platforms failed: a single timed-out platform is not a page
    /// failure, but all five failing is. Returns the merged list
    /// (empty when every platform returned no matches — that is an
    /// empty result, not a failure).
    private func loadMergedSongs(keyword: String, limitPerPlatform: Int, requestGeneration: Int) async throws -> [Track] {
        let engine = AggregateSearchEngine<Track>(
            providers: MergedSearch.providerPriority.filter { Self.supports(.songs, provider: $0) },
            pageSize: limitPerPlatform,
            mergesWithinProvider: true,
            identity: SearchIdentity.song,
            prefers: { _ in true },
            fetch: { [weak self] provider, limit, _ in
                guard let self else { throw CancellationError() }
                let songs = try await self.cappedFetch(provider) {
                    try await self.providerSongs(provider: provider, keyword: keyword, limit: limit)
                }
                return (songs, nil)
            })
        engine.onSnapshot = { [weak self] snapshot in
            guard let self, generation == requestGeneration else { return }
            self.applySongsSnapshot(snapshot)
        }
        let groups = try await engine.run()
        guard generation == requestGeneration else { return [] }
        return groups.map(\.representative)
    }

    /// Merged artist search: same engine shape as songs, but a
    /// platform's second namesake never merges into an existing group,
    /// and a copy with a cover is preferred as the shown one.
    private func loadMergedArtists(keyword: String, limitPerPlatform: Int, requestGeneration: Int) async throws -> [ArtistSummary] {
        let engine = AggregateSearchEngine<ArtistSummary>(
            providers: MergedSearch.providerPriority.filter { Self.supports(.artists, provider: $0) },
            pageSize: limitPerPlatform,
            identity: SearchIdentity.artist,
            prefers: { !($0.picUrl?.isEmpty ?? true) },
            fetch: { [weak self] provider, limit, _ in
                guard let self else { throw CancellationError() }
                let result = try await self.cappedFetch(provider) {
                    try await self.providerSearch(provider: provider, keyword: keyword, type: .artists, limit: limit)
                }
                return (result.artists ?? [], result.artistCount)
            })
        engine.onSnapshot = { [weak self] snapshot in
            guard let self, generation == requestGeneration else { return }
            self.applyArtistsSnapshot(snapshot)
        }
        let groups = try await engine.run()
        guard generation == requestGeneration else { return [] }
        return groups.map(\.representative)
    }

    /// Merged album search: same engine shape as artists.
    private func loadMergedAlbums(keyword: String, limitPerPlatform: Int, requestGeneration: Int) async throws -> [AlbumSummary] {
        let engine = AggregateSearchEngine<AlbumSummary>(
            providers: MergedSearch.providerPriority.filter { Self.supports(.albums, provider: $0) },
            pageSize: limitPerPlatform,
            identity: SearchIdentity.album,
            prefers: { !($0.picUrl?.isEmpty ?? true) },
            fetch: { [weak self] provider, limit, _ in
                guard let self else { throw CancellationError() }
                let result = try await self.cappedFetch(provider) {
                    try await self.providerSearch(provider: provider, keyword: keyword, type: .albums, limit: limit)
                }
                return (result.albums ?? [], result.albumCount)
            })
        engine.onSnapshot = { [weak self] snapshot in
            guard let self, generation == requestGeneration else { return }
            self.applyAlbumsSnapshot(snapshot)
        }
        let groups = try await engine.run()
        guard generation == requestGeneration else { return [] }
        return groups.map(\.representative)
    }

    /// Playlist search across all five platforms: playlists belong to
    /// the users of one platform, so equal names mean nothing — the
    /// engine runs with no identity, every playlist its own group,
    /// ordered by reciprocal-rank fusion across the platforms.
    private func loadMergedPlaylists(keyword: String, limitPerPlatform: Int, requestGeneration: Int) async throws -> [PlaylistSummary] {
        let engine = AggregateSearchEngine<PlaylistSummary>(
            providers: MergedSearch.providerPriority.filter { Self.supports(.playlists, provider: $0) },
            pageSize: limitPerPlatform,
            identity: { _ in nil },
            prefers: { _ in true },
            fetch: { [weak self] provider, limit, _ in
                guard let self else { throw CancellationError() }
                let result = try await self.cappedFetch(provider) {
                    try await self.providerSearch(provider: provider, keyword: keyword, type: .playlists, limit: limit)
                }
                return (result.playlists ?? [], result.playlistCount)
            })
        engine.onSnapshot = { [weak self] snapshot in
            guard let self, generation == requestGeneration else { return }
            self.applyPlaylistsSnapshot(snapshot)
        }
        let groups = try await engine.run()
        guard generation == requestGeneration else { return [] }
        return groups.map(\.representative)
    }

    /// The shown list for a kind under the current scope: the merged
    /// representatives for the all-platforms scope, one platform's raw
    /// list in its own rank order for a platform scope.
    private func scopedList<Item>(groups: [AggregateSearchEngine<Item>.Group],
                                  perProvider: [MusicProvider: [Item]]) -> [Item] {
        switch scope {
        case .all: return groups.map(\.representative)
        case .provider(let provider): return perProvider[provider] ?? []
        }
    }

    /// Re-derive every shown list from the last snapshots when the
    /// scope changes: no refetch, the engines keep running and their
    /// next snapshots re-derive with the new scope.
    private func applyScope() {
        if let snapshot = songSnapshot { applySongsSnapshot(snapshot) }
        if let snapshot = artistSnapshot { applyArtistsSnapshot(snapshot) }
        if let snapshot = albumSnapshot { applyAlbumsSnapshot(snapshot) }
        if let snapshot = playlistSnapshot { applyPlaylistsSnapshot(snapshot) }
    }

    /// One kind's failure + settling bookkeeping, shared by the four
    /// apply*Snapshot methods: the published failedProviders is the
    /// union across kinds, isSettling is true while any kind settles.
    private func applyKindState(kind: LoadKind, failed: Set<MusicProvider>, settling: Bool) {
        failedByKind[kind] = failed
        failedProviders = Set(failedByKind.values.flatMap { $0 })
        if settling { settlingKinds.insert(kind) } else { settlingKinds.remove(kind) }
        isSettling = !settlingKinds.isEmpty
    }

    private func applySongsSnapshot(_ snapshot: AggregateSearchEngine<Track>.Snapshot) {
        songSnapshot = snapshot
        songs = scopedList(groups: snapshot.groups, perProvider: snapshot.perProvider)
        songVersions = Dictionary(
            snapshot.groups.flatMap { group in group.hits.map { ($0.item.id, group.versions) } },
            uniquingKeysWith: { first, _ in first })
        applyKindState(kind: .songs, failed: snapshot.failedProviders, settling: snapshot.isSettling)
    }

    private func applyArtistsSnapshot(_ snapshot: AggregateSearchEngine<ArtistSummary>.Snapshot) {
        artistSnapshot = snapshot
        artists = scopedList(groups: snapshot.groups, perProvider: snapshot.perProvider)
        artistVersions = Dictionary(
            snapshot.groups.flatMap { group in group.hits.map { ($0.item.id, group.versions) } },
            uniquingKeysWith: { first, _ in first })
        applyKindState(kind: .artists, failed: snapshot.failedProviders, settling: snapshot.isSettling)
    }

    private func applyAlbumsSnapshot(_ snapshot: AggregateSearchEngine<AlbumSummary>.Snapshot) {
        albumSnapshot = snapshot
        albums = scopedList(groups: snapshot.groups, perProvider: snapshot.perProvider)
        albumVersions = Dictionary(
            snapshot.groups.flatMap { group in group.hits.map { ($0.item.id, group.versions) } },
            uniquingKeysWith: { first, _ in first })
        applyKindState(kind: .albums, failed: snapshot.failedProviders, settling: snapshot.isSettling)
    }

    private func applyPlaylistsSnapshot(_ snapshot: AggregateSearchEngine<PlaylistSummary>.Snapshot) {
        playlistSnapshot = snapshot
        playlists = scopedList(groups: snapshot.groups, perProvider: snapshot.perProvider)
        playlistProviders = Dictionary(
            snapshot.perProvider.flatMap { provider, items in items.map { ($0.id, provider) } },
            uniquingKeysWith: { first, _ in first })
        applyKindState(kind: .playlists, failed: snapshot.failedProviders, settling: snapshot.isSettling)
    }

    /// Suggestion rows for a query, from the current platform's real
    /// suggestion endpoint. Qishui / Bodian have no verified callable
    /// suggestion endpoint in Core (their catalog names are unimplemented,
    /// and live probes return parameter errors), so they return no rows
    /// instead of invented ones.
    private static func fetchSuggestions(for keyword: String) async -> [SearchSuggestion] {
        switch MusicProviderContext.shared.current {
        case .netease:
            guard let body = try? await MusicAPI.searchSuggest(keyword) else { return [] }
            var rows: [SearchSuggestion] = []
            for track in (body.songs ?? []).prefix(4) {
                rows.append(SearchSuggestion(id: "song:\(track.id)", title: track.name,
                                             subtitle: track.artistNames.isEmpty ? nil : track.artistNames,
                                             kind: .song, coverURL: track.album.picUrl?.resizedImageURL(96)))
            }
            for artist in (body.artists ?? []).prefix(2) {
                rows.append(SearchSuggestion(id: "artist:\(artist.id)", title: artist.name,
                                             subtitle: String(localized: "歌手"), kind: .artist,
                                             coverURL: artist.picUrl?.resizedImageURL(96)))
            }
            for album in (body.albums ?? []).prefix(2) {
                rows.append(SearchSuggestion(id: "album:\(album.id)", title: album.name,
                                             subtitle: album.artistName, kind: .album,
                                             coverURL: album.picUrl?.resizedImageURL(96)))
            }
            return rows
        case .qq:
            guard let keywords = try? await QQMusicAPI.shared.searchSuggestions(keyword: keyword) else { return [] }
            return Array(keywords.prefix(8)).map {
                SearchSuggestion(id: "keyword:\($0)", title: $0, subtitle: nil, kind: .keyword, coverURL: nil)
            }
        case .kugou:
            guard let keywords = try? await KugouMusicAPI.shared.searchSuggestions(keyword: keyword) else { return [] }
            return Array(keywords.prefix(8)).map {
                SearchSuggestion(id: "keyword:\($0)", title: $0, subtitle: nil, kind: .keyword, coverURL: nil)
            }
        case .qishui, .bodian:
            return []
        }
    }

    /// QQ hot search (GetHotkeyForQQMusicMobile, top 10). Other platforms
    /// have no callable hot-search endpoint in Core, so the section stays
    /// hidden there instead of showing invented words. A failed fetch
    /// leaves the list empty — the section hides, no error row for an
    /// auxiliary block.
    func loadHotWordsIfNeeded() async {
        guard MusicProviderContext.shared.current == .qq else {
            hotWords = []
            return
        }
        guard hotWords.isEmpty else { return }
        hotWords = (try? await QQMusicAPI.shared.hotKeys(limit: 10)) ?? []
    }

    /// Retry a failed tab: clear the failure flag first so the spinner
    /// shows during the retry, then walk the normal load path. Also
    /// drops the tab from loadedTabs so a partial failure (some
    /// platforms failed, results on screen) retries too — the engines
    /// are rebuilt fresh and their first snapshots replace the lists.
    /// Old results stay visible until the new snapshots land.
    func retry(tab: Tab) async {
        failedTabs.remove(tab)
        loadedTabs.remove(tab)
        failedByKind.removeAll()
        failedProviders = []
        settlingKinds.removeAll()
        isSettling = false
        await load(tab: tab)
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let requestGeneration = generation

        // Suggestions are query-scoped, not tab-scoped: fetch once per
        // query (tab switches reuse them) and show them while this tab
        // has no results yet — during load, on failure, or settled-empty.
        // This check runs before the loadedTabs early-return, so coming
        // back to the page refetches suggestions that cancelPendingWork
        // cancelled while away, without reloading the lanes.
        if suggestionsQuery != trimmed {
            suggestionsQuery = trimmed
            suggestionsFetchInFlight = true
            // Weak self: the task is stored on the model, so a strong
            // capture would be a retain cycle (model -> task -> model).
            // If the model is gone, the suggestions are gone with it.
            suggestionsTask = Task { [weak self] in
                let fetched = await Self.fetchSuggestions(for: trimmed)
                // A cancelled task still runs its post-await code (try?
                // swallows the CancellationError), so the isCancelled
                // check is what keeps a cancelled fetch from wiping the
                // bookkeeping of the fetch that replaced it.
                guard let self, !Task.isCancelled, generation == requestGeneration else { return }
                suggestions = fetched
                suggestionsFetchInFlight = false
                suggestionsTask = nil
            }
        }

        guard !loadedTabs.contains(tab) else { return }
        loadedTabs.insert(tab)
        loadingTabs.insert(tab)
        defer {
            if generation == requestGeneration { loadingTabs.remove(tab) }
        }

        // A failed request leaves the tab unloaded so submitting again retries
        // instead of keeping an empty result for this query.
        switch tab {
        case .all:
            // Each lane publishes the moment it lands: a fast songs
            // result must not wait for the 5s-capped playlists lane.
            var anyLaneFailed = false
            await withTaskGroup(of: Bool.self) { group in
                // Merged lanes: all five platforms in parallel through
                // the aggregate engine; each flush publishes into the
                // lane's list on arrival. A lane only reports success
                // or failure here — its list is already published, so
                // a failed lane must not clear the other lanes'
                // results. Cancellation is not a failure.
                group.addTask {
                    do {
                        _ = try await self.loadMergedSongs(keyword: trimmed, limitPerPlatform: 12, requestGeneration: requestGeneration)
                        return true
                    } catch is CancellationError { return true } catch { return false }
                }
                group.addTask {
                    do {
                        _ = try await self.loadMergedArtists(keyword: trimmed, limitPerPlatform: 10, requestGeneration: requestGeneration)
                        return true
                    } catch is CancellationError { return true } catch { return false }
                }
                group.addTask {
                    do {
                        _ = try await self.loadMergedAlbums(keyword: trimmed, limitPerPlatform: 10, requestGeneration: requestGeneration)
                        return true
                    } catch is CancellationError { return true } catch { return false }
                }
                group.addTask {
                    do {
                        _ = try await self.loadMergedPlaylists(keyword: trimmed, limitPerPlatform: 10, requestGeneration: requestGeneration)
                        return true
                    } catch is CancellationError { return true } catch { return false }
                }
                for await ok in group {
                    guard generation == requestGeneration else {
                        group.cancelAll()
                        return
                    }
                    if !ok { anyLaneFailed = true }
                }
            }
            guard generation == requestGeneration else { return }
            if anyLaneFailed {
                loadedTabs.remove(tab)
                failedTabs.insert(tab)
            } else {
                failedTabs.remove(tab)
            }
        case .songs:
            // Merged across all five platforms (30 each). A single
            // platform failing is not a page failure; all five
            // failing is (retryable via the error row). Empty is an
            // empty result, not a failure.
            do {
                _ = try await loadMergedSongs(keyword: trimmed, limitPerPlatform: 30, requestGeneration: requestGeneration)
                guard generation == requestGeneration else { return }
                failedTabs.remove(tab)
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                loadedTabs.remove(tab)
                failedTabs.insert(tab)
            }
        case .artists:
            do {
                _ = try await loadMergedArtists(keyword: trimmed, limitPerPlatform: 50, requestGeneration: requestGeneration)
                guard generation == requestGeneration else { return }
                failedTabs.remove(tab)
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                loadedTabs.remove(tab)
                failedTabs.insert(tab)
            }
        case .albums:
            do {
                _ = try await loadMergedAlbums(keyword: trimmed, limitPerPlatform: 50, requestGeneration: requestGeneration)
                guard generation == requestGeneration else { return }
                failedTabs.remove(tab)
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                loadedTabs.remove(tab)
                failedTabs.insert(tab)
            }
        case .playlists:
            do {
                _ = try await loadMergedPlaylists(keyword: trimmed, limitPerPlatform: 50, requestGeneration: requestGeneration)
                guard generation == requestGeneration else { return }
                failedTabs.remove(tab)
            } catch is CancellationError {
                return
            } catch {
                guard generation == requestGeneration else { return }
                loadedTabs.remove(tab)
                failedTabs.insert(tab)
            }
        }
    }
}

/// Search-only section metrics (W4 visual leg): section gaps come from
/// the shared `Theme.Layout.sectionSpacing` (28pt iOS / 34pt macOS).
/// Cover-shelf row for 17pt card titles: 218pt (`searchCoverShelfHeight`),
/// the same height the home shelves use; the 224pt value was sized for
/// the old 20pt titles. macOS mirrors home (226).
#if os(iOS)
private let searchCoverShelfHeight: CGFloat = 218
#else
private let searchCoverShelfHeight: CGFloat = 226
#endif

struct SearchView: View {
    @StateObject private var model: SearchViewModel
    @StateObject private var history = SearchHistory.shared
    @State private var searchText: String = ""
    /// Scroll position for the outer ScrollView (pop-back jump):
    /// returning from an artist / album / playlist detail, the page
    /// first landed ~118pt too far down and ~0.3s later snapped back.
    /// The `.scrollPosition` anchor (build 6) did not hold on device,
    /// so the page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper. Only the mixed-results ScrollView carries
    /// it; the songs lane is a TrackListScrollView (its own keeper) and
    /// songs never push a detail anyway. Tapping a song plays it.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()
    /// Suggestion-row artwork, deliberately larger than the 52pt TrackRow
    /// artwork (TrackList.swift) so suggestion rows read at a glance.
    @ScaledMetric(relativeTo: .body) private var suggestionArtworkSize: CGFloat = 56
    @Environment(\.openDestination) private var openDestination

    init(query: String) {
        _model = StateObject(wrappedValue: SearchViewModel(query: query))
        _searchText = State(initialValue: query)
    }

    /// Run a search from a chip (history or hot word): show it in the field,
    /// record it, and load.
    private func runSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchText = trimmed
        model.submit(trimmed)
        model.startLoad(tab: model.tab)
    }

    var body: some View {
        searchContent
        #if os(iOS)
        // iPad enters SearchView from the sidebar, where the desktop window
        // toolbar search field is unavailable. On macOS, MainWindow owns the
        // only search field and navigates here with its submitted query.
        // Keep the field pinned under the title. The default drawer collapses
        // until the page scrolls, and the empty search page has nothing to
        // scroll, so the field stayed hidden on the iPhone Search tab.
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索歌曲、歌手、专辑、歌单"
        )
        .onSubmit(of: .search) {
            model.submit(searchText)
            model.startLoad(tab: model.tab)
        }
        .onChange(of: searchText) { newValue in
            // Debounce-then-clear: the old results stay visible while the
            // user is still typing, and are cleared only when the debounced
            // load actually starts (setQuery clears them). The debounce
            // lives on the model so a new keystroke — or leaving the page
            // — cancels the pending sleep instead of leaving a detached
            // Task to fire on a stale value.
            model.scheduleDebouncedSearch(newValue)
        }
        #endif
        // No system title on iOS: the 34pt in-content title above is the
        // page title (same as home — the small nav title plus the big
        // in-content title showed the name twice at rest). macOS keeps
        // the title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("搜索")
        #endif
        .task(id: model.tab) {
            await model.load(tab: model.tab)
        }
        .task(id: MusicProviderContext.shared.authenticationKey) {
            // Provider switched: re-run the same query on the new
            // platform instead of leaving the old platform's results
            // on screen. (The hot-words task below only lives in the
            // empty-search tree, so it cannot do this.)
            model.reloadForProviderChange()
            await model.load(tab: model.tab)
        }
        // The .task loads above are cancelled by SwiftUI when the page
        // goes away; the detached work (suggestions fetch, one-shot
        // submit load, debounce sleep) is not — cancel it explicitly
        // so leaving the page leaves no request running for it.
        .onDisappear {
            model.cancelPendingWork()
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        #if os(macOS)
        if model.tab == .songs, !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            // Header→rows and rows→footer gaps are section gaps
            // (34pt macOS), not the 20pt default.
            TrackListScrollView(trackIDs: model.songs.map(\.id), spacing: Theme.Layout.sectionSpacing) {
                VStack(spacing: Theme.Layout.sectionSpacing) {
                    tabPicker
                    scopePicker
                    suggestionSection
                    if model.isLoading && currentEmpty {
                        SongRowsSkeleton(rows: 4)
                    } else if model.failedTabs.contains(model.tab) && currentEmpty {
                        ErrorStateView(message: String(localized: "网络连接失败")) {
                            model.startRetry(tab: model.tab)
                        }
                        .frame(minHeight: 300)
                    } else if model.songs.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                            .frame(minHeight: 300)
                    }
                }
            } rows: { layout in
                TrackListView(tracks: model.songs, layout: layout, versions: model.songVersions)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            } footer: {
                resultsFootnote
                // 16pt below the spacer, the bottom breathing every
                // browsing page uses (rows→spacer gap is `spacing` above).
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        } else {
            mixedResults.clipped()
        }
        #else
        mixedResults
        #endif
    }

    private var mixedResults: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader), under the pinned search field.
                PageTitleHeader(title: "搜索")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    tabPicker
                    scopePicker

                    suggestionSection

                    if model.isLoading && currentEmpty {
                        loadingSkeleton
                    } else if model.failedTabs.contains(model.tab) && currentEmpty {
                        ErrorStateView(message: String(localized: "网络连接失败")) {
                            model.startRetry(tab: model.tab)
                        }
                        .frame(minHeight: 300)
                    } else {
                        tabContent
                        resultsFootnote
                    }
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
            // Same bottom breathing as the home page (contentInset − 8
            // below the clearance spacer).
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
    }

    private var tabPicker: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases.filter { SearchViewModel.supports($0, provider: MusicProviderContext.shared.current) }) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        #if os(macOS)
        // iOS drops this: the in-content "搜索" title header above
        // carries the page-top padding there.
        .padding(.top, Theme.Layout.pageTopPadding)
        #endif
    }

    /// Platform scope: all five merged, or one platform's raw list.
    /// The kind picker above is the primary dimension (large); this
    /// one is secondary (regular size), so the two stacked segmented
    /// controls do not compete. Shown only with a query: an empty
    /// search has no results to scope.
    private var scopePicker: some View {
        Picker("", selection: $model.scope) {
            Text("全部").tag(SearchViewModel.Scope.all)
            ForEach(MergedSearch.providerPriority, id: \.self) { provider in
                Text(provider.shortName).tag(SearchViewModel.Scope.provider(provider))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// Failed providers in platform order, for the footnote below.
    private var failedProviderNames: String {
        MergedSearch.providerPriority.filter { model.failedProviders.contains($0) }
            .map(\.shortName).joined(separator: "、")
    }

    /// Footnote under the results: more results still arriving, or a
    /// partial failure with the platforms that missed and a retry.
    /// Hidden while the tab has nothing yet (the skeleton and the
    /// error row cover those states).
    @ViewBuilder
    private var resultsFootnote: some View {
        if !currentEmpty {
            if model.isSettling {
                Text("更多结果加载中…")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if !model.failedProviders.isEmpty {
                HStack(spacing: Theme.Spacing.control) {
                    Text("部分平台结果未能加载（\(failedProviderNames)）")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                    Button("重试") { model.startRetry(tab: model.tab) }
                        .font(Theme.Typography.secondary.weight(.semibold))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private var emptySearchPrompt: some View {
        // History block / hot search / bare empty state are sections of
        // this page, so they sit 28pt apart like every other section
        // (was Theme.Spacing.group, 24pt).
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            if !history.records.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    HStack {
                        SectionHeader(title: "搜索记录", largeTitle: true)
                        Button("清除") { history.clear() }
                            .font(Theme.Typography.body.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Spacing.control) {
                            // The spacer compensates the 12pt HStack spacing
                            // so the first chip lands on the 24pt line, like
                            // the Explore chips (12 + 12) and the home
                            // region chips (16 + 8).
                            Spacer().frame(width: Theme.Layout.contentInset - Theme.Spacing.control)
                            ForEach(history.records, id: \.self) { record in
                                HistoryChip(record: record,
                                            onSearch: { runSearch(record) },
                                            onDelete: {
                                                withAnimation(AppAnimation.quick) { history.remove(record) }
                                            })
                            }
                            Spacer().frame(width: Theme.Layout.contentInset - Theme.Spacing.control)
                        }
                        .padding(.vertical, Theme.Spacing.small)
                    }
                    .shelfEdgeClip()
                }
            }
            if MusicProviderContext.shared.current == .qq, !model.hotWords.isEmpty {
                hotSearchSection
            }
            if history.records.isEmpty
                && (MusicProviderContext.shared.current != .qq || model.hotWords.isEmpty) {
                // Bare empty state: no slogan, no hint. The search field
                // above is the affordance; recents appear here once they exist.
                EmptyStateView(icon: "magnifyingglass", title: "搜索")
                    .frame(minHeight: 300)
                    .padding(.horizontal, Theme.Layout.emptyStateInset)
            }
        }
        #if os(macOS)
        // iOS drops this: the in-content "搜索" title header above
        // carries the page-top padding there.
        .padding(.top, Theme.Layout.pageTopPadding)
        #endif
        .task(id: MusicProviderContext.shared.authenticationKey) {
            await model.loadHotWordsIfNeeded()
        }
    }

    /// QQ hot search: a numbered list (Apple Music trending style), one
    /// row per word. Only rendered for QQ with a loaded list — every other
    /// platform has no real hot-search endpoint, so no block at all.
    private var hotSearchSection: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "热门搜索", largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            VStack(spacing: 0) {
                ForEach(Array(model.hotWords.enumerated()), id: \.offset) { index, word in
                    Button { runSearch(word) } label: {
                        HStack(spacing: Theme.Spacing.control) {
                            Text("\(index + 1)")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, alignment: .leading)
                            Text(word)
                                .font(Theme.Typography.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.vertical, Theme.Spacing.control)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < model.hotWords.count - 1 {
                        Divider()
                            .padding(.leading, Theme.Layout.contentInset + 28 + Theme.Spacing.control)
                    }
                }
            }
        }
    }

    /// Suggestion rows for the current query, shown only while this tab
    /// has no results (loading, failed, or settled-empty). Tapping a row
    /// searches for its title. NetEase rows carry the entity's cover;
    /// QQ rows are plain keywords.
    private var suggestionSection: some View {
        Group {
            if !model.suggestions.isEmpty, currentEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "搜索建议", largeTitle: true)
                        .padding(.horizontal, Theme.Layout.contentInset)
                    VStack(spacing: 0) {
                        ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                            Button { runSearch(suggestion.title) } label: {
                                HStack(spacing: Theme.Spacing.control) {
                                    suggestionIcon(for: suggestion)
                                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                                        Text(suggestion.title)
                                            .font(Theme.Typography.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let subtitle = suggestion.subtitle, !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(Theme.Typography.secondary)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.vertical, Theme.Spacing.control)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if index < model.suggestions.count - 1 {
                                Divider()
                                    .padding(.leading, Theme.Layout.contentInset + suggestionArtworkSize + Theme.Spacing.control)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Loading skeleton mirroring the tab's content shape: song rows plus
    /// one cover shelf for 综合, song rows for 单曲, a card grid for
    /// 歌手 / 专辑 / 歌单. Shown only while the tab has nothing yet — the
    /// moment the first lane lands, currentEmpty turns false and real rows
    /// replace it. Reuses the Phase 1 / Phase 4 skeleton components
    /// (rows: 4 for a 300pt zone).
    @ViewBuilder
    private var loadingSkeleton: some View {
        switch model.tab {
        case .all:
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                SongRowsSkeleton(rows: 4)
                SkeletonShelf(cardSize: 160, rowHeight: Theme.Layout.coverShelfHeight, titleHeight: 28)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }
        case .songs:
            SongRowsSkeleton(rows: 4)
        case .artists, .albums, .playlists:
            CardGrid {
                ForEach(0..<6, id: \.self) { _ in SkeletonCardView() }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    @ViewBuilder
    private func suggestionIcon(for suggestion: SearchSuggestion) -> some View {
        switch suggestion.kind {
        case .keyword:
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .frame(width: suggestionArtworkSize, height: suggestionArtworkSize)
        case .artist:
            CachedAsyncImage(url: suggestion.coverURL)
                .frame(width: suggestionArtworkSize, height: suggestionArtworkSize)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        case .song, .album:
            CachedAsyncImage(url: suggestion.coverURL)
                .frame(width: suggestionArtworkSize, height: suggestionArtworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all: return SearchViewModel.allTabIsEmpty(songs: model.songs, artists: model.artists, albums: model.albums, playlists: model.playlists)
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    // No trailing closure with largeTitle: the action must
                    // be explicit (see the W1 memberwise-init lesson).
                    SectionHeader(title: "单曲", action: { model.tab = .songs }, largeTitle: true)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: Array(model.songs.prefix(6)), versions: model.songVersions)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { model.tab = .artists }, largeTitle: true, rowHeight: Theme.Layout.artistShelfHeight) {
                    artistCards(model.artists.prefix(8))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { model.tab = .albums }, largeTitle: true, rowHeight: searchCoverShelfHeight) {
                    albumCards(model.albums.prefix(8))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { model.tab = .playlists }, largeTitle: true, rowHeight: searchCoverShelfHeight) {
                    playlistCards(model.playlists.prefix(8))
                }
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            TrackListView(tracks: model.songs, versions: model.songVersions)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        case .artists:
            CardGrid {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            CardGrid {
                playlistCards(model.playlists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistCards(_ items: some Collection<ArtistSummary>) -> some View {
        ForEach(Array(items)) { artist in
            artistCard(artist)
        }
    }

    /// One artist card: tap navigates to the shown platform's artist
    /// page; long-press offers the same artist on the other platforms
    /// that have them (merged scope only — a card with one version
    /// gets no menu, so there is never an empty menu).
    @ViewBuilder
    private func artistCard(_ artist: ArtistSummary) -> some View {
        // Value-based link on the shared route: pushed pages get
        // the back row and navigation-path lifecycle handling.
        let link = NavigationLink(value: Destination.artist(artist.id, nil)) {
            VStack(spacing: 10) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: 128, height: 128)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(Theme.Typography.artistName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
        }
        .buttonStyle(.plain)
        let others = (model.artistVersions[artist.id] ?? []).filter { $0.item.id != artist.id }
        if others.isEmpty {
            link
        } else {
            link.contextMenu {
                ForEach(others, id: \.item.id) { hit in
                    Button("在\(hit.provider.name)中查看") {
                        openDestination(.artist(hit.item.id, nil))
                    }
                }
            }
        }
    }

    private func albumCards(_ items: some Collection<AlbumSummary>) -> some View {
        ForEach(Array(items)) { album in
            albumCard(album)
        }
    }

    /// One album card, with the same version menu as artist cards:
    /// long-press offers the same album on the other platforms.
    @ViewBuilder
    private func albumCard(_ album: AlbumSummary) -> some View {
        let link = NavigationLink(value: Destination.album(album.id, nil)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                titleFont: Theme.Typography.homeCardTitle
            )
        }
        .buttonStyle(.plain)
        let others = (model.albumVersions[album.id] ?? []).filter { $0.item.id != album.id }
        if others.isEmpty {
            link
        } else {
            link.contextMenu {
                ForEach(others, id: \.item.id) { hit in
                    Button("在\(hit.provider.name)中查看") {
                        openDestination(.album(hit.item.id, nil))
                    }
                }
            }
        }
    }

    /// In the merged scope, a playlist card's subtitle names its
    /// platform (playlists never merge, so the card needs its
    /// provenance visible). In a platform scope every card is the same
    /// platform, so no subtitle.
    private func playlistSubtitle(for playlist: PlaylistSummary) -> String? {
        guard model.scope == .all else { return nil }
        return model.playlistProviders[playlist.id]?.shortName
    }

    private func playlistCards(_ items: some Collection<PlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id, nil)) {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    subtitle: playlistSubtitle(for: playlist),
                    playCount: playlist.playCount,
                    titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                    titleFont: Theme.Typography.homeCardTitle
                )
            }
            .buttonStyle(.plain)
        }
    }
}

/// One history chip: tap the word to search again, tap × to delete
/// just that record. Two sibling buttons inside one capsule — never a
/// button inside a button — so each hit area is unambiguous.
///
/// The capsule metrics are HistoryChip's own (15pt semibold label,
/// 16pt horizontal / 10pt vertical padding, .primary 0.06 fill) — not
/// copied from ChipButtonStyle, which is smaller (12pt label, 12pt
/// horizontal / 6pt vertical padding): the chip is one capsule holding
/// two buttons, so the style itself cannot be applied to either button
/// alone. Known deviation: no 0.95 press scale (that feedback belongs
/// to a single Button).
private struct HistoryChip: View {
    let record: String
    let onSearch: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.tight) {
            Button(action: onSearch) { Text(record) }
                .buttonStyle(.plain)
            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除搜索记录 \(record)")
        }
        .font(.system(size: 15, weight: .semibold))
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, 10)
        .background(Capsule().fill(.primary.opacity(0.06)))
        .foregroundStyle(.primary)
    }
}
