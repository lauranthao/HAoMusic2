import SwiftUI

/// Toplist card cover, enlarged from 110pt (W2).
private let exploreToplistCoverSize: CGFloat = 140

/// QQ 动态分类的 900 秒刷新门：照 Coda PanelRefreshGate 的语义内联
/// （上游 Features/Shared/PanelRefresh.swift），因本腿不许新建文件。
/// 成功一次即 900 秒内不再请求；进行中的请求不重复发；被取代或取消的
/// 请求不提交结果。
@MainActor
private final class ExploreQQCategoryRefreshGate {
    struct Ticket: Equatable { let id = UUID(); let key: String }
    private var current: Ticket?
    private var successfulKey: String?
    private var fetchedAt: Date?

    func begin(key: String, lifetime: TimeInterval, force: Bool = false, now: Date = Date()) -> Ticket? {
        if !force {
            if current?.key == key { return nil }
            if successfulKey == key, let fetchedAt, now.timeIntervalSince(fetchedAt) < lifetime { return nil }
        }
        let ticket = Ticket(key: key)
        current = ticket
        return ticket
    }

    func accepts(_ ticket: Ticket) -> Bool { current == ticket && !Task.isCancelled }
    func finish(_ ticket: Ticket, success: Bool) {
        guard current == ticket else { return }
        if success && !Task.isCancelled { successfulKey = ticket.key; fetchedAt = Date() }
        current = nil
    }
}

private struct ExploreCategoryChip: Identifiable, Equatable {
    let id: String
    let title: String
    var qqCategoryID: Int? = nil
}

@MainActor
final class ExploreViewModel: ObservableObject {
    /// Shared so category selection and loaded pages survive sidebar switches.
    static let shared = ExploreViewModel()

    static let categories: [String] = [
        "全部", "推荐歌单", "精品歌单", "排行榜", "官方",
        "华语", "流行", "摇滚", "民谣", "电子", "轻音乐", "说唱", "爵士", "古典",
        "影视原声", "ACG", "古风", "怀旧", "治愈", "放松", "伤感", "快乐",
        "学习", "工作", "运动", "驾车", "夜晚",
    ]

    @Published var selectedCategory = "全部"
    @Published var playlists: [PlaylistSummary] = []
    @Published var toplists: [ToplistItem] = []
    @Published var isLoading = false
    @Published var hasMore = true
    @Published private var qqCategories: [ExploreCategoryChip] = []
    @Published private(set) var qqCategoriesFailed = false
    private let qqCategoryRefresh = ExploreQQCategoryRefreshGate()
    private var offset = 0
    private var highQualityBefore = 0
    private var exposureIDs: [UInt64] = []
    private var loadTask: Task<Void, Never>?

    @Published var errorMessage: String?
    private struct Snapshot {
        var playlists: [PlaylistSummary]
        var toplists: [ToplistItem]
        var offset: Int
        var before: Int
        var exposureIDs: [UInt64]
        var hasMore: Bool
        var fetchedAt: Date
    }
    private var snapshots: [String: Snapshot] = [:]
    private var requestID = UUID()
    private var authentication: String?

    fileprivate func categoryChips(for provider: MusicProvider) -> [ExploreCategoryChip] {
        let builtIn = provider.exploreCategories.map { ExploreCategoryChip(id: $0, title: $0) }
        return provider == .qq ? builtIn + qqCategories : builtIn
    }

    func refreshQQCategories(force: Bool = false) async {
        guard MusicProviderContext.shared.current == .qq,
              let request = qqCategoryRefresh.begin(key: "qq", lifetime: 900, force: force) else { return }
        var success = false
        defer { qqCategoryRefresh.finish(request, success: success) }
        do {
            let categories = try await QQMusicAPI.shared.playlistCategories()
            guard qqCategoryRefresh.accepts(request), MusicProviderContext.shared.current == .qq else { return }
            qqCategories = categories.map {
                ExploreCategoryChip(id: "qq-category-\($0.id)", title: $0.name, qqCategoryID: $0.id)
            }
            if selectedCategory.hasPrefix("qq-category-"), !qqCategories.contains(where: { $0.id == selectedCategory }) {
                select("全部")
            }
            success = true
            qqCategoriesFailed = false
        } catch {
            guard qqCategoryRefresh.accepts(request), MusicProviderContext.shared.current == .qq else { return }
            qqCategoriesFailed = qqCategories.isEmpty
        }
    }

