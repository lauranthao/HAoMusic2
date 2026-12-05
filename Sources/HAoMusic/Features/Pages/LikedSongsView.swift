import Combine
import SwiftUI

/// The merged 「我喜欢」 page (Phase 5, N10): every enabled platform's liked
/// list, merged rank-round-robin with dedup by track id. Platform picker,
/// search filter, sort, per-platform marks. Cover Flow-ready (Phase 9,
/// N11): the sorted queue is published under this page's destination
/// through the `.phoneCoverFlow` modifier below.
///
/// The old single-platform liked list is unchanged: it stays reachable from
/// the 创建的歌单 rows (PlaylistDetailView, isLikedList).
struct LikedSongsView: View {
    @StateObject private var holder = LikedSongsSources()
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var account: AccountStore
    @State private var providerFilter: MusicProvider?
    @State private var searchText = ""
    @State private var sort: Sort = .original
    #if os(iOS)
    @State private var showSearch = false
    @State private var searchFocused = false
    #endif

    private let player = PlayerService.shared

    enum Sort: String, CaseIterable {
        case original = "原始顺序"
        case title = "标题"
        case artist = "歌手"
    }

    private var isSearchActive: Bool {
        #if os(iOS)
        return showSearch
        #else
        return false
        #endif
    }

    private var isFiltering: Bool { TrackSearch.query(searchText) != nil }

    /// Merged (track, provider) pairs in rank-round-robin order, deduped by id.
    private var merged: [(track: Track, provider: MusicProvider)] {
        let inputs = holder.sources.map { (provider: $0.provider, tracks: $0.model.orderedTracks) }
        let filtered = providerFilter.map { filter in inputs.filter { $0.provider == filter } } ?? inputs
        return LikedSongsSources.merge(filtered)
    }

    /// The merged pairs in the selected sort order (search not applied:
    /// a search result plays in its place in the sorted list).
    private var sortedPairs: [(track: Track, provider: MusicProvider)] {
        switch sort {
        case .original: return merged
        case .title: return merged.sorted { $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending }
        case .artist: return merged.sorted { $0.track.artistNames.localizedStandardCompare($1.track.artistNames) == .orderedAscending }
        }
    }

    /// The rows on screen: sorted pairs, narrowed by the search text.
    private var displayed: [Track] {
        guard let query = TrackSearch.query(searchText) else { return sortedPairs.map(\.track) }
        return sortedPairs.filter { TrackSearch.matches($0.track, query: query) }.map(\.track)
    }

    /// Provider badge per track id, in the merged view only.
    private var marks: [Int: String] {
        guard providerFilter == nil else { return [:] }
        var marks: [Int: String] = [:]
        for pair in merged { marks[pair.track.id] = pair.provider.shortName }
        return marks
    }

    /// What a row tap plays from: the whole sorted list, so a search result
    /// plays in its place rather than as a queue of matches.
    private var queue: [Track] { sortedPairs.map(\.track) }

    private var playSource: PlaySource {
        guard let providerFilter, let source = holder.sources.first(where: { $0.provider == providerFilter }) else { return .none }
        return .playlist(source.playlist.id)
    }

