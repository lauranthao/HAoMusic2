import SwiftUI

/// Search history: the user's own submitted queries, most-recent-first,
/// kept on device (UserDefaults, cap 10). Nothing leaves the device.
@MainActor
final class SearchHistory: ObservableObject {
    static let shared = SearchHistory()
    private static let storageKey = "search.history"
    private static let limit = 10

    @Published private(set) var records: [String] = []

    private init() {
        records = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
    }

    func record(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        records.removeAll { $0 == trimmed }
        records.insert(trimmed, at: 0)
        if records.count > Self.limit { records = Array(records.prefix(Self.limit)) }
        UserDefaults.standard.set(records, forKey: Self.storageKey)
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
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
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
        loadedTabs.removeAll()
        loadingTabs.removeAll()
        failedTabs.removeAll()
        suggestions = []
        suggestionsQuery = ""
        songs = []
        artists = []
        albums = []
        playlists = []
    }

    /// Provider switched while the page is open: re-run the same query
    /// against the new platform instead of leaving the old platform's
    /// results on screen. The search field text is untouched (the view
    /// owns it); the tab falls back to .all when the new platform does
    /// not support the old tab.
    func reloadForProviderChange() {
        if !Self.supports(tab, provider: MusicProviderContext.shared.current) {
            tab = .all
        }
        setQuery(query, force: true)
    }

