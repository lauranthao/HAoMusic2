import Combine
import Foundation

/// Uses every enabled account at once, in the user's platform order. The first
/// enabled account backs the app's default request context; every page shows
/// all platforms, so no account is singled out to the user.
///
/// (Phase 5, N2: aggregate mode core. Additive: this mode only adds aggregate
/// browsing in the library — per-platform homes stay exactly as they are
/// (chen 2026-11-29 "每一个音乐的首页都不一样" + 方案 C). The platform order
/// is NOT duplicated here: it lives in PlatformOrderStore (Phase 4).
///
/// The single-active-provider invariant is NOT broken: the base provider
/// (MusicProviderContext + AccountStore) still owns single-account pages.
/// Aggregate loads reach other platforms through MusicProviderContext.scope
/// + the session model (MusicAccountManager.useSession / liveUserID), never
/// by switching the base. Toggling a non-base platform never fires
/// AccountStore.changeProvider: adoptBase() is a no-op while the current
/// base is still a valid candidate, so no wipe happens on an aggregate
/// toggle. A base change only happens when the base itself stops being a
/// candidate (e.g. the user switches it off) — and then the outgoing
/// base's data is preserved in its snapshot + saved account, not deleted.)
@MainActor
final class AggregateMode: ObservableObject {
    static let shared = AggregateMode()

    struct Library {
        let userID: String
        var playlists: [PlaylistSummary] = []
        var likedIDs: Set<Int> = []
        var error: String?
    }

    /// Platforms whose accounts are signed in but switched off.
    @Published private(set) var disabledProviders: Set<MusicProvider>
    /// Platforms switched on without an account: browsed as a guest.
    @Published private(set) var guestProviders: Set<MusicProvider>
    /// Libraries of the platforms other than the active one, which `AccountStore` owns.
    @Published private(set) var libraries: [MusicProvider: Library] = [:]
    @Published private(set) var loadingProviders: Set<MusicProvider> = []
    /// Aggregate browsing in the library: merged collections and
    /// per-platform playlist rows. Per-platform homes never change.
    @Published var isAggregateBrowsing: Bool {
        didSet { defaults.set(isAggregateBrowsing, forKey: Self.browsingKey) }
    }
    /// Aggregate browsing on the home tab: the featured row plus every
    /// enabled platform's sections (Phase 6, N3). Default off: the
    /// per-platform home stays the default, the aggregate is opt-in.
    @Published var isAggregateHome: Bool {
        didSet { defaults.set(isAggregateHome, forKey: Self.homeKey) }
    }
    /// Aggregate browsing on the explore tab: merged categories plus the
    /// all-platform charts (Phase 6, N5). Default off, same as home.
    @Published var isAggregateExplore: Bool {
        didSet { defaults.set(isAggregateExplore, forKey: Self.exploreKey) }
    }
    private var gates: [MusicProvider: PanelRefreshGate] = [:]
    private var pendingLikes: Set<Int> = []
    private var account: AccountStore { .shared }
    private var manager: MusicAccountManager { .shared }
    private var order: [MusicProvider] { PlatformOrderStore.shared.order }