    private var playContext: PlayContext? {
        guard let providerFilter, let source = holder.sources.first(where: { $0.provider == providerFilter }) else { return nil }
        return .playlist(id: source.playlist.id, name: source.playlist.name)
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                #if os(macOS)
                .navigationTitle("我喜欢的音乐")
                #endif
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                .toolbar {
                    if !isSearchActive && !displayed.isEmpty {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button {
                                withAnimation(AppAnimation.spring) {
                                    showSearch = true
                                    proxy.scrollTo("likedTop", anchor: .top)
                                }
                                searchFocused = true
                            } label: {
                                Label("在喜欢的歌曲内查找", systemImage: "magnifyingglass")
                            }
                            .accessibilityIdentifier("likedSearchButton")
                        }
                    }
                }
                #endif
        }
        .task { if holder.sources.isEmpty { await holder.load() } }
        // Landscape Cover Flow (Phase 9, N11): the sorted queue, so a
        // search result plays in its place in the sorted list.
        .phoneCoverFlow(title: String(localized: "我喜欢的音乐"), tracks: queue,
                        isLoading: holder.isLoading, cover: nil,
                        source: playSource, context: playContext)
        .onChange(of: mode.browsingProviders) { _ in
            // A platform was enabled/disabled in settings: reload the liked set.
            Task { await holder.load() }
        }
        .onChange(of: holder.sources.map(\.provider)) { _ in
            if let filter = providerFilter, !holder.sources.contains(where: { $0.provider == filter }) {
                providerFilter = nil
            }
        }
    }

    private var list: some View {
        TrackListScrollView(trackIDs: displayed.map(\.id), style: .compact, spacing: Theme.Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                #if os(iOS)
                PageTitleHeader(title: "我喜欢的音乐")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                header
            }
            .id("likedTop")
            #if os(iOS)
            .background {
                if !holder.sources.isEmpty {
                    PlaylistSearchScrollGesture(isSearchActive: showSearch, onPullDown: {
                        withAnimation(AppAnimation.spring) { showSearch = true }
                        searchFocused = true
                    }, onScrollUp: {
                        searchFocused = false
                        withAnimation(AppAnimation.spring) { showSearch = false }
                    })
                }
            }
            #endif
        } rows: { layout in
            TrackListView(tracks: displayed, style: .compact, source: playSource, context: playContext,
                          layout: layout, queue: queue, rowTrailingText: marks)
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            VStack(spacing: Theme.Layout.sectionSpacing) {
                status
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            #if os(iOS)
            if isSearchActive {
                ListSearchBar(text: $searchText, isFocused: $searchFocused,
                              placeholder: String(localized: "搜索喜欢的歌曲"),
                              identifier: "likedSearch") {
                    searchText = ""
                    searchFocused = false
                    withAnimation(AppAnimation.spring) { showSearch = false }
                }
                .padding(.horizontal, Theme.Spacing.component)
                .padding(.top, Theme.Spacing.small)
                .transition(.opacity)
            } else {
                actionRow
            }
            #else
            actionRow
            #endif

            if holder.isLoading {
                // Skeleton rows in the track-row shape (see
                // SongRowsSkeleton): the bare spinner read as a stall on a
                // page whose rows are the content.
                SongRowsSkeleton(rows: 4)
            } else if sortedPairs.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有喜欢的歌曲",
                               subtitle: "在歌曲上点爱心，它会出现在这里")
                    .frame(minHeight: 300)
            } else if isFiltering {
                SongSearchSummary(
                    count: displayed.count,
                    isSettled: !holder.sources.contains { $0.model.isLoading },
                    onClear: isSearchActive ? nil : { searchText = "" },
                    horizontalPadding: Theme.Layout.contentInset
                )
            }
        }
    }

    private var actionRow: some View {
        HStack {
            if holder.sources.count > 1 {
                Menu {
                    Button("全部平台") { providerFilter = nil }
                    ForEach(holder.sources, id: \.provider) { source in
                        Button(source.provider.name) { providerFilter = source.provider }
                    }
                } label: {
                    Label(providerFilter?.name ?? String(localized: "全部平台"), systemImage: "chevron.up.chevron.down")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(Theme.accentText)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("likedProviderFilter")
            }
            Menu {
                ForEach(Sort.allCases, id: \.self) { option in
                    Button(option.rawValue) { sort = option }
                }
            } label: {
                Label(sort.rawValue, systemImage: "chevron.up.chevron.down")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(Theme.accentText)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("likedSortMenu")
            Spacer()
            DetailPlayButton(disabled: sortedPairs.isEmpty) { playAll() }
            #if os(macOS)
            ListFilterField(placeholder: "搜索喜欢的歌曲", text: $searchText)
            #endif
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.control)
    }

    /// A failed platform never empties the others' songs: footnote + retry.
    @ViewBuilder
    private var status: some View {
        let failed = holder.sources.filter { $0.model.errorMessage != nil }
        if !failed.isEmpty, !sortedPairs.isEmpty {
            VStack(spacing: Theme.Spacing.small) {
                Text(failed.map(\.provider.name).sorted().joined(separator: "、") + "喜欢列表加载失败")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Button("重试") { Task { await holder.load() } }
                    .buttonStyle(.bordered)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func playAll() {
        let tracks = sortedPairs.map(\.track)
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: playSource, context: playContext)
    }
}

/// One platform's liked list, loaded in parallel with the others. The base
/// platform keeps its exact current loader; a non-base platform loads under
/// its own scope, with a provider-scoped snapshot key, so a QQ liked list
/// opened while the base is NetEase loads from QQ, not NetEase.
@MainActor
final class LikedSongsSources: ObservableObject {
    struct Source {
        let provider: MusicProvider
        let playlist: PlaylistSummary
        let model: PlaylistContent
    }

    @Published private(set) var sources: [Source] = []
    @Published private(set) var isLoading = false
    private var subscriptions: [AnyCancellable] = []

    /// Rank-round-robin merge: each platform's list contributes its next
    /// track in turn; a track id already seen is skipped, never duplicated.
    nonisolated static func merge(_ inputs: [(provider: MusicProvider, tracks: [Track])]) -> [(track: Track, provider: MusicProvider)] {
        var out: [(track: Track, provider: MusicProvider)] = []
        var seen: Set<Int> = []
        var index = 0
        var active = inputs.filter { !$0.tracks.isEmpty }
        while !active.isEmpty {
            var next: [(provider: MusicProvider, tracks: [Track])] = []
            for (provider, tracks) in active where index < tracks.count {
                let track = tracks[index]
                if seen.insert(track.id).inserted { out.append((track: track, provider: provider)) }
                next.append((provider: provider, tracks: tracks))
            }
            active = next
            index += 1
        }
        return out
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        let mode = AggregateMode.shared
        let account = AccountStore.shared
        await mode.refresh()
        var next: [Source] = []
        for provider in mode.browsingProviders {
            guard let playlist = mode.likedPlaylist(of: provider) else { continue }
            let model: PlaylistContent
            if provider == account.provider {
                model = PlaylistContent(playlistID: playlist.id)
            } else {
                model = PlaylistContent(
                    playlistID: playlist.id,
                    accountScope: { "\(provider.rawValue):\(mode.userID(of: provider) ?? "guest")" },
                    detailLoader: { id in
                        try await MusicProviderContext.scope(provider) {
                            if id < 0 { return try await PlatformMusicAPI.shared.playlistDetail(id: id) }
                            return try await MusicAPI.playlistDetail(id: id)
                        }
                    },
                    tracksLoader: { ids in
                        try await MusicProviderContext.scope(provider) {
                            try await MusicAPI.songDetails(ids: ids)
                        }
                    })
            }
            next.append(Source(provider: provider, playlist: playlist, model: model))
        }
        // Forward each list's changes so the merged view refreshes as pages land.
        subscriptions = next.map { source in
            source.model.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        }
        sources = next
        await withTaskGroup(of: Void.self) { group in
            for source in next { group.addTask { await source.model.load() } }
        }
    }
}