    func select(_ category: String) {
        guard category != selectedCategory else { return }
        loadTask?.cancel()
        requestID = UUID()
        isLoading = false
        selectedCategory = category
        restore(category)
        loadTask = Task { await refresh() }
    }

    private func restore(_ category: String) {
        let saved = snapshots[category]
        playlists = saved?.playlists ?? []
        toplists = saved?.toplists ?? []
        offset = saved?.offset ?? 0
        highQualityBefore = saved?.before ?? 0
        exposureIDs = saved?.exposureIDs ?? []
        hasMore = saved?.hasMore ?? true
        errorMessage = nil
    }

    func refresh(force: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            snapshots = [:]
            requestID = UUID(); isLoading = false
            restore(selectedCategory)
        }
        // 各平台分类不同（酷狗没有“全部”），当前分类不存在时回到该平台的第一个分类。
        let chips = categoryChips(for: MusicProviderContext.shared.current)
        if !chips.contains(where: { $0.id == selectedCategory }) {
            selectedCategory = chips.first?.id ?? "全部"
            restore(selectedCategory)
        }
        if !force, let saved = snapshots[selectedCategory], Date().timeIntervalSince(saved.fetchedAt) < 900 { return }
        await loadMore(reset: true)
    }

    /// Kept for the Explore tab entry point; refresh() carries the logic.
    func loadIfNeeded() async {
        await refresh()
    }

    func loadMore(reset: Bool = false) async {
        guard reset || (!isLoading && hasMore) else { return }
        let request = UUID()
        requestID = request
        let category = selectedCategory
        let binding = MusicProviderContext.shared.authenticationKey
        let provider = MusicProviderContext.shared.current
        let qqCategoryID = provider == .qq ? qqCategories.first { $0.id == category }?.qqCategoryID : nil
        let bodianCategory = provider == .bodian ? BodianMusicAPI.playlistCategories.first { $0.name == category }?.id : nil
        let kugouSort = provider == .kugou ? KugouMusicAPI.PlaylistSort.allCases.first { $0.title == category } : nil
        let requestedOffset = reset ? 0 : offset
        let requestedBefore = reset ? 0 : highQualityBefore
        let requestedExposure = reset ? [] : exposureIDs
        isLoading = true
        defer { if requestID == request { isLoading = false } }
        do {
            var fresh: [PlaylistSummary] = []
            var charts: [ToplistItem] = []
            var more = false
            var before = 0
            var nextExposure = requestedExposure
            switch (provider, category, qqCategoryID) {
            case (.qq, _, let id?):
                let page = try await PlatformMusicAPI.shared.qqCategoryPlaylists(id: id, page: requestedOffset)
                fresh = page.items
                more = page.more
            case (.qishui, "全部", _), (.qishui, "推荐歌单", _):
                let page = try await PlatformMusicAPI.shared.qishuiFeaturedPlaylists(excluding: requestedExposure)
                fresh = page.playlists
                var seen = Set(requestedExposure)
                nextExposure += page.exposureIDs.filter { seen.insert($0).inserted }
                more = page.hasMore && nextExposure.count > requestedExposure.count
            case (.bodian, _, _) where bodianCategory != nil:
                let page = try await PlatformMusicAPI.shared.bodianCategoryPlaylists(id: bodianCategory!, limit: 50, offset: requestedOffset)
                fresh = page.playlists
                more = page.hasMore
            case (.kugou, _, _) where kugouSort != nil:
                // 酷狗分类每次固定返回 40 个，没有下一页。
                fresh = try await PlatformMusicAPI.shared.kugouSortedPlaylists(kugouSort!)
            case (_, "排行榜", _): charts = try await MusicAPI.toplists()
            case (_, "推荐歌单", _): fresh = try await MusicAPI.personalizedPlaylists(limit: 100)
            case (_, "精品歌单", _):
                let result = try await MusicAPI.highQualityPlaylists(before: requestedBefore)
                fresh = result.playlists; before = result.lasttime ?? 0; more = result.more ?? false
            case (.qq, "全部", _), (.bodian, "全部", _):
                // QQ/波点的“全部”不能 fallback 到网易 topPlaylists（build 2 的教训：切平台后不许再出现网易内容），
                // 走本平台推荐歌单（MusicAPI.personalizedPlaylists 已按平台分发）。
                fresh = try await MusicAPI.personalizedPlaylists(limit: 100)
            default:
                let result = try await MusicAPI.topPlaylists(category: category, offset: requestedOffset)
                fresh = result.playlists; more = (result.more ?? false) && requestedOffset + 50 < 500
            }
            guard !Task.isCancelled, requestID == request, selectedCategory == category,
                  binding == MusicProviderContext.shared.authenticationKey else { return }
            let existing = reset ? Set<Int>() : Set(playlists.map(\.id))
            let additions = fresh.filter { !existing.contains($0.id) }
            playlists = (reset ? [] : playlists) + additions
            toplists = charts
            offset = requestedOffset + (qqCategoryID == nil ? 50 : 1); highQualityBefore = before
            exposureIDs = nextExposure
            hasMore = more && ((provider != .qishui && qqCategoryID == nil) || !additions.isEmpty)
            errorMessage = nil
            snapshots[category] = Snapshot(playlists: playlists, toplists: toplists, offset: offset,
                                           before: before, exposureIDs: exposureIDs, hasMore: hasMore,
                                           fetchedAt: reset ? Date() : snapshots[category]?.fetchedAt ?? Date())
        } catch {
            guard !Task.isCancelled, requestID == request else { return }
            errorMessage = error.localizedDescription
        }
    }
}