    /// 当前平台支不支持这个 tab（SearchViewModel.supports）。
    static func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    /// 当前平台不支持的搜索类型直接返回空结果，绝不回落到别的平台。
    /// MusicAPI.search 已按当前平台分发（网易 / QQ / 酷狗 / 汽水 / 波点）。
    private func searchSupported(_ keyword: String, _ type: MusicAPI.SearchType, _ limit: Int, _ offset: Int) async throws -> MusicAPI.SearchResult {
        let feature: MusicServiceFeature
        switch type { case .songs: feature = .searchSongs; case .artists: feature = .searchArtists; case .albums: feature = .searchAlbums; case .playlists: feature = .searchPlaylists }
        guard MusicProviderContext.shared.current.supports(feature) else {
            return .init(songs: nil, albums: nil, artists: nil, playlists: nil, songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
        }
        return try await MusicAPI.search(keyword, type: type, limit: limit, offset: offset)
    }

    /// Lanes of the 综合 tab, so each publishes the moment it lands
    /// instead of waiting for the slowest lane.
    private enum AllSearchLane {
        case songs, artists, albums, playlists
    }

    /// 非网易的单平台搜索加 5 秒封顶：一个慢源不许拖住界面（原 QQ
    /// 搜索的做法）。网易保持原有行为，不加封顶。
    /// Both legs are children of one task group, so cancelling the
    /// enclosing .task (tab switch / page gone) cancels the search work
    /// with it instead of leaving a detached Task to run to completion.
    private func cappedSearch(_ keyword: String, _ type: MusicAPI.SearchType, _ limit: Int, _ offset: Int) async -> MusicAPI.SearchResult? {
        guard MusicProviderContext.shared.current != .netease else {
            return try? await searchSupported(keyword, type, limit, offset)
        }
        return await withTaskGroup(of: MusicAPI.SearchResult?.self) { group in
            group.addTask { try? await self.searchSupported(keyword, type, limit, offset) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Suggestion rows for a query, from the current platform's real
    /// suggestion endpoint. Kugou / Qishui / Bodian have no callable
    /// suggestion endpoint in Core (their catalog names are unimplemented),
    /// so they return no rows instead of invented ones.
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
        case .kugou, .qishui, .bodian:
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
    /// shows during the retry, then walk the normal load path.
    func retry(tab: Tab) async {
        failedTabs.remove(tab)
        await load(tab: tab)
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !loadedTabs.contains(tab) else { return }
        let requestGeneration = generation
        loadedTabs.insert(tab)
        loadingTabs.insert(tab)
        defer {
            if generation == requestGeneration { loadingTabs.remove(tab) }
        }

        // Suggestions are query-scoped, not tab-scoped: fetch once per
        // query (tab switches reuse them) and show them while this tab
        // has no results yet — during load, on failure, or settled-empty.
        if suggestionsQuery != trimmed {
            suggestionsQuery = trimmed
            Task {
                let fetched = await Self.fetchSuggestions(for: trimmed)
                guard generation == requestGeneration else { return }
                suggestions = fetched
            }
        }

        // A failed request leaves the tab unloaded so submitting again retries
        // instead of keeping an empty result for this query.
        switch tab {
        case .all:
            // Each lane publishes the moment it lands: a 300ms songs
            // result must not wait for the 5s-capped playlists lane.
            var anyLaneFailed = false
            await withTaskGroup(of: (AllSearchLane, MusicAPI.SearchResult?).self) { group in
                group.addTask { (AllSearchLane.songs, await self.cappedSearch(trimmed, .songs, 12, 0)) }
                group.addTask { (AllSearchLane.artists, await self.cappedSearch(trimmed, .artists, 10, 0)) }
                group.addTask { (AllSearchLane.albums, await self.cappedSearch(trimmed, .albums, 10, 0)) }
                group.addTask { (AllSearchLane.playlists, await self.cappedSearch(trimmed, .playlists, 10, 0)) }
                for await (lane, result) in group {
                    guard generation == requestGeneration else {
                        group.cancelAll()
                        return
                    }
                    if result == nil { anyLaneFailed = true }
                    switch lane {
                    case .songs: songs = result?.songs ?? []
                    case .artists: artists = result?.artists ?? []
                    case .albums: albums = result?.albums ?? []
                    case .playlists: playlists = result?.playlists ?? []
                    }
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
            let result = await cappedSearch(trimmed, .songs, 100, 0)
            guard generation == requestGeneration else { return }
            if let result { songs = result.songs ?? []; failedTabs.remove(tab) } else { loadedTabs.remove(tab); failedTabs.insert(tab) }
        case .artists:
            let result = await cappedSearch(trimmed, .artists, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { artists = result.artists ?? []; failedTabs.remove(tab) } else { loadedTabs.remove(tab); failedTabs.insert(tab) }
        case .albums:
            let result = await cappedSearch(trimmed, .albums, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { albums = result.albums ?? []; failedTabs.remove(tab) } else { loadedTabs.remove(tab); failedTabs.insert(tab) }
        case .playlists:
            let result = await cappedSearch(trimmed, .playlists, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { playlists = result.playlists ?? []; failedTabs.remove(tab) } else { loadedTabs.remove(tab); failedTabs.insert(tab) }
        }
    }
}

/// Search-only section metrics (W4 visual leg): section gaps come from
/// the shared `Theme.Layout.sectionSpacing` (28pt iOS / 34pt macOS).
/// Cover-shelf row for 17pt card titles: the same 218pt home
/// shelves use (`homeCoverShelfHeight`); the 224pt value was sized for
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
    /// Suggestion-row artwork, deliberately larger than the 52pt TrackRow
    /// artwork (TrackList.swift) so suggestion rows read at a glance.
    @ScaledMetric(relativeTo: .body) private var suggestionArtworkSize: CGFloat = 56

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
        Task { await model.load(tab: model.tab) }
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
            Task { await model.load(tab: model.tab) }
        }
        .onChange(of: searchText) { newValue in
            // Debounce-then-clear: the old results stay visible while the
            // user is still typing, and are cleared only when the debounced
            // load actually starts (setQuery clears them).
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if searchText == newValue {
                    model.setQuery(newValue)
                    await model.load(tab: model.tab)
                }
            }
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
                    suggestionSection
                    if model.isLoading && currentEmpty {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                    } else if model.failedTabs.contains(model.tab) && currentEmpty {
                        ErrorStateView(message: String(localized: "网络连接失败")) {
                            Task { await model.retry(tab: model.tab) }
                        }
                        .frame(minHeight: 300)
                    } else if model.songs.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                            .frame(minHeight: 300)
                    }
                }
            } rows: { layout in
                TrackListView(tracks: model.songs, layout: layout)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            } footer: {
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

                    suggestionSection

                    if model.isLoading && currentEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 300)
                    } else if model.failedTabs.contains(model.tab) && currentEmpty {
                        ErrorStateView(message: String(localized: "网络连接失败")) {
                            Task { await model.retry(tab: model.tab) }
                        }
                        .frame(minHeight: 300)
                    } else {
                        tabContent
                    }
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
            // Same bottom breathing as the home page (contentInset − 8
            // below the clearance spacer).
            .padding(.bottom, Theme.Layout.contentInset - 8)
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
        case .all: return model.songs.isEmpty && model.artists.isEmpty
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
                    TrackListView(tracks: Array(model.songs.prefix(6)))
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
            TrackListView(tracks: model.songs)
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
            // Value-based link on the shared route: pushed pages get
            // the back row and navigation-path lifecycle handling.
            NavigationLink(value: Destination.artist(artist.id)) {
                VStack(spacing: 10) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                    Text(artist.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func albumCards(_ items: some Collection<AlbumSummary>) -> some View {
        ForEach(Array(items)) { album in
            NavigationLink(value: Destination.album(album.id)) {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName,
                    titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                    titleFont: Theme.Typography.homeCardTitle
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func playlistCards(_ items: some Collection<PlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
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
