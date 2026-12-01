import Combine
import Foundation

/// Login state and the user's library: profile, liked track IDs, playlists.
@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()

    @Published private(set) var provider = MusicProviderContext.shared.current
    @Published private(set) var sessionRevision = UUID()
    @Published var profile: UserProfile?
    @Published var likedTrackIDs: Set<Int> = []
    @Published var userPlaylists: [PlaylistSummary] = []
    @Published var likedAlbums: [AlbumSummary] = []
    @Published var likedArtists: [ArtistSummary] = []
    @Published var isBootstrapped = false
    /// The last library load failure, if any, so the add-to-playlist sheet
    /// (and the 我的 page) can show a retry instead of an empty list.
    /// Cleared on the next successful load; a network reconnect already
    /// re-runs the load.
    @Published private(set) var libraryErrorMessage: String?
    /// The last sublists (liked albums / followed artists) load failure,
    /// if any, so 我的收藏 can show a retry instead of an empty list.
    /// Cleared when a load starts and on the next successful load; a
    /// failed load keeps the previous lists. Only failures of fetches
    /// this provider supports count — 酷狗 has no liked-albums endpoint,
    /// so its unsupported albums fetch is not a failure.
    @Published private(set) var sublistsErrorMessage: String?

    var isLoggedIn: Bool { hasAuthCookie && profile != nil }
    private var currentAuthenticationFingerprint: String? {
        if provider == .netease { return MusicClient.shared.authenticationFingerprint }
        guard hasAuthCookie else { return nil }
        return "\(provider.rawValue):\(MusicProviderContext.shared.ticket)"
    }
    var hasAuthCookie: Bool {
        switch provider {
        case .netease: return MusicClient.shared.isLoggedIn
        case .qq: return QQMusicAuth.shared.isLoggedIn
        case .qishui: return QishuiMusicAPI.shared.isLoggedIn
        case .bodian: return BodianMusicAPI.shared.isLoggedIn
        case .kugou: return KugouMusicAuth.shared.isLoggedIn
        }
    }
    var authenticatedAccountID: Int? {
        // NetEase-only on purpose: login sync (LoginKey seal, MUSIC_U cookies)
        // and the NetEase-only feature gates (comment likes, blacklist) read
        // this value. Playback sync for every provider uses
        // authenticatedPlaybackAccountID below instead.
        guard provider == .netease, isLoggedIn, profileBinding == currentAuthenticationFingerprint else { return nil }
        return profile?.userId
    }
    /// Stable positive account identity for playback sync, for every provider.
    /// Non-NetEase profile.userId values are negative identifier() hashes, so
    /// the old NetEase-only accessor above made every non-NetEase sync resume
    /// throw accountMismatch. Canonicalising here (and in validateAccess) is
    /// what lets QQ/酷狗/汽水/波点 resume a synced session.
    var authenticatedPlaybackAccountID: Int? {
        guard isLoggedIn, profileBinding == currentAuthenticationFingerprint else { return nil }
        return PlaybackSession.canonicalAccountID(profile?.userId)
    }
    var vipType: Int { profile?.vipType ?? 0 }
    var displayUserID: String {
        switch provider {
        case .netease: return profile.map { String($0.userId) } ?? ""
        case .qq: return QQMusicAuth.shared.uin
        case .qishui: return QishuiMusicAPI.shared.userID
        case .bodian: return BodianMusicAPI.shared.userID
        case .kugou: return KugouMusicAuth.shared.userId
        }
    }
    var offlineScope: String? {
        guard hasAuthCookie else { return provider == .netease ? "guest" : "\(provider.rawValue):guest" }
        guard profileBinding == currentAuthenticationFingerprint else { return nil }
        return profile.map { "\(provider.rawValue):\($0.userId)" }
    }
    private var mutationRevision = 0
    private var pendingLikes = 0
    private var pendingPlatformLikes: [Int: UUID] = [:]
    private var profileBinding: String?
    private var bootstrapGeneration = 0
    private var playlistSyncTask: Task<Void, Never>?
    private var playlistSyncID = UUID()
    private var networkObserver: AnyCancellable?
    private var qqRenewalTask: Task<Void, Never>?

    var likedSongsPlaylist: PlaylistSummary? {
        if provider != .netease { return userPlaylists.first(where: \.isLikedSongsList) }
        return userPlaylists.first(where: \.isLikedSongsList) ?? userPlaylists.first
    }

    var createdPlaylists: [PlaylistSummary] {
        if provider == .qishui { return userPlaylists.filter { !$0.isLikedSongsList && !$0.subscribed } }
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId == uid && !$0.isLikedSongsList }
    }

    var subscribedPlaylists: [PlaylistSummary] {
        if provider == .qishui { return userPlaylists.filter(\.subscribed) }
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId != uid }
    }

    private init() {
        // 快照按 provider 分文件：QQ 的 uin 与网易 userId 不在同一 ID
        // 空间，不共用文件；加载时用各家稳定的登录身份校验，不用
        // MusicProviderContext 的 ticket（每启动变一次，快照永不过期）。
        if let fingerprint = snapshotFingerprint(for: provider),
           let snapshot = AccountSnapshotStorage.shared.load(provider: provider, fingerprint: fingerprint) {
            profile = snapshot.profile
            likedTrackIDs = snapshot.likedTrackIDs
            userPlaylists = snapshot.playlists
            profileBinding = currentAuthenticationFingerprint
        }
    }

    /// Stable per-account snapshot identity: the NetEase MUSIC_U binding,
    /// otherwise the platform's own persisted login id. The provider
    /// ticket is deliberately not used — it is a fresh UUID every launch.
    private func snapshotFingerprint(for provider: MusicProvider) -> String? {
        switch provider {
        case .netease: return MusicClient.shared.authenticationFingerprint
        case .qq: return QQMusicAuth.shared.isLoggedIn ? "qq:\(QQMusicAuth.shared.uin)" : nil
        case .kugou: return KugouMusicAuth.shared.isLoggedIn ? "kugou:\(KugouMusicAuth.shared.userId)" : nil
        case .qishui: return QishuiMusicAPI.shared.isLoggedIn ? "qishui:\(QishuiMusicAPI.shared.userID)" : nil
        case .bodian: return BodianMusicAPI.shared.isLoggedIn ? "bodian:\(BodianMusicAPI.shared.userID)" : nil
        }
    }

    func changeProvider(_ value: MusicProvider) async {
        bootstrapGeneration += 1
        cancelPlaylistSync()
        qqRenewalTask?.cancel()
        qqRenewalTask = nil
        provider = value
        sessionRevision = UUID()
        pendingPlatformLikes = [:]
        profileBinding = nil
        profile = nil
        likedTrackIDs = []; userPlaylists = []; likedAlbums = []; likedArtists = []
        PlayerService.shared.activateAccount(scope: offlineScope)
        DownloadManager.shared.activate(accountScope: offlineScope)
        await bootstrap()
    }

    /// Called at launch and after login succeeds.
    func bootstrap() async {
        observeLibraryNetwork()
        if provider != .netease { await bootstrapPlatform(); return }
        bootstrapGeneration += 1
        let generation = bootstrapGeneration
        defer { if generation == bootstrapGeneration { isBootstrapped = true } }
        guard hasAuthCookie else { applyProfile(nil, binding: nil); return }
        if profileBinding != MusicClient.shared.authenticationFingerprint { applyProfile(nil, binding: nil) }
        await refreshCookieIfNeeded()
        guard generation == bootstrapGeneration, let binding = MusicClient.shared.authenticationFingerprint else { return }
        if profileBinding != binding { applyProfile(nil, binding: nil) }
        do {
            let fetched = try await MusicAPI.userAccount()
            guard generation == bootstrapGeneration, binding == MusicClient.shared.authenticationFingerprint else { return }
            applyProfile(fetched, binding: binding)
            saveSnapshot()
        } catch {
            return
        }
        try? MusicAccountManager.shared.rememberCurrent()
        await refreshLibrary()
    }

    private func bootstrapPlatform() async {
        bootstrapGeneration += 1
        let generation = bootstrapGeneration
        defer { if generation == bootstrapGeneration { isBootstrapped = true } }
        guard hasAuthCookie else { applyProfile(nil, binding: nil); return }
        if provider == .qq {
            await QQMusicAuth.shared.refreshCredentialIfNeeded()
            guard generation == bootstrapGeneration, provider == .qq, hasAuthCookie else { return }
            scheduleQQCredentialRenewal()
        }
        guard let cached = platformProfile(), generation == bootstrapGeneration else { return }
        applyProfile(cached, binding: currentAuthenticationFingerprint)
        if provider == .qq { QQMusicAuth.shared.showCollectionLimitationNoticeIfNeeded() }
        try? MusicAccountManager.shared.rememberCurrent()
        if provider == .qq || provider == .qishui {
            // 先用缓存资料显示，再向平台拉取真实昵称和头像
            let active = provider
            if active == .qq { await QQMusicAuth.shared.fetchProfile() } else { await QishuiMusicAPI.shared.refreshProfile() }
            guard generation == bootstrapGeneration, provider == active, hasAuthCookie else { return }
            if let refreshed = platformProfile(), refreshed != cached {
                applyProfile(refreshed, binding: currentAuthenticationFingerprint)
                try? MusicAccountManager.shared.rememberCurrent()
            }
        }
        await refreshPlatformLibrary()
        if generation == bootstrapGeneration, provider.supports(.collectionArtists) { await refreshSublists() }
    }

    /// Keeps the active QQ login alive: renews musickey ahead of expiry while the app runs.
    /// The sleep uses the continuous clock, so a check overdue after system sleep or app
    /// suspension fires as soon as the app runs again.
    private func scheduleQQCredentialRenewal() {
        qqRenewalTask?.cancel()
        qqRenewalTask = Task { [weak self] in
            let auth = QQMusicAuth.shared
            while !Task.isCancelled, let delay = auth.nextRenewalCheckDelay() {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.provider == .qq, auth.isLoggedIn else { return }
                if await auth.refreshCredentialIfNeeded(), self.provider == .qq {
                    try? MusicAccountManager.shared.rememberCurrent()
                }
            }
        }
    }

    private func platformProfile() -> UserProfile? {
        let userID: String, nickname: String, avatar: String?
        switch provider {
        case .qishui: (userID, nickname, avatar) = (QishuiMusicAPI.shared.userID, QishuiMusicAPI.shared.nickname, QishuiMusicAPI.shared.credentials["avatar"])
        case .bodian: (userID, nickname, avatar) = (BodianMusicAPI.shared.userID, BodianMusicAPI.shared.nickname, BodianMusicAPI.shared.avatarURL)
        case .qq: (userID, nickname, avatar) = (QQMusicAuth.shared.uin, QQMusicAuth.shared.nickname, QQMusicAuth.shared.exportedCredentials["logo"])
        case .kugou, .netease: (userID, nickname, avatar) = (KugouMusicAuth.shared.userId, KugouMusicAuth.shared.nickname, KugouMusicAuth.shared.avatarURL?.absoluteString)
        }
        let vip = provider == .kugou ? KugouMusicAuth.shared.vipType : 0
        let id = PlatformMusicAPI.identifier(provider: provider, kind: "account", value: userID)
        var object: [String: Any] = ["userId": id, "nickname": nickname.isEmpty ? "\(provider.name)用户 \(userID)" : nickname, "vipType": vip]
        object["avatarUrl"] = avatar
        return try? PlatformMusicAPI.decode(UserProfile.self, object)
    }

    private func refreshPlatformLibrary() async {
        guard isLoggedIn else { return }
        let mutation = mutationRevision
        let ticket = MusicProviderContext.shared.ticket
        do {
            let playlists = try await PlatformMusicAPI.shared.userPlaylists()
            try MusicProviderContext.shared.check(ticket)
            userPlaylists = playlists
            if provider == .qq {
                let favorites = try await PlatformMusicAPI.shared.favorites()
                try MusicProviderContext.shared.check(ticket)
                guard mutation == mutationRevision, pendingPlatformLikes.isEmpty else { return }
                likedTrackIDs = Set(favorites.map(\.id))
            } else if let liked = playlists.first(where: \.isLikedSongsList) {
                let favorites = try await PlatformMusicAPI.shared.playlistDetail(id: liked.id).playlist.tracks
                try MusicProviderContext.shared.check(ticket)
                guard mutation == mutationRevision,
                      (provider != .qishui && provider != .bodian) || pendingPlatformLikes.isEmpty else { return }
                likedTrackIDs = Set(favorites.map(\.id))
            } else if provider == .qishui {
                guard mutation == mutationRevision, pendingPlatformLikes.isEmpty else { return }
                likedTrackIDs = []
            }
            if provider == .qishui || provider == .qq || provider == .bodian { NowPlayingManager.shared.refreshLikeState() }
            syncPlaylistContents()
            libraryErrorMessage = nil
            saveSnapshot()
        } catch is CancellationError { return }
        catch { libraryErrorMessage = error.localizedDescription }
    }

    func refreshLibrary() async {
        if provider != .netease { await refreshPlatformLibrary(); return }
        guard let uid = profile?.userId else { return }
        async let playlists = try? MusicAPI.userPlaylists(uid: uid)
        async let liked = try? MusicAPI.likedTrackIDs(uid: uid)
        // The 我的 page reads likedAlbums/likedArtists too; they used to load
        // only when 收藏 opened, so its shelves stayed empty until then.
        async let sublists = refreshSublists()
        let (fetchedPlaylists, fetchedLiked, _) = await (playlists, liked, sublists)
        guard profile?.userId == uid, profileBinding == MusicClient.shared.authenticationFingerprint else { return }
        // 02-F-15 (NetEase branch): the non-NetEase branch records its error in
        // libraryErrorMessage; this branch used try? and swallowed failures, so
        // the 我的-page banner never appeared for NetEase. Either fetch failing
        // means the library shown is stale.
        libraryErrorMessage = (fetchedPlaylists == nil || fetchedLiked == nil)
            ? String(localized: "曲库加载失败，请检查网络后重试") : nil
        userPlaylists = fetchedPlaylists ?? userPlaylists
        if let ids = fetchedLiked { likedTrackIDs = Set(ids) }
        saveSnapshot()
        syncPlaylistContents()
    }

    private func observeLibraryNetwork() {
        guard networkObserver == nil else { return }
        networkObserver = DownloadManager.shared.$network.map(\.connected).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                if connected { Task { await self.refreshLibrary() } }
                else { self.cancelPlaylistSync() }
            }
    }

    private func cancelPlaylistSync() {
        playlistSyncID = UUID()
        playlistSyncTask?.cancel()
        playlistSyncTask = nil
    }

    private func syncPlaylistContents() {
        guard playlistSyncTask == nil, let scope = offlineScope, profile != nil else { return }
        let ticket = UUID()
        playlistSyncID = ticket
        let playlists = userPlaylists.sorted { $0.isLikedSongsList && !$1.isLikedSongsList }
        playlistSyncTask = Task(priority: .utility) { [weak self] in
            defer { if self?.playlistSyncID == ticket { self?.playlistSyncTask = nil } }
            for playlist in playlists {
                guard !Task.isCancelled, self?.offlineScope == scope else { return }
                let network = DownloadManager.shared.network
                guard !network.isKnown || network.connected else { return }
                let model = PlaylistContent(playlistID: playlist.id)
                await model.load(summary: playlist, background: true)
            }
        }
    }

    func refreshSublists() async {
        guard isLoggedIn else { likedAlbums = []; likedArtists = []; sublistsErrorMessage = nil; return }
        // 开始加载时清零：上一次的失败态不留到新一次加载。
        sublistsErrorMessage = nil
        let scope = offlineScope
        let albums: [AlbumSummary]?
        let artists: [ArtistSummary]?
        if provider == .netease {
            async let fetchedAlbums = try? MusicAPI.likedAlbums()
            async let fetchedArtists = try? MusicAPI.likedArtists()
            (albums, artists) = await (fetchedAlbums, fetchedArtists)
        } else {
            async let fetchedAlbums = try? PlatformMusicAPI.shared.collectionAlbums()
            async let fetchedArtists = try? PlatformMusicAPI.shared.collectionArtists()
            (albums, artists) = await (fetchedAlbums, fetchedArtists)
        }
        guard scope == offlineScope else { return }
        // 取消不记错：取消只是不写回，不是加载失败。
        guard !Task.isCancelled else { return }
        // 只把本平台支持的项计入失败：酷狗没有收藏专辑接口
        // （MusicServiceCatalog collectionAlbums 的 kugou 为 nil），
        // collectionAlbums() 会直接抛 unsupported，那不是失败。
        let albumsFailed = provider.supports(.collectionAlbums) && albums == nil
        let artistsFailed = provider.supports(.collectionArtists) && artists == nil
        sublistsErrorMessage = (albumsFailed || artistsFailed)
            ? String(localized: "收藏加载失败，请检查网络后重试") : nil
        likedAlbums = albums ?? likedAlbums
        likedArtists = artists ?? likedArtists
    }

    func isLiked(_ trackID: Int) -> Bool {
        likedTrackIDs.contains(trackID)
    }

    func toggleLike(trackID: Int) async {
        guard provider.supportsFavoriteChanges else { return }
        guard isLoggedIn else {
            ToastCenter.shared.show(String(localized: "登录后即可收藏歌曲"))
            return
        }
        // A cookie-imported QQ login can never complete a collection write;
        // say so on every tap instead of running the full failure chain (and
        // rolling the optimistic heart back) — silence after the first notice
        // reads as "broken" when the user taps again.
        if provider == .qq, !QQMusicAuth.shared.supportsCollectionWrites {
            QQMusicAuth.shared.showCollectionLimitationNoticeIfNeeded(force: true)
            return
        }
        let serialize = provider == .qishui || provider == .qq || provider == .bodian
        let session = sessionRevision
        if serialize {
            guard pendingPlatformLikes[trackID] == nil else {
                ToastCenter.shared.show(String(localized: "正在处理收藏，请稍候"))
                return
            }
            pendingPlatformLikes[trackID] = session
        }
        mutationRevision += 1
        pendingLikes += 1
        defer {
            if serialize, pendingPlatformLikes[trackID] == session { pendingPlatformLikes[trackID] = nil }
            pendingLikes -= 1
            mutationRevision += 1
        }
        let like = !likedTrackIDs.contains(trackID)
        let scope = offlineScope
        // Optimistic update
        if like { likedTrackIDs.insert(trackID) } else { likedTrackIDs.remove(trackID) }
        do {
            if provider == .netease {
                try await MusicAPI.likeTrack(id: trackID, like: like)
            } else {
                try await PlatformMusicAPI.shared.like(id: trackID, liked: like)
            }
        } catch {
            // 只在内存仍停在本次乐观值时才回滚：切平台/重登已经清掉并重拉
            // 过 likedTrackIDs 时，当前值就是服务端真相，不动它；还在旧值
            // 上时，无论 session/scope 变没变都回滚，不留错误的乐观心形。
            if likedTrackIDs.contains(trackID) == like {
                if like { likedTrackIDs.remove(trackID) } else { likedTrackIDs.insert(trackID) }
            }
            ToastCenter.shared.show(error.localizedDescription)
        }
        guard session == sessionRevision, scope == offlineScope else { return }
        saveSnapshot()
        NowPlayingManager.shared.refreshLikeState()
    }

    /// Revoke by default. A login another device still offers is kept alive
    /// for it; sync still withdraws this device's record after sign-out.
    func logout() async throws {
        try MusicAccountManager.shared.forgetCurrent()
        PlayerService.shared.resetForMusicAccountChange()
        if provider != .netease {
            if provider == .qishui { try QishuiMusicAPI.shared.logout() }
            else if provider == .bodian { try BodianMusicAPI.shared.logout() }
            else if provider == .qq { QQMusicAuth.shared.logout() } else { KugouMusicAuth.shared.logout() }
            AccountSnapshotStorage.shared.clear(provider: provider)
            MusicProviderContext.shared.activate(provider)
            await changeProvider(provider)
            return
        }
        let cookies = MusicClient.shared.authenticationCookies()
        let revokeSession = SyncService.shared.shouldRevokeLoginSession(accountID: authenticatedAccountID)
        try MusicClient.shared.clearAuthCookies()
        bootstrapGeneration += 1
        AccountSnapshotStorage.shared.clear(provider: .netease)
        applyProfile(nil, binding: nil)
        if revokeSession { try await MusicAPI.logout(detachedCookies: cookies) }
    }

    /// Verify a received session in isolation. A failed or superseded import must
    /// leave the current device's cookies, profile and library intact.
    func importLogin(accountID: Int, cookies: [String: String], authorization: () -> Bool) async throws {
        guard accountID > 0, cookies["MUSIC_U"]?.isEmpty == false else { throw SyncError.invalidRecord }
        try Task.checkCancellation()
        guard authorization() else { throw CancellationError() }
        let generation = bootstrapGeneration
        let binding = MusicClient.shared.authenticationFingerprint
        let candidate = MusicClient(configuration: .ephemeral, persistsCookies: false)
        candidate.setCookies(cookies)
        guard let verified = try await MusicAPI.userAccount(using: candidate),
              verified.userId == accountID else { throw MusicAPIError.needLogin }
        try installLogin(.init(profile: verified, cookies: candidate.authenticationCookies()),
                         generation: generation, binding: binding, authorization: authorization)
    }

    func importCookieLogin(_ header: String, authorization: () -> Bool) async throws {
        try Task.checkCancellation()
        guard authorization() else { throw CancellationError() }
        let generation = bootstrapGeneration
        let binding = MusicClient.shared.authenticationFingerprint
        let verified = try await MusicAPI.loginWithCookie(header)
        try installLogin(verified, generation: generation, binding: binding, authorization: authorization)
    }

    private func installLogin(_ verified: MusicAPI.VerifiedLogin, generation: Int, binding: String?,
                              authorization: () -> Bool) throws {
        try Task.checkCancellation()
        guard authorization(), generation == bootstrapGeneration,
              binding == MusicClient.shared.authenticationFingerprint else { throw CancellationError() }
        try MusicClient.shared.replaceAuthentication(with: verified.cookies)
        bootstrapGeneration += 1
        PlayerService.shared.suspendForAccountChange()
        UserDefaults.standard.removeObject(forKey: "auth.lastCookieRefresh")
        applyProfile(verified.profile, binding: MusicClient.shared.authenticationFingerprint)
        saveSnapshot()
    }

    private func applyProfile(_ value: UserProfile?, binding: String?) {
        let oldID = profile?.userId
        profile = value
        profileBinding = binding
        if oldID != value?.userId {
            cancelPlaylistSync()
            likedTrackIDs = []
            userPlaylists = []
            likedAlbums = []
            likedArtists = []
            // The sublists error belongs to the old account's lists.
            sublistsErrorMessage = nil
            PlayerService.shared.activateAccount(scope: offlineScope)
        }
        DownloadManager.shared.activate(accountScope: offlineScope)
    }

    private func saveSnapshot() {
        guard let profile, let binding = snapshotFingerprint(for: provider) else { return }
        try? AccountSnapshotStorage.shared.save(.init(authenticationFingerprint: binding, profile: profile,
                                                      likedTrackIDs: likedTrackIDs, playlists: userPlaylists, savedAt: Date()),
                                                provider: provider)
    }

    /// Refresh the login cookie at most once per calendar day.
    private func refreshCookieIfNeeded() async {
        let key = "auth.lastCookieRefresh"
        let today = Calendar.current.startOfDay(for: .now).timeIntervalSince1970
        guard UserDefaults.standard.double(forKey: key) < today else { return }
        UserDefaults.standard.set(today, forKey: key)
        await MusicAPI.refreshLogin()
    }
}

// MARK: - Toasts

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()

    @Published var current: Toast?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(_ message: String) {
        current = Toast(message: message)
        dismissTask?.cancel()
        dismissTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            current = nil
        }
    }
}
