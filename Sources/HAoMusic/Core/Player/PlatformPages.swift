import Foundation

/// The same album / artist on another platform (Phase 4, N7 — Coda's
/// PlatformPages, rewritten, not copied): given the page the listener
/// is on, which providers offer the same album or artist, found by
/// keyword search + Phase 3 identity matching (strict: album =
/// name + reciprocal main artist + size tolerance; artist = shared
/// name spellings; decorated names never match).
///
/// Lookup is lazy and idempotent: the detail page calls prepare()
/// one second after its content lands (fast push/pop never fires a
/// lookup), and opening the 「切换平台」 menu calls it immediately.
/// Matches and misses are cached for one hour — a platform that
/// gains the album mid-session is found again on the next visit,
/// and a taken-down page stops being offered (§10.34).
@MainActor
final class PlatformPages: ObservableObject {
    static let shared = PlatformPages()

    /// Negative and positive entries live one hour.
    static let cacheLifetime: TimeInterval = 3_600

    enum Kind: Hashable {
        case album
        case artist
    }

    /// One page on one platform, ready to replace the current one.
    struct Page: Hashable {
        let kind: Kind
        let id: Int
        let provider: MusicProvider
        let name: String
    }

    /// The page these caches describe.
    struct PageKey: Hashable {
        let kind: Kind
        let id: Int
        let provider: MusicProvider
    }

    /// Matched pages, keyed by provider, for the prepared key.
    @Published private(set) var pages: [MusicProvider: Page] = [:]
    /// Providers looked up and found to have no such page.
    @Published private(set) var missing: Set<MusicProvider> = []
    /// Providers whose lookup is still in flight.
    @Published private(set) var pending: Set<MusicProvider> = []

    private(set) var key: PageKey?

    /// True once every provider has answered for the prepared key.
    var isReady: Bool { key != nil && pending.isEmpty }

    /// Providers in the listener's order (PlatformOrderStore).
    var orderedProviders: [MusicProvider] {
        PlatformOrderStore.orderedProviders()
    }

    private var matchCache: [String: (page: Page, date: Date)] = [:]
    private var negativeCache: [String: Date] = [:]
    private var lookupTasks: [MusicProvider: Task<Void, Never>] = [:]

    /// The matched page on `provider` for the prepared key, if any.
    func page(for provider: MusicProvider) -> Page? {
        pages[provider]
    }

    /// Whether `provider` is known to have no such page.
    func isMissing(_ provider: MusicProvider) -> Bool {
        missing.contains(provider)
    }

    /// Prepares the platform matches for one page. Idempotent: repeat
    /// calls only fill gaps (providers with no fresh cache entry and
    /// no lookup in flight). Pass the source identity the page has
    /// already loaded — nil when it has not loaded yet, in which case
    /// this call does nothing and the page calls again after loading.
    func prepare(kind: Kind, id: Int, provider: MusicProvider, identity: SearchIdentity?, name: String) {
        guard let identity else { return }
        let pageKey = PageKey(kind: kind, id: id, provider: provider)
        if key != pageKey {
            key = pageKey
            pages = [:]
            missing = []
            pending = []
            lookupTasks.values.forEach { $0.cancel() }
            lookupTasks = [:]
        }
        for target in orderedProviders where target != provider {
            if pages[target] != nil { continue }
            if let cached = cachedPage(for: pageKey, target: target) {
                pages[target] = cached
                continue
            }
            if isNegativeFresh(for: pageKey, target: target) {
                missing.insert(target)
                continue
            }
            guard !pending.contains(target) else { continue }
            pending.insert(target)
            let task = Task {
                let page = await Self.findPage(kind: kind, target: target, identity: identity, name: name)
                guard !Task.isCancelled, self.key == pageKey else { return }
                self.pending.remove(target)
                if let page {
                    self.pages[target] = page
                    self.matchCache[self.cacheKey(pageKey, target)] = (page, Date())
                } else {
                    self.missing.insert(target)
                    self.negativeCache[self.cacheKey(pageKey, target)] = Date()
                }
            }
            lookupTasks[target] = task
        }
    }

    // MARK: - Lookup

    /// The first identity-matching page of `kind` on `target`, found
    /// by keyword search. The match is the reverse check too: the
    /// found page's own identity must match the source (C.2.5) —
    /// a same-named album by a different artist never stands in.
    static func findPage(kind: Kind, target: MusicProvider, identity: SearchIdentity, name: String) async -> Page? {
        let type: MusicAPI.SearchType = kind == .album ? .albums : .artists
        guard let result = try? await PlatformMusicAPI.shared.search(
            provider: target, keyword: name, type: type, limit: 5, offset: 0) else { return nil }
        switch kind {
        case .album:
            for album in result.albums ?? [] {
                guard let candidate = SearchIdentity.album(album), identity.matches(candidate) else { continue }
                return Page(kind: .album, id: album.id, provider: target, name: album.name)
            }
        case .artist:
            for artist in result.artists ?? [] {
                guard let candidate = SearchIdentity.artist(artist), identity.matches(candidate) else { continue }
                return Page(kind: .artist, id: artist.id, provider: target, name: artist.name)
            }
        }
        return nil
    }

    // MARK: - Cache

    /// Whether a cache entry from `date` is still fresh. One place
    /// for the rule, so the tests can pin the boundary.
    static func isFresh(date: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(date) < cacheLifetime
    }

    private func cacheKey(_ key: PageKey, _ target: MusicProvider) -> String {
        "\(key.kind)-\(key.id)-\(key.provider.rawValue)-\(target.rawValue)"
    }

    private func cachedPage(for key: PageKey, target: MusicProvider) -> Page? {
        guard let entry = matchCache[cacheKey(key, target)],
              Self.isFresh(date: entry.date) else { return nil }
        return entry.page
    }

    private func isNegativeFresh(for key: PageKey, target: MusicProvider) -> Bool {
        guard let date = negativeCache[cacheKey(key, target)] else { return false }
        return Self.isFresh(date: date)
    }
}
