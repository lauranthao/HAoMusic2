// AggregateExplore.swift — the aggregate explore page's model: merged
// categories with alias normalization, per-category round-robin mixing,
// and the all-platform toplists shelf.
//
// (Phase 6, N5: the aggregate explore. Categories merge across the
// browsing providers in the user's platform order. Each alias is verified
// against the platform's own category list — the table only fires when a
// platform actually uses that name (Bodian's 动漫/电音/嘻哈/老歌 all fire;
// 国语 and 官方歌单 fire on QQ's server categories). Two names from one
// platform normalizing to the same title keep the first and record the
// drop on the category instead of silently dropping it. "全部" and
// "排行榜" do not merge: the former is a per-platform feed, the latter
// is the toplists shelf below.)
import Combine
import Foundation

/// One merged explore category: a title plus one feed per platform that
/// has it.
struct ExploreCategory: Hashable {
    let title: String
    var sources: [ExploreCategorySource]
    /// Names from one platform that normalized to this title but lost to
    /// the first one — recorded, never silently dropped.
    var droppedNames: [String] = []

    /// Alias normalization, verified per alias against the platforms'
    /// own category lists (see the file header).
    static let aliases: [String: String] = [
        "国语": "华语",
        "电音": "电子",
        "嘻哈": "说唱",
        "动漫": "ACG",
        "老歌": "怀旧",
        "官方歌单": "官方",
    ]

    /// Merges the browsing providers' categories in the user's platform
    /// order. QQ's dynamic server categories join under their own names.
    static func all(providers: [MusicProvider],
                    qqCategories: [QQMusicCatalogOption] = []) -> [ExploreCategory] {
        var categories: [ExploreCategory] = []
        for provider in providers {
            var names = provider.exploreCategories
            if provider == .qq { names += qqCategories.map(\.name) }
            for name in names {
                guard name != "全部", name != "排行榜" else { continue }
                guard let feed = feed(for: provider, name: name, qqCategories: qqCategories) else { continue }
                let normalized = aliases[name] ?? name
                let source = ExploreCategorySource(provider: provider, feed: feed)
                if let index = categories.firstIndex(where: { $0.title == normalized }) {
                    if categories[index].sources.contains(where: { $0.provider == provider }) {
                        // Two names from one platform, one title: the
                        // first stands, the drop is recorded on the
                        // category.
                        categories[index].droppedNames.append(name)
                    } else {
                        categories[index].sources.append(source)
                    }
                } else {
                    categories.append(ExploreCategory(title: normalized, sources: [source]))
                }
            }
        }
        return categories
    }

    /// The feed for one platform's category name, mirroring
    /// ExploreViewModel.loadMore's dispatch. Nil when the platform has
    /// no such feed (e.g. a QQ name with no server category id).
    static func feed(for provider: MusicProvider, name: String,
                     qqCategories: [QQMusicCatalogOption]) -> ExploreFeed? {
        switch provider {
        case .netease:
            switch name {
            case "推荐歌单": return .recommended
            case "精品歌单": return .highQuality
            default: return .netease(name)
            }
        case .qq:
            if name == "推荐歌单" { return .recommended }
            guard let id = qqCategories.first(where: { $0.name == name })?.id else { return nil }
            return .qq(id)
        case .kugou:
            guard let sort = KugouMusicAPI.PlaylistSort.allCases.first(where: { $0.title == name }) else { return nil }
            return .kugou(sort)
        case .bodian:
            if name == "推荐歌单" { return .recommended }
            guard let id = BodianMusicAPI.playlistCategories.first(where: { $0.name == name })?.id else { return nil }
            return .bodian(id)
        case .qishui:
            return name == "推荐歌单" ? .recommended : nil
        }
    }
}

struct ExploreCategorySource: Hashable {
    let provider: MusicProvider
    let feed: ExploreFeed
}