struct ExploreView: View {
    @StateObject private var model = ExploreViewModel.shared
    /// The aggregate-mode switches (Phase 6): the explore tab shows the
    /// aggregate page when isAggregateExplore is on and more than one
    /// platform is signed in.
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    /// Scroll position for the root ScrollView (pop-back jump): the
    /// `.scrollPosition` anchor (build 6) did not hold on device, so the
    /// page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper. One keeper per page; ToplistsView below has
    /// its own.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()

    var body: some View {
        if mode.isAggregateExplore, mode.providers.count > 1 {
            // Aggregate explore (Phase 6, N5): merged categories plus
            // the all-platform charts. The per-platform explore below
            // stays the default; this branch is opt-in via the switch.
            AggregateExploreView()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                    #if os(iOS)
                    // Big title + avatar on the 24pt content edge (see
                    // PageTitleHeader): the system large title's frame starts
                    // at the nav bar's 16pt margin, ~4pt left of the content.
                    PageTitleHeader(title: "精选")
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, Theme.Layout.pageTopPadding)
                    #endif
                    // Aggregate-mode switch (Phase 6): under the title,
                    // in flow like the library's switch.
                    if mode.providers.count > 1 {
                        AggregateModePicker(label: "精选", isAggregate: $mode.isAggregateExplore)
                    }
                    categoryChips
                #if os(macOS)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif

                if model.errorMessage != nil {
                    HStack(spacing: Theme.Spacing.small) {
                        Text("加载失败")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            Task { await model.refresh(force: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 44)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }

                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: LocalizedStringKey(selectedCategoryTitle), largeTitle: true)
                        .padding(.horizontal, Theme.Layout.contentInset)

                    if model.selectedCategory == "排行榜" {
                        if model.isLoading && model.toplists.isEmpty {
                            ExploreToplistSkeleton()
                                .padding(.horizontal, Theme.Layout.contentInset)
                        } else {
                            ToplistGrid(toplists: model.toplists)
                                .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    } else {
                        if model.isLoading && model.playlists.isEmpty {
                            CardGrid(minWidth: 200) {
                                ForEach(0..<6, id: \.self) { _ in
                                    ExploreCardSkeleton()
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        } else {
                            CardGrid(minWidth: 200) {
                                ForEach(Array(model.playlists.enumerated()), id: \.element.id) { index, playlist in
                                    NavigationLink(value: Destination.playlist(playlist.id, nil)) {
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
                                    .staggeredAppearance(index: index, id: "explore-\(playlist.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }

                        if model.isLoading {
                            if !model.playlists.isEmpty {
                                HStack {
                                    Spacer()
                                    ProgressView().controlSize(.regular)
                                    Spacer()
                                }
                                .padding(.vertical, Theme.Layout.sectionSpacing)
                            }
                        } else if model.hasMore, model.errorMessage == nil {
                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    Task { await model.loadMore() }
                                }
                        } else if model.playlists.isEmpty, model.errorMessage == nil {
                            EmptyStateView(icon: "music.note", title: "暂无歌单")
                                // Enlarged empty state (W2): the shared
                                // EmptyStateView icon is 40pt, so the extra
                                // vertical room carries the enlargement.
                                .padding(.vertical, 56)
                        }
                    }
                }

                PlayerClearanceSpacer()
            }
            // Same bottom breathing as the home page (contentInset − 8
            // below the clearance spacer).
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        // No system title on iOS: the 34pt in-content title above is the
        // page title (same as home — the small nav title plus the big
        // in-content title showed the name twice at rest). macOS keeps
        // the title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("精选")
        #endif
        .task(id: account.provider) {
            await model.refreshQQCategories()
            await model.loadIfNeeded()
        }
        }
    }

    /// Display name of the selected category (QQ dynamic categories carry
    /// their name on the chip; the id alone would read "qq-category-12").
    private var selectedCategoryTitle: String {
        model.categoryChips(for: account.provider)
            .first { $0.id == model.selectedCategory }?.title
            ?? model.selectedCategory
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.control) {
                Spacer().frame(width: Theme.Layout.contentInset - Theme.Spacing.control)
                ForEach(model.categoryChips(for: account.provider)) { chip in
                    Button {
                        model.select(chip.id)
                    } label: {
                        Text(LocalizedStringKey(chip.title))
                    }
                    .buttonStyle(.largeChip(isSelected: model.selectedCategory == chip.id))
                }
                if account.provider == .qq, model.qqCategoriesFailed {
                    Button {
                        Task { await model.refreshQQCategories(force: true) }
                    } label: {
                        Text("重试")
                    }
                    .buttonStyle(.largeChip(isSelected: false))
                }
                Spacer().frame(width: Theme.Layout.contentInset - Theme.Spacing.control)
            }
            // The chips use the opt-in `.largeChip` style (15pt label);
            // the wider gaps + taller row carry the enlargement here.
            .padding(.vertical, Theme.Spacing.small)
        }
        .shelfEdgeClip()
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return }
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

// MARK: - Toplist grid

struct ToplistGrid: View {
    let toplists: [ToplistItem]

    /// "1. 歌名 - 歌手", with whichever half the service left out dropped
    /// instead of a dangling " - ".
    private func previewLine(index: Int, preview: ToplistTrackPreview) -> String {
        let parts = [preview.first, preview.second].filter { !$0.isEmpty }
        return "\(index + 1). \(parts.joined(separator: " - "))"
    }

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: Theme.Layout.sectionSpacing)],
            alignment: .leading, spacing: Theme.Layout.sectionSpacing
        ) {
            ForEach(toplists) { toplist in
                NavigationLink(value: Destination.playlist(toplist.id, nil)) {
                    HStack(spacing: Theme.Spacing.component) {
                        CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                            .frame(width: exploreToplistCoverSize, height: exploreToplistCoverSize)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            Text(toplist.name)
                                .font(Theme.Typography.homeCardTitle)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let frequency = toplist.updateFrequency, !frequency.isEmpty {
                                Text(frequency)
                                    .font(Theme.Typography.secondary)
                                    .foregroundStyle(.tertiary)
                            }
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                ForEach(Array(toplist.tracks.prefix(3).enumerated()).filter { !$0.element.first.isEmpty || !$0.element.second.isEmpty }, id: \.offset) { i, preview in
                                    Text(previewLine(index: i, preview: preview))
                                        .font(Theme.Typography.secondary)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    // Radius 16 with 10pt of padding: the same card
                    // treatment as the home chart cards (see
                    // HomeToplistPreview) — the 6pt cover radius sits
                    // exactly on the nested rule (16 − 10 = 6).
                    .padding(10)
                    .background(.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Skeletons (W2)

/// Playlist-grid placeholder mirroring the enlarged CoverCardBody:
/// a square cover at the cell width + one 17pt title line.
/// (Internal, not private: the aggregate explore page reuses the same
/// skeleton so the two pages never drift apart.)
struct ExploreCardSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            SkeletonView()
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 120, height: 22)
        }
    }
}

/// Toplist placeholder mirroring the enlarged ToplistGrid card:
/// a 140pt cover + title / frequency / three preview lines.
/// (Internal, not private: the aggregate explore page reuses it.)
struct ExploreToplistSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: Theme.Spacing.component) {
                    SkeletonView(cornerRadius: Theme.Radius.small)
                        .frame(width: exploreToplistCoverSize, height: exploreToplistCoverSize)
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(maxWidth: 160, alignment: .leading)
                            .frame(height: 22)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(maxWidth: 110, alignment: .leading)
                            .frame(height: 14)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: 14)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: 14)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: 14)
                    }
                    Spacer(minLength: 0)
                }
                // Same 10pt card padding as the loaded ToplistGrid card,
                // so the skeleton and the card are the same height.
                .padding(10)
                .background(.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
            }
        }
    }
}