    private static let disabledKey = "music.aggregate.disabledProviders"
    private static let guestKey = "music.aggregate.guestProviders"
    private static let browsingKey = "music.aggregate.browsing"
    private static let homeKey = "music.aggregate.home"
    private static let exploreKey = "music.aggregate.explore"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        disabledProviders = Set((defaults.stringArray(forKey: Self.disabledKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        guestProviders = Set((defaults.stringArray(forKey: Self.guestKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        isAggregateBrowsing = defaults.bool(forKey: Self.browsingKey)
        isAggregateHome = defaults.bool(forKey: Self.homeKey)
        isAggregateExplore = defaults.bool(forKey: Self.exploreKey)
    }

    /// Signed-in and enabled platforms, in the user's order.
    var providers: [MusicProvider] {
        order.filter { isEnabled($0) && userID(of: $0) != nil }
    }

    /// Enabled platforms whose recommendations and charts are aggregated:
    /// the signed-in ones plus those switched on as a guest.
    var browsingProviders: [MusicProvider] {
        order.filter { isEnabled($0) && (userID(of: $0) != nil || guestProviders.contains($0)) }
    }

    /// Search needs no account: every platform, in the user's order.
    var searchProviders: [MusicProvider] { order }

    /// Whether a platform is browsed without signing in.
    func isGuest(_ provider: MusicProvider) -> Bool { userID(of: provider) == nil }

    /// Whether any signed-in, enabled platform has a music cloud drive.
    var hasCloud: Bool { providers.contains { $0.supports(.cloud) } }

    /// The account each platform is used with.
    func account(of provider: MusicProvider) -> MusicAccount? {
        guard let userID = userID(of: provider) else { return nil }
        return manager.accounts.first { $0.provider == provider && $0.userID == userID }
    }

    func userID(of provider: MusicProvider) -> String? {
        if provider == account.provider {
            return account.isLoggedIn ? account.displayUserID : nil
        }
        return manager.liveUserID(of: provider)
    }

    // MARK: - Enabling

    func isEnabled(_ provider: MusicProvider) -> Bool { !disabledProviders.contains(provider) }

    /// Whether any account is signed in and enabled.
    var hasLibrary: Bool { !providers.isEmpty }

    /// Whether this account's playlists and recommendations are shown.
    func isUsing(_ item: MusicAccount) -> Bool {
        isEnabled(item.provider) && (manager.currentID == item.id || manager.liveUserID(of: item.provider) == item.userID)
    }

    /// A platform uses one account at a time: enabling a second one replaces the first.
    /// Toggling a non-base platform never moves the base (adoptBase() no-ops
    /// while the base is valid), so no AccountStore wipe fires on this path.
    func toggle(_ item: MusicAccount) async throws {
        if isUsing(item) {
            setEnabled(false, provider: item.provider)
            await adoptBase()
        } else {
            if item.provider == account.provider {
                try await manager.makeBase(item)
            } else {
                try manager.useSession(of: item)
            }
            setEnabled(true, provider: item.provider)
            await adoptBase()
            await refresh(force: true)
        }
        account.objectWillChange.send()
    }

    /// Whether a platform without an account is switched on.
    func isUsingGuest(_ provider: MusicProvider) -> Bool { isEnabled(provider) && guestProviders.contains(provider) }

    /// Switches a platform without an account on or off; its content is browsed as a guest.
    func toggleGuest(_ provider: MusicProvider) {
        let enable = !isUsingGuest(provider)
        if enable { guestProviders.insert(provider) } else { guestProviders.remove(provider) }
        defaults.set(guestProviders.map(\.rawValue).sorted(), forKey: Self.guestKey)
        if enable { setEnabled(true, provider: provider) }
        account.objectWillChange.send()
    }

    func setEnabled(_ enabled: Bool, provider: MusicProvider) {
        guard enabled != isEnabled(provider) else { return }
        if enabled { disabledProviders.remove(provider) } else { disabledProviders.insert(provider) }
        defaults.set(disabledProviders.map(\.rawValue).sorted(), forKey: Self.disabledKey)
        gates[provider]?.invalidate()
        if !enabled {
            libraries[provider] = nil
            loadingProviders.remove(provider)
        }
        account.objectWillChange.send()
    }

    // MARK: - Default request context

    /// Keeps the app's default request context on the first enabled account in
    /// the user's order. True when another account was adopted. A no-op while
    /// the current base is still an enabled, signed-in candidate — that is
    /// what keeps aggregate toggles from wiping the base library.
    @discardableResult
    func adoptBase() async -> Bool {
        guard !manager.isSwitching else { return false }
        let saved = Set(manager.accounts.map(\.provider))
        let candidates = order.filter {
            isEnabled($0) && (saved.contains($0) || ($0 == account.provider && account.hasAuthCookie))
        }
        guard let target = candidates.first else { return false }
        guard target != account.provider || !account.hasAuthCookie else { return false }
        let owned = manager.accounts.filter { $0.provider == target }
        let live = manager.liveUserID(of: target)
        guard let item = owned.first(where: { $0.userID == live }) ?? owned.last else { return false }
        do { try await manager.makeBase(item) } catch { return false }
        return true
    }

    // MARK: - Library

    func invalidate() { gates.values.forEach { $0.invalidate() } }

    /// Loads the other platforms side by side; a slow one never holds back the rest.
    func refresh(force: Bool = false) async {
        manager.restoreInactiveSessions()
        let active = providers.filter { $0 != account.provider }
        for provider in libraries.keys where !active.contains(provider) { libraries[provider] = nil }
        await withTaskGroup(of: Void.self) { group in
            for provider in active { group.addTask { await self.load(provider, force: force) } }
        }
    }

    private func load(_ provider: MusicProvider, force: Bool) async {
        guard let userID = userID(of: provider) else { return }
        if libraries[provider]?.userID != userID { libraries[provider] = Library(userID: userID) }
        let gate = gates[provider] ?? PanelRefreshGate()
        gates[provider] = gate
        guard let ticket = gate.begin(key: "\(provider.rawValue):\(userID)", lifetime: 300, force: force) else { return }
        loadingProviders.insert(provider)
        var success = false
        defer {
            if gate.isCurrent(ticket) { loadingProviders.remove(provider) }
            gate.finish(ticket, success: success)
        }
        do {
            try await MusicProviderContext.scope(provider) {
                if provider == .qq, await QQMusicAuth.shared.refreshCredentialIfNeeded() {
                    manager.syncLiveSession(of: .qq)
                }
                let playlists = try await MusicAPI.userPlaylists(uid: Int(userID) ?? 0)
                guard accepts(ticket, gate, provider, userID) else { return }
                libraries[provider]?.playlists = playlists
                account.objectWillChange.send()
                let liked: [Int]
                if provider == .netease || provider == .qq {
                    liked = try await MusicAPI.likedTrackIDs(uid: Int(userID) ?? 0)
                } else if let likedList = playlists.first(where: \.isLikedSongsList) {
                    let likedTracks = try await PlatformMusicAPI.shared.playlistDetail(id: likedList.id).playlist.tracks
                    PlatformMusicAPI.shared.rememberLikedCover(id: likedList.id, firstTrack: likedTracks.first)
                    liked = likedTracks.map(\.id)
                } else { liked = [] }
                guard accepts(ticket, gate, provider, userID) else { return }
                if pendingLikes.isEmpty { libraries[provider]?.likedIDs = Set(liked) }
                libraries[provider]?.error = nil
                success = true
            }
        } catch is CancellationError { return }
        catch {
            guard accepts(ticket, gate, provider, userID) else { return }
            libraries[provider]?.error = error.localizedDescription
        }
        account.objectWillChange.send()
    }

    private func accepts(_ ticket: PanelRefreshGate.Ticket, _ gate: PanelRefreshGate,
                         _ provider: MusicProvider, _ userID: String) -> Bool {
        isEnabled(provider) && gate.accepts(ticket) && libraries[provider]?.userID == userID
    }

    /// A platform's 「我喜欢」 list, if it has loaded.
    func likedPlaylist(of provider: MusicProvider) -> PlaylistSummary? {
        if provider == account.provider { return account.likedSongsPlaylist }
        return libraries[provider]?.playlists.first(where: \.isLikedSongsList)
            .map { PlatformMusicAPI.shared.applyingLikedCover($0) }
    }

    /// A platform's whole library: 「我喜欢」 first, then created, then saved playlists.
    func playlists(of provider: MusicProvider) -> [PlaylistSummary] {
        let all = provider == account.provider ? account.userPlaylists : libraries[provider]?.playlists ?? []
        let liked = provider == account.provider ? account.likedSongsPlaylist?.id : all.first(where: \.isLikedSongsList)?.id
        return all.filter { $0.id == liked }.map { PlatformMusicAPI.shared.applyingLikedCover($0) }
            + all.filter { $0.id != liked && isCreated($0, on: provider) }
            + all.filter { $0.id != liked && !isCreated($0, on: provider) }
    }

    /// 「我喜欢」 first, then the platform's own playlists.
    func createdPlaylists(of provider: MusicProvider) -> [PlaylistSummary] {
        if provider == account.provider {
            guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
            return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
        }
        let all = libraries[provider]?.playlists ?? []
        let liked = all.first(where: \.isLikedSongsList)
        let created = all.filter { $0.id != liked?.id && isCreated($0, on: provider) }
        return (liked.map { [PlatformMusicAPI.shared.applyingLikedCover($0)] } ?? []) + created
    }

    /// Saved (subscribed) playlists, without 「我喜欢」 and without created ones.
    func subscribedPlaylists(of provider: MusicProvider) -> [PlaylistSummary] {
        if provider == account.provider { return account.subscribedPlaylists }
        let all = libraries[provider]?.playlists ?? []
        let liked = all.first(where: \.isLikedSongsList)
        return all.filter { $0.id != liked?.id && !isCreated($0, on: provider) }
    }

    func isCreated(_ playlist: PlaylistSummary, on provider: MusicProvider) -> Bool {
        if provider == account.provider {
            return playlist.id == account.likedSongsPlaylist?.id || account.createdPlaylists.contains { $0.id == playlist.id }
        }
        if playlist.isLikedSongsList { return true }
        if playlist.subscribed { return false }
        return provider == .qishui || owns(creatorID: playlist.creator?.userId, on: provider)
    }

    /// NetEase reports its own user IDs; the other platforms' lists carry the active profile.
    func owns(creatorID: Int?, on provider: MusicProvider) -> Bool {
        guard let creatorID else { return false }
        if provider == .netease, provider != account.provider { return String(creatorID) == libraries[.netease]?.userID }
        return creatorID == account.profile?.userId
    }

    // MARK: - Favorites

    func isLiked(_ trackID: Int) -> Bool {
        if account.likedTrackIDs.contains(trackID) { return true }
        return libraries.values.contains { $0.likedIDs.contains(trackID) }
    }

    func likedIDs(of provider: MusicProvider) -> Set<Int> {
        provider == account.provider ? account.likedTrackIDs : libraries[provider]?.likedIDs ?? []
    }

    /// Optimistic like on a non-base platform, with rollback on failure.
    /// The base platform keeps its own toggleLike (QQ collection-write
    /// limits, session handling); this path is only for the others.
    func toggleLike(trackID: Int, on provider: MusicProvider) async {
        guard provider.supportsFavoriteChanges else { return }
        if provider == account.provider {
            await account.toggleLike(trackID: trackID)
            return
        }
        guard libraries[provider] != nil else {
            ToastCenter.shared.show(String(localized: "启用\(provider.name)账号后即可收藏歌曲"))
            return
        }
        // A cookie-imported QQ login can never complete a collection write.
        if provider == .qq, !QQMusicAuth.shared.supportsCollectionWrites {
            QQMusicAuth.shared.showCollectionLimitationNoticeIfNeeded(force: true)
            return
        }
        guard pendingLikes.insert(trackID).inserted else { return }
        defer {
            pendingLikes.remove(trackID)
            gates[provider]?.invalidate()
        }
        gates[provider]?.invalidate()
        let like = !isLiked(trackID)
        let userID = libraries[provider]?.userID
        set(trackID, liked: like, on: provider)
        do {
            try await MusicProviderContext.scope(provider) { try await MusicAPI.likeTrack(id: trackID, like: like) }
        } catch {
            guard libraries[provider]?.userID == userID else { return }
            set(trackID, liked: !like, on: provider)
            ToastCenter.shared.show(error.localizedDescription)
        }
        NowPlayingManager.shared.refreshLikeState()
    }

    private func set(_ trackID: Int, liked: Bool, on provider: MusicProvider) {
        if liked { libraries[provider]?.likedIDs.insert(trackID) } else { libraries[provider]?.likedIDs.remove(trackID) }
        account.objectWillChange.send()
    }
}