enum ExploreFeed: Hashable {
    /// The platform's recommended playlists (one-shot, limit 100).
    case recommended
    /// NetEase 精品歌单, paged by `before`.
    case highQuality
    /// A NetEase style category, paged by item offset.
    case netease(String)
    /// A QQ server category, paged by page number.
    case qq(Int)
    /// A Kugou sort (one-shot: the server always returns 40, no pages).
    case kugou(KugouMusicAPI.PlaylistSort)
    /// A Bodian category, paged by item offset.
    case bodian(Int)
}

/// One source's pagination state. `offset` is the page number for QQ and
/// the item offset for NetEase styles and Bodian; `before` is the
/// high-quality cursor.
struct ExploreCursor {
    var offset = 0
    var before = 0
    var hasMore = true
}

/// One playlist in an aggregate list, tagged with the platform it came
/// from (the numeric id alone collides across platforms).
struct AggregatePlaylistItem: Identifiable, Hashable {
    let provider: MusicProvider
    let playlist: PlaylistSummary
    var id: String { "\(provider.rawValue)-\(playlist.id)" }
}

/// One merged category's loaded pages: parallel fetch across its
/// platforms, round-robin mix, per-platform failure with retry.
@MainActor
final class ExploreCategoryModel: ObservableObject {
    let title: String
    let sources: [ExploreCategorySource]

    @Published private(set) var playlists: [AggregatePlaylistItem] = []
    @Published private(set) var loading = false
    @Published private(set) var loadingMore = false
    @Published private(set) var hasMore = false
    @Published private(set) var errorMessage: String?

    private var cursors: [ExploreCategorySource: ExploreCursor] = [:]
    private var failedSources: Set<ExploreCategorySource> = []

    init(category: ExploreCategory) {
        self.title = category.title
        self.sources = category.sources
        self.cursors = Dictionary(uniqueKeysWithValues: category.sources.map { ($0, ExploreCursor()) })
    }

    func loadInitial() async {
        // Already loaded: a shelf scrolling back into view must not
        // refetch (its .task re-fires on re-appear).
        guard !loading, playlists.isEmpty else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        await fetch(sources: sources, reset: true)
    }

    func loadMore() async {
        guard !loading, !loadingMore, hasMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let moreSources = sources.filter { cursors[$0]?.hasMore == true }
        guard !moreSources.isEmpty else { hasMore = false; return }
        await fetch(sources: moreSources, reset: false)
    }

    /// Retries only the platforms that failed; the good ones are not
    /// refetched.
    func retryFailed() async {
        guard !failedSources.isEmpty, !loading else { return }
        loading = true
        defer { loading = false }
        await fetch(sources: Array(failedSources), reset: false)
    }

    private func fetch(sources: [ExploreCategorySource], reset: Bool) async {
        // Cursors are hoisted out of the group: a child task must never
        // read @MainActor state.
        let jobs = sources.map { ($0, cursors[$0] ?? ExploreCursor()) }
        let results = await withTaskGroup(
            of: (ExploreCategorySource, Result<([PlaylistSummary], ExploreCursor), Error>).self
        ) { group in
            for (source, cursor) in jobs {
                group.addTask {
                    do {
                        let page = try await Self.fetchPage(source: source, cursor: cursor)
                        return (source, .success(page))
                    } catch {
                        return (source, .failure(error))
                    }
                }
            }
            var collected: [(ExploreCategorySource, Result<([PlaylistSummary], ExploreCursor), Error>)] = []
            for await item in group { collected.append(item) }
            return collected
        }
        var groups: [[AggregatePlaylistItem]] = []
        var anyFailed = false
        for (source, result) in results {
            switch result {
            case .success(let (items, nextCursor)):
                cursors[source] = nextCursor
                failedSources.remove(source)
                groups.append(items.map { AggregatePlaylistItem(provider: source.provider, playlist: $0) })
            case .failure:
                failedSources.insert(source)
                anyFailed = true
            }
        }
        let mixed = Self.mix(groups)
        if reset {
            playlists = mixed
        } else {
            // Earlier cards never move: append only what is not shown yet.
            let seen = Set(playlists.map(\.id))
            playlists += mixed.filter { !seen.contains($0.id) }
        }
        hasMore = sources.contains { cursors[$0]?.hasMore == true }
        if playlists.isEmpty {
            errorMessage = anyFailed ? String(localized: "加载失败") : nil
        } else if anyFailed {
            errorMessage = String(localized: "部分平台加载失败")
        } else {
            errorMessage = nil
        }
    }

