import Combine
import Foundation

/// The 音乐云盘 list, aggregated across the enabled platforms that have a
/// cloud drive (NetEase, QQ 微云, Kugou). Each platform loads in parallel
/// and its songs appear as they land; a slow platform never holds back
/// the rest, and one platform's failure never empties the others.
/// (Phase 5, N9: cloud aggregation. No upload UI anywhere.)
@MainActor
final class CloudLibraryContent: ObservableObject {
    @Published private(set) var items: [CloudSongItem] = [] {
        didSet { tracks = items.compactMap(\.simpleSong) }
    }
    /// The playable songs of `items`, in cloud order.
    private(set) var tracks: [Track] = []
    @Published var filter = ""
    @Published private(set) var isLoading = true
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorMessage: String?
    /// Every platform finished; nothing is left to fetch.
    @Published private(set) var isComplete = false
    @Published private(set) var usedBytes: Int64?
    @Published private(set) var maxBytes: Int64?
    /// Songs per platform, in the user's platform order.
    @Published private(set) var itemsByProvider: [MusicProvider: [CloudSongItem]] = [:]
    /// Per-platform load failures; the page only shows an error when every platform failed.
    @Published private(set) var providerErrors: [MusicProvider: String] = [:]
    /// nil = all platforms; otherwise only this platform's songs.
    @Published var providerFilter: MusicProvider?

    private let pageSize: Int
    private var generation = 0
    private var sizes: [MusicProvider: (used: Int64?, max: Int64?)] = [:]

    init(pageSize: Int = 1000) {
        self.pageSize = pageSize
    }

    /// Enabled platforms with a cloud drive, in the user's order.
    var providers: [MusicProvider] {
        AggregateMode.shared.browsingProviders.filter { $0.supports(.cloud) }
    }

    /// Songs matching `filter`, in cloud order, within the selected platform (or all).
    var filteredTracks: [Track] {
        let base: [CloudSongItem]
        if let providerFilter { base = itemsByProvider[providerFilter] ?? [] }
        else { base = items }
        guard let query = TrackSearch.query(filter) else { return base.compactMap(\.simpleSong) }
        return base.compactMap { $0.matches(query) ? $0.simpleSong : nil }
    }

    /// The playable queue for the selected platform (or all).
    func tracks(for provider: MusicProvider?) -> [Track] {
        if let provider { return (itemsByProvider[provider] ?? []).compactMap(\.simpleSong) }
        return tracks
    }

    /// Provider badge per track id, for the merged view.
    var providerMarks: [Int: String] {
        var marks: [Int: String] = [:]
        for (provider, items) in itemsByProvider {
            for item in items where item.simpleSong != nil { marks[item.songId] = provider.shortName }
        }
        return marks
    }

    func load() async {
        generation += 1
        let generation = generation
        let providers = providers
        guard !providers.isEmpty else {
            items = []
            itemsByProvider = [:]
            isLoading = false
            isComplete = true
            return
        }
        isLoading = items.isEmpty
        isLoadingMore = false
        errorMessage = nil
        providerErrors = [:]
        defer {
            if generation == self.generation { isLoading = false; isLoadingMore = false }
        }
        await withTaskGroup(of: Void.self) { group in
            for provider in providers {
                group.addTask { await self.load(provider: provider, generation: generation) }
            }
        }
        guard generation == self.generation, !Task.isCancelled else { return }
        isComplete = true
        // Only an all-platform failure is an error: one platform's failure
        // never empties the others' songs.
        if providerErrors.count == providers.count, let first = providerErrors.values.first {
            errorMessage = first
        }
    }

    private func load(provider: MusicProvider, generation: Int) async {
        var loaded: [CloudSongItem] = []
        var seen: Set<Int> = []
        var offset = 0
        var used: Int64?
        var max: Int64?
        do {
            while true {
                // NetEase pages; QQ/Kugou return their whole drive in one
                // response (MusicAPI.cloudSongs dispatches by platform).
                let page = try await MusicProviderContext.scope(provider) {
                    try await MusicAPI.cloudSongs(limit: pageSize, offset: offset)
                }
                guard generation == self.generation, !Task.isCancelled else { return }
                if offset == 0 { used = page.size; max = page.maxSize }
                let data = page.data ?? []
                let before = loaded.count
                for item in data where seen.insert(item.songId).inserted {
                    loaded.append(item)
                }
                offset += data.count
                // A page of only repeats means the service is not advancing.
                let more = page.hasMore == true && loaded.count > before
                // A refresh keeps the longer list on screen until it is overtaken.
                if !more || loaded.count >= (itemsByProvider[provider]?.count ?? 0) {
                    apply(provider: provider, items: loaded, used: used, max: max, generation: generation)
                }
                guard more else { break }
                if generation == self.generation { isLoadingMore = true }
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            providerErrors[provider] = error.localizedDescription
        }
    }

    private func apply(provider: MusicProvider, items loaded: [CloudSongItem],
                       used: Int64?, max: Int64?, generation: Int) {
        guard generation == self.generation else { return }
        itemsByProvider[provider] = loaded
        if let used { sizes[provider] = (used, max) }
        items = providers.flatMap { itemsByProvider[$0] ?? [] }
        let reportedUsed = sizes.values.compactMap(\.used)
        usedBytes = reportedUsed.isEmpty ? nil : reportedUsed.reduce(0, +)
        let reportedMax = sizes.values.compactMap(\.max)
        maxBytes = reportedMax.isEmpty ? nil : reportedMax.reduce(0, +)
        providerErrors[provider] = nil
        isLoading = false
    }
}
