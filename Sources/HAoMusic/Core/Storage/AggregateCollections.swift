import Foundation

/// One item collected from every platform, with the platforms that have it
/// and the item used as the primary card.
struct CollectedItem<Item> {
    var item: Item
    var hits: [AggregateHit<Item>]

    /// Lead hit first, then the others in the user's platform order.
    var platforms: [MusicProvider] {
        Array(orderedUnique(hits.map(\.provider)))
    }

    private func orderedUnique(_ values: [MusicProvider]) -> [MusicProvider] {
        var seen: Set<MusicProvider> = []
        return values.filter { seen.insert($0).inserted }
    }
}

extension CollectedItem: Identifiable where Item: Identifiable, Item.ID == Int {
    /// Lead provider + numeric id: two different albums on two platforms
    /// can share a numeric id, and a plain `\.item.id` would make
    /// SwiftUI drop one of them. The lead provider disambiguates.
    var id: String { "\(hits.first?.provider.rawValue ?? "")-\(item.id)" }
}

extension CollectedItem {
    /// Rank-round-robin merge: each platform's list contributes its next
    /// unmatched item in turn. Identity decides whether two platforms'
    /// items are the same collection. A second namesake on the same
    /// platform never merges into an item that already has that platform:
    /// it stays a separate card.
    static func merge(
        _ inputs: [(provider: MusicProvider, items: [Item])],
        isSame: (Item, Item) -> Bool
    ) -> [CollectedItem<Item>] where Item: Identifiable, Item.ID == Int {
        var merged: [CollectedItem<Item>] = []
        var indices: [MusicProvider: Int] = [:]
        var remaining = inputs.filter { !$0.items.isEmpty }.map(\.provider)
        while !remaining.isEmpty {
            for provider in remaining {
                guard let input = inputs.first(where: { $0.provider == provider }) else { continue }
                let cursor = indices[provider, default: 0]
                guard cursor < input.items.count else { continue }
                let item = input.items[cursor]
                indices[provider] = cursor + 1
                if let existing = merged.firstIndex(where: {
                    $0.hits.allSatisfy { $0.provider != provider } && isSame($0.item, item)
                }) {
                    merged[existing].hits.append(AggregateHit(provider: provider, rank: cursor + 1, item: item))
                } else {
                    merged.append(CollectedItem(item: item, hits: [AggregateHit(provider: provider, rank: cursor + 1, item: item)]))
                }
            }
            remaining = remaining.filter { provider in
                indices[provider, default: 0] < (inputs.first(where: { $0.provider == provider })?.items.count ?? 0)
            }
        }
        return merged
    }
}

/// The merged collections shelves: collected albums and followed artists.
/// Merging runs off the main thread, and an in-flight merge is dropped when
/// a newer load lands, so a late platform never overwrites fresher data.
@MainActor
final class AggregateCollections: ObservableObject {
    @Published private(set) var albums: [CollectedItem<AlbumSummary>] = []
    @Published private(set) var artists: [CollectedItem<ArtistSummary>] = []
    @Published private(set) var loading = false
    @Published private(set) var failures: [MusicProvider: String] = [:]
    private var revision = 0
    private var mode: AggregateMode { .shared }
    private var manager: MusicAccountManager { .shared }
    private var account: AccountStore { .shared }

    func refresh(force: Bool = false) async {
        revision += 1
        let token = revision
        loading = true
        defer { if token == revision { loading = false } }
        manager.restoreInactiveSessions()
        let providers = mode.browsingProviders
        let albumInputs: [MusicProvider: (value: [AlbumSummary]?, error: String?)] = await loadCollections(providers: providers, token: token) { provider in
            guard provider.supports(.collectionAlbums) else { return nil }
            return try await MusicProviderContext.scope(provider) { try await PlatformMusicAPI.shared.collectionAlbums() }
        }
        guard token == revision else { return }
        let artistInputs: [MusicProvider: (value: [ArtistSummary]?, error: String?)] = await loadCollections(providers: providers, token: token) { provider in
            guard provider.supports(.collectionArtists) else { return nil }
            return try await MusicProviderContext.scope(provider) { try await PlatformMusicAPI.shared.collectionArtists() }
        }
        guard token == revision else { return }
        let albumItems: [(provider: MusicProvider, items: [AlbumSummary])] = albumInputs.compactMap { key, entry in
            entry.value.map { (provider: key, items: $0) }
        }
        let artistItems: [(provider: MusicProvider, items: [ArtistSummary])] = artistInputs.compactMap { key, entry in
            entry.value.map { (provider: key, items: $0) }
        }
        let mergedAlbums = await Task.detached {
            CollectedItem<AlbumSummary>.merge(albumItems) { a, b in
                guard let ia = SearchIdentity.album(a), let ib = SearchIdentity.album(b) else { return false }
                return ia.matches(ib)
            }
        }.value
        let mergedArtists = await Task.detached {
            CollectedItem<ArtistSummary>.merge(artistItems) { a, b in
                guard let ia = SearchIdentity.artist(a), let ib = SearchIdentity.artist(b) else { return false }
                return ia.matches(ib)
            }
        }.value
        guard token == revision else { return }
        albums = mergedAlbums
        artists = mergedArtists
        failures = albumInputs.compactMapValues { $0.error }.merging(artistInputs.compactMapValues { $0.error }) { _, new in new }
    }

    private func loadCollections<Item>(
        providers: [MusicProvider], token: Int,
        // @MainActor like Phase 3's Fetch: the body calls @MainActor platform
        // APIs, and the TaskGroup task reaches it via an await hop.
        load: @escaping @MainActor (MusicProvider) async throws -> [Item]?
    ) async -> [MusicProvider: (value: [Item]?, error: String?)] {
        await withTaskGroup(of: (MusicProvider, [Item]?, String?).self) { group in
            for provider in providers {
                group.addTask {
                    do {
                        let value = try await load(provider)
                        return (provider, value, nil)
                    } catch is CancellationError {
                        return (provider, nil, nil)
                    } catch {
                        return (provider, nil, error.localizedDescription)
                    }
                }
            }
            var results: [MusicProvider: (value: [Item]?, error: String?)] = [:]
            for await (provider, value, error) in group {
                guard token == revision else { return results }
                results[provider] = (value, error)
            }
            return results
        }
    }
}