    /// One page of one source, in that platform's own scope. Mirrors
    /// ExploreViewModel.loadMore's dispatch branch for branch.
    static func fetchPage(source: ExploreCategorySource,
                          cursor: ExploreCursor) async throws -> ([PlaylistSummary], ExploreCursor) {
        try await MusicProviderContext.scope(source.provider) {
            switch source.feed {
            case .recommended:
                let items = try await MusicAPI.personalizedPlaylists(limit: 100)
                return (items, ExploreCursor(hasMore: false))
            case .highQuality:
                let result = try await MusicAPI.highQualityPlaylists(before: cursor.before)
                var next = cursor
                next.before = result.lasttime ?? 0
                next.hasMore = result.more ?? false
                return (result.playlists, next)
            case .netease(let name):
                let result = try await MusicAPI.topPlaylists(category: name, offset: cursor.offset)
                var next = cursor
                next.offset = cursor.offset + 50
                next.hasMore = (result.more ?? false) && cursor.offset + 50 < 500
                return (result.playlists, next)
            case .qq(let id):
                let page = try await PlatformMusicAPI.shared.qqCategoryPlaylists(id: id, page: cursor.offset)
                var next = cursor
                next.offset = cursor.offset + 1
                next.hasMore = page.more
                return (page.items, next)
            case .kugou(let sort):
                // Kugou returns a fixed 40 with no next page.
                let items = try await PlatformMusicAPI.shared.kugouSortedPlaylists(sort)
                return (items, ExploreCursor(hasMore: false))
            case .bodian(let id):
                let page = try await PlatformMusicAPI.shared.bodianCategoryPlaylists(id: id, limit: 50,
                                                                                     offset: cursor.offset)
                var next = cursor
                next.offset = cursor.offset + 50
                next.hasMore = page.hasMore
                return (page.playlists, next)
            }
        }
    }

    /// Pure: round-robin mix across the per-source lists, deduped by
    /// (provider, id). Earlier groups keep their order; a failed source
    /// simply contributes nothing to its round.
    static func mix(_ groups: [[AggregatePlaylistItem]]) -> [AggregatePlaylistItem] {
        var seen = Set<String>()
        var result: [AggregatePlaylistItem] = []
        let maxCount = groups.map(\.count).max() ?? 0
        for index in 0..<maxCount {
            for group in groups where group.indices.contains(index) {
                let item = group[index]
                if seen.insert(item.id).inserted { result.append(item) }
            }
        }
        return result
    }
}

/// One chart in the aggregate toplists shelf, tagged with its platform.
struct AggregateToplistItem: Identifiable {
    let provider: MusicProvider
    let toplist: ToplistItem
    var id: String { "\(provider.rawValue)-\(toplist.id)" }
}

/// The aggregate explore page's shared state: merged categories (QQ's
/// dynamic categories cached across syncs) and the all-platform charts.
@MainActor
final class AggregateExploreModel: ObservableObject {
    static let shared = AggregateExploreModel()

    @Published private(set) var categories: [ExploreCategory] = []
    @Published private(set) var qqCategoriesFailed = false
    @Published private(set) var toplists: [AggregateToplistItem] = []
    @Published private(set) var toplistsFailedProviders: Set<MusicProvider> = []
    @Published private(set) var toplistsLoading = false

    private var categoryModels: [String: ExploreCategoryModel] = [:]
    private var cachedQQOptions: [QQMusicCatalogOption] = []
    private let qqGate = PanelRefreshGate()
    private var toplistGates: [MusicProvider: PanelRefreshGate] = [:]
    private var toplistsByProvider: [MusicProvider: [ToplistItem]] = [:]

    func categoryModel(for title: String) -> ExploreCategoryModel? {
        categoryModels[title]
    }

    /// Per-provider chart lists in the user's platform order, for the
    /// aggregate toplists page.
    var toplistsByProviderList: [(provider: MusicProvider, items: [ToplistItem])] {
        AggregateMode.shared.browsingProviders.compactMap { provider in
            toplistsByProvider[provider].map { (provider, $0) }
        }
    }