struct ToplistsView: View {
    @State private var toplists: [ToplistItem] = []
    /// Scroll position for the root ScrollView (pop-back jump): the
    /// `.scrollPosition` anchor (build 6) did not hold on device, so the
    /// page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper. Own keeper; ExploreView above has its own.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()
    /// Set once the first load finishes (success or failure), so the
    /// skeleton shows only while loading — a loaded-empty list stays an
    /// empty grid, exactly as before.
    @State private var didLoad = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader). Bottom 24pt + the grid/skeleton's 4pt
                // top padding = the 28pt section gap.
                PageTitleHeader(title: "排行榜")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                    .padding(.bottom, Theme.Layout.sectionSpacing - Theme.Layout.pageTopPadding)
                #endif
                if !didLoad {
                    ExploreToplistSkeleton()
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, Theme.Layout.pageTopPadding)
                        .padding(.bottom, Theme.Layout.contentInset - 8)
                } else {
                    ToplistGrid(toplists: toplists)
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, Theme.Layout.pageTopPadding)
                        .padding(.bottom, Theme.Layout.contentInset - 8)
                }
                PlayerClearanceSpacer()
            }
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("排行榜")
        #endif
        .task {
            if toplists.isEmpty {
                toplists = (try? await MusicAPI.toplists()) ?? []
                didLoad = true
            }
        }
    }
}

extension MusicProvider {
    var exploreCategories: [String] {
        switch self {
        case .netease: return ExploreViewModel.categories
        case .qishui: return ["全部", "推荐歌单", "排行榜"]
        case .bodian: return ["全部", "推荐歌单"] + BodianMusicAPI.playlistCategories.map(\.name) + ["排行榜"]
        case .kugou: return KugouMusicAPI.PlaylistSort.allCases.map(\.title) + ["排行榜"]
        default: return ["全部", "推荐歌单", "排行榜"]
        }
    }
}