    /// Rebuilds the merged categories. QQ's dynamic categories refresh
    /// at most once per 900s; between refreshes the last-known list is
    /// reused so a sync never drops QQ's categories.
    func sync() async {
        let providers = AggregateMode.shared.browsingProviders
        if providers.contains(.qq) {
            if let ticket = qqGate.begin(key: "qq", lifetime: 900) {
                do {
                    cachedQQOptions = try await QQMusicAPI.shared.playlistCategories()
                    qqGate.finish(ticket, success: true)
                    qqCategoriesFailed = false
                } catch {
                    qqGate.finish(ticket, success: false)
                    qqCategoriesFailed = cachedQQOptions.isEmpty
                }
            }
        }
        categories = ExploreCategory.all(providers: providers, qqCategories: cachedQQOptions)
        // Keep one model per category (created here, looked up by the
        // view — never built during body evaluation).
        let titles = Set(categories.map(\.title))
        categoryModels = categoryModels.filter { titles.contains($0.key) }
        for category in categories where categoryModels[category.title] == nil {
            categoryModels[category.title] = ExploreCategoryModel(category: category)
        }
    }

    /// Loads every browsing platform's charts in parallel, each behind
    /// its own 1800s gate. A provider whose gate blocks keeps its
    /// already-loaded charts; a provider that fails keeps its old charts
    /// and is recorded for the failure footnote.
    func loadToplists(force: Bool = false) async {
        let providers = AggregateMode.shared.browsingProviders.filter { $0.supports(.toplists) }
        toplistsLoading = true
        defer { toplistsLoading = false }
        var tickets: [MusicProvider: PanelRefreshGate.Ticket] = [:]
        var gates: [MusicProvider: PanelRefreshGate] = [:]
        var jobs: [MusicProvider] = []
        for provider in providers {
            let gate = toplistGates[provider, default: PanelRefreshGate()]
            toplistGates[provider] = gate
            if let ticket = gate.begin(key: "toplists", lifetime: 1800, force: force) {
                tickets[provider] = ticket
                gates[provider] = gate
                jobs.append(provider)
            }
        }
        guard !jobs.isEmpty else { return }
        let results = await withTaskGroup(of: (MusicProvider, Result<[ToplistItem], Error>).self) { group in
            for provider in jobs {
                group.addTask {
                    do {
                        let items = try await MusicProviderContext.scope(provider) {
                            try await MusicAPI.toplists()
                        }
                        return (provider, .success(items))
                    } catch {
                        return (provider, .failure(error))
                    }
                }
            }
            var collected: [(MusicProvider, Result<[ToplistItem], Error>)] = []
            for await item in group { collected.append(item) }
            return collected
        }
        for (provider, result) in results {
            guard let ticket = tickets[provider], let gate = gates[provider] else { continue }
            switch result {
            case .success(let items):
                gate.finish(ticket, success: true)
                toplistsByProvider[provider] = items
                toplistsFailedProviders.remove(provider)
            case .failure(let error):
                gate.finish(ticket, success: false)
                if !(error is CancellationError) { toplistsFailedProviders.insert(provider) }
            }
        }
        rebuildToplists()
    }

    /// Pure: round-robin interleave of the per-provider chart lists, in
    /// the user's platform order.
    static func interleaveToplists(_ lists: [(provider: MusicProvider, items: [ToplistItem])])
        -> [AggregateToplistItem] {
        var mixed: [AggregateToplistItem] = []
        let maxCount = lists.map { $0.items.count }.max() ?? 0
        for index in 0..<maxCount {
            for (provider, items) in lists where items.indices.contains(index) {
                mixed.append(AggregateToplistItem(provider: provider, toplist: items[index]))
            }
        }
        return mixed
    }

    private func rebuildToplists() {
        let lists = AggregateMode.shared.browsingProviders.compactMap { provider in
            toplistsByProvider[provider].map { (provider, $0) }
        }
        toplists = Self.interleaveToplists(lists)
    }
}
