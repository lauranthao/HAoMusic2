import Foundation

/// Typed API surface, mapped to eapi and web API endpoints.
enum MusicAPI {
    private static var client: MusicClient { .shared }

    private static func eapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:]
    ) async throws -> T {
        let data = try await client.eapi(path, payload)
        return try client.decoded(T.self, from: data)
    }

    struct CodeOnly: Decodable {
        let code: Int
    }

    // MARK: - Auth

    struct QRKeyResponse: Decodable {
        let code: Int
        let unikey: String
    }

    static func qrKey() async throws -> String {
        try await eapi(QRKeyResponse.self, "/login/qrcode/unikey", ["type": 3]).unikey
    }

    static func qrLoginURL(unikey: String) -> String? {
        Upstream.webURL("/login?codekey=\(unikey)")?.absoluteString
    }

    struct QRCheckResponse: Decodable {
        let code: Int
        let message: String?
        let nickname: String?
        let avatarUrl: String?
    }

    /// Codes: 800 expired · 801 waiting · 802 scanned · 803 success.
    /// On 803 the auth cookies arrive via Set-Cookie and are absorbed by the client.
    static func qrCheck(unikey: String) async throws -> QRCheckResponse {
        let data = try await client.eapi("/login/qrcode/client/login", ["key": unikey, "type": 3])
        return try JSONDecoder().decode(QRCheckResponse.self, from: data)
    }

    /// Sends an SMS verification code for phone-number login
    /// (upstream: `/api/sms/captcha/sent`). Through the web API, with the
    /// login it is for.
    static func sendSMSCode(phone: String, countryCode: String = "86") async throws {
        let data = try await client.api("/sms/captcha/sent",
                                        ["ctcode": countryCode, "cellphone": phone,
                                         "secrete": "music_middleuser_pclogin"])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    /// Phone-number login with an SMS code (upstream: `/api/w/login/cellphone`).
    /// Auth cookies arrive via Set-Cookie. Through the web API: through the
    /// eapi, the service refuses it with -460 before it checks the code.
    static func loginCellphone(phone: String, captcha: String, countryCode: String = "86") async throws {
        let data = try await client.api("/w/login/cellphone",
                                        ["type": "1", "https": "true",
                                         "phone": phone, "countrycode": countryCode,
                                         "captcha": captcha, "remember": "true"])
        _ = try client.decoded(CodeOnly.self, from: data)
        guard client.isLoggedIn else {
            throw MusicAPIError.business(code: -1, message: String(localized: "登录失败，请重试"))
        }
    }

    /// An isolated client keeps a late logout response away from a newer login.
    static func logout(
        detachedCookies: [String: String],
        using client: MusicClient = MusicClient(configuration: .ephemeral, persistsCookies: false)
    ) async throws {
        client.setCookies(detachedCookies)
        let data = try await client.eapi("/logout", absorbResponseCookies: false)
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    static func refreshLogin() async {
        _ = try? await client.eapi("/login/token/refresh")
    }

    enum CookieLoginError: LocalizedError {
        case invalidHeader
        case validationFailed

        var errorDescription: String? {
            switch self {
            case .invalidHeader: return String(localized: "请输入有效的 Cookie，包含非空的 MUSIC_U，可选 __csrf")
            case .validationFailed: return String(localized: "Cookie 登录验证失败，请检查 Cookie 或稍后重试")
            }
        }
    }

    struct VerifiedLogin {
        let profile: UserProfile
        let cookies: [String: String]
    }

    /// Browser Cookie headers use single semicolons, unlike QR response cookies.
    /// Candidate credentials stay in an isolated jar until the account is verified.
    static func loginWithCookie(
        _ header: String,
        using candidate: MusicClient = MusicClient(configuration: .ephemeral, persistsCookies: false)
    ) async throws -> VerifiedLogin {
        var authentication: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard name == "MUSIC_U" || name == "__csrf" else { continue }
            guard pair.count == 2, authentication[name] == nil else { throw CookieLoginError.invalidHeader }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.allSatisfy({
                $0 >= 0x21 && $0 <= 0x7e && $0 != 0x22 && $0 != 0x2c && $0 != 0x5c
            }) else { throw CookieLoginError.invalidHeader }
            authentication[name] = value
        }
        guard authentication["MUSIC_U"] != nil else { throw CookieLoginError.invalidHeader }
        try Task.checkCancellation()
        do {
            try candidate.replaceAuthentication(with: authentication)
            guard let profile = try await userAccount(using: candidate), profile.userId > 0 else {
                throw CookieLoginError.validationFailed
            }
            try Task.checkCancellation()
            return VerifiedLogin(profile: profile, cookies: candidate.authenticationCookies())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Server and transport errors may contain credential material.
            throw CookieLoginError.validationFailed
        }
    }

    struct AccountResponse: Decodable {
        let code: Int
        let profile: UserProfile?
    }

    static func userAccount(using client: MusicClient = .shared) async throws -> UserProfile? {
        let data = try await client.eapi("/nuser/account/get")
        return try client.decoded(AccountResponse.self, from: data).profile
    }

    // MARK: - User library

    struct UserPlaylistsResponse: Decodable {
        let playlist: [PlaylistSummary]
        let more: Bool?
    }

    static func userPlaylists(uid: Int, limit: Int = 2000, offset: Int = 0) async throws -> [PlaylistSummary] {
        if MusicProviderContext.shared.current != .netease { return try await PlatformMusicAPI.shared.userPlaylists() }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(UserPlaylistsResponse.self, "/user/playlist",
                       ["uid": uid, "limit": limit, "offset": offset, "includeVideo": true]).playlist
    }

    struct LikelistResponse: Decodable {
        let ids: [Int]
    }

    static func likedTrackIDs(uid: Int) async throws -> [Int] {
        if MusicProviderContext.shared.current != .netease { return try await PlatformMusicAPI.shared.favorites().map(\.id) }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(LikelistResponse.self, "/song/like/get", ["uid": uid]).ids
    }

    /// Through the eapi as the desktop client likes a
    /// song: the web API answers "当前环境异常，已取消喜欢" to a client its
    /// risk control does not recognize, and the heart goes back.
    static func likeTrack(id: Int, like: Bool) async throws {
        if MusicProviderContext.shared.current != .netease { try await PlatformMusicAPI.shared.like(id: id, liked: like); return }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/radio/like",
                           ["alg": "itembased", "trackId": String(id), "like": like ? "true" : "false", "time": "3"])
    }

    struct SublistResponse<Item: Decodable>: Decodable {
        let data: [Item]
        let count: Int?
        let hasMore: Bool?
    }

    /// Pages a NetEase sublist (albums, artists) past its 500-item first
    /// page: keep fetching until the server says there is no more, a page
    /// comes back empty, or the safety cap is reached. Non-NetEase
    /// platforms return their single page as-is — their endpoints have no
    /// pagination to walk.
    /// (Phase 5, N10: likedAlbums/likedArtists used to take only the first
    /// page — hasMore was decoded but never followed, so collections over
    /// 500 items were silently cut off.)
    static func fetchAllSublist<Item: Decodable>(fetch: (Int, Int) async throws -> SublistResponse<Item>) async throws -> [Item] {
        var all: [Item] = []
        var offset = 0
        while all.count < 5000 {
            let page = try await fetch(500, offset)
            all.append(contentsOf: page.data)
            if page.hasMore != true || page.data.isEmpty { break }
            offset += page.data.count
        }
        return all
    }

    /// Every collected album, not just the first 500 (NetEase pages; the
    /// other platforms return their whole single page).
    static func likedAlbumsAll() async throws -> [AlbumSummary] {
        if MusicProviderContext.shared.current == .netease {
            return try await fetchAllSublist { limit, offset in
                try await eapi(SublistResponse<AlbumSummary>.self, "/album/sublist",
                               ["limit": limit, "offset": offset, "total": true])
            }
        }
        return try await likedAlbums()
    }

    /// Every followed artist, not just the first 500 (NetEase pages; the
    /// other platforms return their whole single page).
    static func likedArtistsAll() async throws -> [ArtistSummary] {
        if MusicProviderContext.shared.current == .netease {
            return try await fetchAllSublist { limit, offset in
                try await eapi(SublistResponse<ArtistSummary>.self, "/artist/sublist",
                               ["limit": limit, "offset": offset, "total": true])
            }
        }
        return try await likedArtists()
    }

    static func likedAlbums(limit: Int = 500, offset: Int = 0) async throws -> [AlbumSummary] {
        if MusicProviderContext.shared.current == .qq { return try await PlatformMusicAPI.shared.likedQQAlbums() }
        if MusicProviderContext.shared.current == .qishui { return try await PlatformMusicAPI.shared.qishuiLikedAlbums() }
        if MusicProviderContext.shared.current == .bodian { return try await PlatformMusicAPI.shared.bodianCollectedAlbums() }
        if MusicProviderContext.shared.current != .netease { return [] }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(SublistResponse<AlbumSummary>.self, "/album/sublist",
                       ["limit": limit, "offset": offset, "total": true]).data
    }

    static func likedArtists(limit: Int = 500, offset: Int = 0) async throws -> [ArtistSummary] {
        if MusicProviderContext.shared.current == .qq { return try await PlatformMusicAPI.shared.followedQQArtists() }
        if MusicProviderContext.shared.current == .qishui { return try await PlatformMusicAPI.shared.qishuiFollowedArtists() }
        if MusicProviderContext.shared.current == .kugou { return try await PlatformMusicAPI.shared.followedKugouArtists() }
        if MusicProviderContext.shared.current == .bodian { return try await PlatformMusicAPI.shared.bodianFollowedArtists() }
        if MusicProviderContext.shared.current != .netease { return [] }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(SublistResponse<ArtistSummary>.self, "/artist/sublist",
                       ["limit": limit, "offset": offset, "total": true]).data
    }

    struct PlayRecordResponse: Decodable {
        let weekData: [PlayRecordItem]?
        let allData: [PlayRecordItem]?
    }

    static func playRecords(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        if MusicProviderContext.shared.current == .qq { return try await PlatformMusicAPI.shared.qqListeningRank(period: week ? 2 : 4) }
        if MusicProviderContext.shared.current == .kugou { return try await PlatformMusicAPI.shared.playRecords(week: week) }
        try MusicProviderContext.shared.requireNetease()
        let resp = try await eapi(PlayRecordResponse.self, "/v1/play/record",
                                  ["uid": uid, "type": week ? 1 : 0])
        return (week ? resp.weekData : resp.allData) ?? []
    }

    struct RecentSongsResponse: Decodable {
        struct Body: Decodable {
            let list: [RecentPlay]

            private enum CodingKeys: String, CodingKey {
                case list
            }

            /// Skips an entry that is not a song rather than losing the list.
            private struct Entry: Decodable {
                let play: RecentPlay?
                init(from decoder: Decoder) throws { play = try? RecentPlay(from: decoder) }
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                list = ((try? c.decode([Entry].self, forKey: .list)) ?? []).compactMap(\.play)
            }
        }

        let data: Body?
    }

    /// The official 最近播放 list: songs in the order they were last played,
    /// on any device of the account. `/v1/play/record` (`playRecords`) is the
    /// listening ranking instead, ordered by play count (#198).
    static func recentSongs(limit: Int = 300, using client: MusicClient = .shared) async throws -> [RecentPlay] {
        if MusicProviderContext.shared.current != .netease { return try await PlatformMusicAPI.shared.recentSongs(limit: limit) }
        let data = try await client.eapi("/play-record/song/list", ["limit": limit])
        let resp = try client.decoded(RecentSongsResponse.self, from: data)
        var seen: Set<Int> = []
        return (resp.data?.list ?? []).filter { $0.song.id > 0 && seen.insert($0.song.id).inserted }
    }

    struct CloudResponse: Decodable {
        let data: [CloudSongItem]?
        let hasMore: Bool?
        /// Bytes; served as a number or a numeric string depending on account age.
        let size: Int64?
        let maxSize: Int64?

        private enum CodingKeys: String, CodingKey {
            case data, hasMore, size, maxSize
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            data = try? c.decode([CloudSongItem].self, forKey: .data)
            hasMore = try? c.decode(Bool.self, forKey: .hasMore)
            size = (try? c.decode(Int64.self, forKey: .size))
                ?? (try? c.decode(String.self, forKey: .size)).flatMap(Int64.init)
            maxSize = (try? c.decode(Int64.self, forKey: .maxSize))
                ?? (try? c.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
        }

        init(data: [CloudSongItem]?, hasMore: Bool?, size: Int64? = nil, maxSize: Int64? = nil) {
            self.data = data; self.hasMore = hasMore; self.size = size; self.maxSize = maxSize
        }
    }

    static func cloudSongs(limit: Int = 1000, offset: Int = 0) async throws -> CloudResponse {
        if [.kugou, .qq].contains(MusicProviderContext.shared.current) { return try await PlatformMusicAPI.shared.cloudSongs() }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(CloudResponse.self, "/v1/cloud/get", ["limit": limit, "offset": offset])
    }

    static func cloudDelete(id: Int) async throws {
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/cloud/del", ["songIds": "[\(id)]"])
    }

    /// `startplay` weblog — writes the song into the 最近播放 (recent-plays)
    /// list. The service needs this *and* the `play` weblog; sending only `play`
    /// (as before) bumped the listening ranking but never wrote 最近播放 (#33).
    static func scrobbleStart(trackID: Int, sourceID: Int) async {
        await sendWeblog([[
            "action": "startplay",
            "json": [
                "id": trackID, "type": "song",
                "mainsite": "1", "mainsiteWeb": "1",
                "content": "id=\(sourceID)",
            ],
        ]])
    }

    /// `play` weblog — increments the listening-ranking play count and time.
    static func scrobbleFinish(trackID: Int, sourceID: Int, seconds: Int) async {
        await sendWeblog([[
            "action": "play",
            "json": [
                "download": 0, "end": "playend", "id": trackID,
                "sourceId": String(sourceID), "time": seconds,
                "type": "song", "wifi": 0, "source": "list",
                "mainsite": "1", "mainsiteWeb": "1",
                "content": "id=\(sourceID)",
            ],
        ]])
    }

    /// Routed via eapi with the desktop-client cookie (`os=osx`) to match the
    /// reference scrobble implementation.
    private static func sendWeblog(_ log: [[String: Any]]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: log),
              let logs = String(data: data, encoding: .utf8) else { return }
        _ = try? await client.eapi("/feedback/weblog", ["logs": logs],
                                   cookieOverrides: ["os": "osx"])
    }

    // MARK: - Playlists

    struct PersonalizedResponse: Decodable {
        let result: [PlaylistSummary]
    }

    static func personalizedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        // Other platforms answer through the dispatch layer below; this entry
        // point never talks to the NetEase service for them.
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.recommendedPlaylists(limit: limit)
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(PersonalizedResponse.self, "/personalized/playlist",
                       ["limit": limit, "total": true, "n": 1000]).result
    }

    struct RecommendResourceResponse: Decodable {
        let recommend: [PlaylistSummary]
    }

    /// Logged-in daily recommended playlists.
    static func recommendResource() async throws -> [PlaylistSummary] {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.recommendedPlaylists()
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(RecommendResourceResponse.self, "/v1/discovery/recommend/resource").recommend
    }

    struct RecommendSongsResponse: Decodable {
        struct Body: Decodable {
            let dailySongs: [Track]?
        }

        // New accounts with no listening history get `"data": null`.
        let data: Body?
    }

    static func dailyRecommendSongs() async throws -> [Track] {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.dailySongs()
        }
        try MusicProviderContext.shared.requireNetease()
        let resp = try await eapi(RecommendSongsResponse.self, "/v3/discovery/recommend/songs")
        return resp.data?.dailySongs ?? []
    }

    struct HomeTopSongsResponse: Decodable {
        let data: [Track]
    }

    /// 地区热门: areaId 0 全部, 7 华语, 96 欧美, 8 日本, 16 韩国.
    /// Works without login; the endpoint returns the legacy song shape
    /// (`artists`/`album`/`duration`), which Track decodes.
    static func homeTopSongs(areaID: Int) async throws -> [Track] {
        if MusicProviderContext.shared.current != .netease {
            guard areaID == 0 else { throw MusicProviderError.unsupported }
            return try await PlatformMusicAPI.shared.recommendations()
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(HomeTopSongsResponse.self, "/v1/discovery/new/songs",
                       ["areaId": areaID, "total": true]).data.filter { $0.id > 0 }
    }

    struct RecommendDislikeResponse: Decodable {
        let data: Track

        private enum CodingKeys: String, CodingKey {
            case data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let track = try container.decode(Track.self, forKey: .data)
            guard track.id > 0,
                  !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .data,
                    in: container,
                    debugDescription: "Recommendation replacement is incomplete"
                )
            }
            data = track
        }
    }

    static func dislikeRecommendedSong(id: Int) async throws -> Track {
        try await eapi(
            RecommendDislikeResponse.self,
            "/v2/discovery/recommend/dislike",
            ["resId": id, "resType": 4, "sceneType": 1]
        ).data
    }

    static func addToMusicBlacklist(_ target: MusicBlacklistTarget,
                                    using client: MusicClient = .shared) async throws {
        guard client.isLoggedIn else { throw MusicAPIError.needLogin }
        let type: String
        let id: Int
        switch target {
        case .song(let songID):
            type = "song"
            id = songID
        case .artist(let artistID):
            type = "artist"
            id = artistID
        }
        guard id > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这项音乐内容"))
        }
        let data = try await client.eapi("/music-blacklist/add",
                                         ["contentType": type, "contentIdList": [String(id)]])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    // MARK: - Comments

    /// The comment thread of a song.
    static func songCommentThread(songID: Int) -> String { "R_SO_4_\(songID)" }

    /// A page of a song's latest comments from `offset`, and on the first
    /// page its hot comments too.
    static func songComments(songID: Int, limit: Int = 20, offset: Int = 0,
                             using client: MusicClient = .shared) async throws -> SongCommentsPage {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.comments(id: songID, offset: offset, limit: limit)
        }
        try MusicProviderContext.shared.requireNetease()
        guard songID > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这首歌曲"))
        }
        let data = try await client.eapi("/v1/resource/comments/\(songCommentThread(songID: songID))",
                                         ["limit": limit, "offset": offset])
        return try client.decoded(SongCommentsPage.self, from: data)
    }

    /// Likes a comment for the signed-in listener, or takes the like back.
    static func likeComment(threadID: String, commentID: Int, like: Bool,
                            using client: MusicClient = .shared) async throws {
        try MusicProviderContext.shared.requireNetease()
        guard client.isLoggedIn else { throw MusicAPIError.needLogin }
        guard commentID > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这条评论"))
        }
        let data = try await client.eapi(like ? "/v1/comment/like" : "/v1/comment/unlike",
                                         ["threadId": threadID, "commentId": String(commentID)])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    struct PlaylistDetailResponse: Decodable {
        let playlist: PlaylistDetail
        let privileges: [TrackPrivilege]?
    }

    static func playlistDetail(id: Int) async throws -> PlaylistDetailResponse {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.playlistDetail(id: id)
        }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail",
                       ["id": id, "n": 100_000, "s": 8])
    }

    struct PlaylistBrief: Decodable {
        struct Body: Decodable {
            let id: Int
            let name: String?
            let coverImgUrl: String?
        }

        let playlist: Body
    }

    /// Lightweight name + cover fetch (used for the personalized radar playlists,
    /// whose title/artwork are generated per account).
    static func playlistBrief(id: Int) async throws -> PlaylistBrief.Body {
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(PlaylistBrief.self, "/v6/playlist/detail", ["id": id, "n": 1, "s": 0]).playlist
    }

    struct SongDetailResponse: Decodable {
        let songs: [Track]
        let privileges: [TrackPrivilege]?
    }

    /// Through the eapi, as the desktop client reads song details: the web
    /// API's privileges call some VIP songs taken down (`st` -100) for
    /// subscribers, whom the eapi streams them to.
    static func songDetails(ids: [Int]) async throws -> SongDetailResponse {
        if MusicProviderContext.shared.current != .netease { return .init(songs: try await MainActor.run { try ids.map { try PlatformMusicAPI.shared.register(PlatformMusicAPI.shared.song($0)) } }, privileges: nil) }
        try MusicProviderContext.shared.requireNetease()
        guard !ids.isEmpty else { return SongDetailResponse(songs: [], privileges: []) }
        let c = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        return try await eapi(SongDetailResponse.self, "/v3/song/detail", ["c": c])
    }

    struct TopPlaylistResponse: Decodable {
        let playlists: [PlaylistSummary]
        let total: Int?
        let more: Bool?
    }

    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0) async throws -> TopPlaylistResponse {
        if MusicProviderContext.shared.current != .netease {
            guard ["全部", "推荐歌单"].contains(category) else { throw MusicProviderError.unsupported }
            return .init(playlists: offset == 0 ? try await PlatformMusicAPI.shared.recommendedPlaylists(limit: limit) : [], total: nil, more: false)
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(TopPlaylistResponse.self, "/playlist/list",
                       ["cat": category, "order": order, "limit": limit, "offset": offset, "total": true])
    }

    struct HighQualityResponse: Decodable {
        let playlists: [PlaylistSummary]
        let lasttime: Int?
        let more: Bool?
    }

    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0) async throws -> HighQualityResponse {
        if MusicProviderContext.shared.current != .netease { throw MusicProviderError.unsupported }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(HighQualityResponse.self, "/playlist/highquality/list",
                       ["cat": category, "limit": limit, "lasttime": before, "total": true])
    }

    struct ToplistResponse: Decodable {
        let list: [ToplistItem]
    }

    static func toplists() async throws -> [ToplistItem] {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.topLists()
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(ToplistResponse.self, "/toplist").list
    }

    /// Fetch only the first ten chart entries while preserving chart order.
    /// Previous ranks come from trackIds[].lr (last rank, 1-based; 0 = new),
    /// growth ratios from trackIds[].ratio — the same fields the upstream client reads.
    static func toplistPreviewTracks(id: Int) async throws -> (tracks: [Track], previousRanks: [Int: Int], growthRatios: [Int: Double]) {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.toplistPreviewTracks(id: id)
        }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicAPIError.decoding("无效的榜单") }
        let response = try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail",
                                      ["id": id, "n": 10, "s": 0])
        let ids = Array(response.playlist.trackIds.prefix(10).map(\.id))
        let tracks = Array(response.playlist.tracks.prefix(10))
        let previousRanks = Dictionary(response.playlist.trackIds.compactMap { ref in
            ref.lr.map { (ref.id, $0 >= 0 ? $0 + 1 : 0) }
        }, uniquingKeysWith: { first, _ in first })
        let growthRatios = Dictionary(response.playlist.trackIds.compactMap { ref in
            ref.ratio.map { (ref.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        if ids.isEmpty { return (tracks, previousRanks, growthRatios) }
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if ids.allSatisfy({ byID[$0] != nil }) {
            return (ids.compactMap { byID[$0] }, previousRanks, growthRatios)
        }
        let full = try await songDetails(ids: ids)
        let fullByID = Dictionary(full.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (ids.compactMap { fullByID[$0] }, previousRanks, growthRatios)
    }

    /// 近期热播 (trending slot): songs from the homepage blocks API.
    /// The block is labelled 近期云村热播 / 近期热播 (or HOMEPAGE_BLOCK_STYLE_RCMD).
    /// Returns [] when the homepage carries no trending block; the caller falls
    /// back to homeTopSongs(areaID: 0), the upstream fallback.
    static func homeDiscoveryTrending() async throws -> [Track] {
        let data = try await client.eapi("/homepage/block/page", ["refresh": false])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let blocks = payload["blocks"] as? [[String: Any]] else {
            throw MusicAPIError.decoding("Missing homepage blocks")
        }
        if let code = root["code"] as? Int, code != 200 {
            if code == 301 { throw MusicAPIError.needLogin }
            throw MusicAPIError.business(code: code, message: root["message"] as? String)
        }
        func title(_ ui: [String: Any]?, _ key: String) -> String? {
            (ui?[key] as? [String: Any])?["title"] as? String
        }
        var songs: [Track] = []
        var songIDs = Set<Int>()
        for block in blocks {
            let ui = block["uiElement"] as? [String: Any]
            let creatives = block["creatives"] as? [[String: Any]] ?? []
            let creativeUI = creatives.first?["uiElement"] as? [String: Any]
            let label = (title(ui, "subTitle") ?? title(ui, "mainTitle") ?? title(creativeUI, "mainTitle") ?? "")
                .filter { !$0.isWhitespace }
            let code = (block["blockCode"] as? String ?? "").uppercased()
            guard label.contains("近期云村热播") || label.contains("近期热播")
                    || code == "HOMEPAGE_BLOCK_STYLE_RCMD" else { continue }
            // First nonempty trending block wins.
            for resource in creatives.flatMap({ $0["resources"] as? [[String: Any]] ?? [] }) {
                guard resource["valid"] as? Bool != false else { continue }
                guard (resource["resourceType"] as? String ?? "").lowercased() == "song" else { continue }
                let ext = resource["resourceExtInfo"] as? [String: Any] ?? [:]
                guard let object = (ext["songData"] ?? ext["song"]) as? [String: Any],
                      let songData = try? JSONSerialization.data(withJSONObject: object),
                      let song = try? JSONDecoder().decode(Track.self, from: songData),
                      song.id > 0, !song.name.isEmpty, songIDs.insert(song.id).inserted else { continue }
                songs.append(song)
            }
            if !songs.isEmpty { break }
        }
        return songs
    }

    struct PlaylistCreateResponse: Decodable {
        let code: Int
        let id: Int?
    }

    @discardableResult
    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        if MusicProviderContext.shared.current == .kugou { return try await PlatformMusicAPI.shared.createKugouPlaylist(name: name, isPrivate: isPrivate) }
        if MusicProviderContext.shared.current == .qq { return try await PlatformMusicAPI.shared.createQQPlaylist(name: name, isPrivate: isPrivate) }
        if MusicProviderContext.shared.current == .qishui { return try await PlatformMusicAPI.shared.createQishuiPlaylist(name: name, isPrivate: isPrivate) }
        if MusicProviderContext.shared.current == .bodian { return try await PlatformMusicAPI.shared.createBodianPlaylist(name: name, isPrivate: isPrivate) }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(PlaylistCreateResponse.self, "/playlist/create",
                       ["name": name, "privacy": isPrivate ? 10 : 0, "type": "NORMAL"]).id
    }

    static func deletePlaylist(id: Int) async throws {
        if MusicProviderContext.shared.current == .qq { try await PlatformMusicAPI.shared.deleteQQPlaylist(id: id); return }
        if MusicProviderContext.shared.current == .qishui { try await PlatformMusicAPI.shared.deleteQishuiPlaylist(id: id); return }
        if MusicProviderContext.shared.current == .bodian { try await PlatformMusicAPI.shared.deleteBodianPlaylist(id: id); return }
        if MusicProviderContext.shared.current == .kugou {
            try await PlatformMusicAPI.shared.deleteKugouPlaylist(id: id)
            return
        }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/playlist/remove", ["ids": "[\(id)]"])
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        if MusicProviderContext.shared.current == .kugou { try await PlatformMusicAPI.shared.subscribeKugouPlaylist(id: id, subscribe: subscribe); return }
        if MusicProviderContext.shared.current == .qq { try await PlatformMusicAPI.shared.subscribeQQPlaylist(id: id, subscribe: subscribe); return }
        if MusicProviderContext.shared.current == .qishui { try await PlatformMusicAPI.shared.setQishuiCollection(.playlist, id: id, saved: subscribe); return }
        if MusicProviderContext.shared.current == .bodian { try await PlatformMusicAPI.shared.setBodianCollection(.playlist, id: id, saved: subscribe); return }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/playlist/\(subscribe ? "subscribe" : "unsubscribe")", ["id": id])
    }

    struct ManipulateResponse: Decodable {
        let code: Int?
    }

    static func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        if MusicProviderContext.shared.current == .qq {
            guard op == "add" || op == "del" else { throw MusicProviderError.unsupported }
            try await PlatformMusicAPI.shared.updateQQPlaylistTracks(id: playlistID, trackIDs: trackIDs, adding: op == "add")
            return
        }
        if MusicProviderContext.shared.current == .qishui {
            guard op == "add" || op == "del" else { throw MusicProviderError.unsupported }
            try await PlatformMusicAPI.shared.updateQishuiPlaylistTracks(id: playlistID, trackIDs: trackIDs, adding: op == "add")
            return
        }
        if MusicProviderContext.shared.current == .bodian {
            guard op == "add" || op == "del" else { throw MusicProviderError.unsupported }
            try await PlatformMusicAPI.shared.updateBodianPlaylistTracks(id: playlistID, trackIDs: trackIDs, adding: op == "add")
            return
        }
        if MusicProviderContext.shared.current == .kugou {
            guard op == "add" || op == "del" else { throw MusicProviderError.unsupported }
            if op == "add" {
                try await PlatformMusicAPI.shared.addKugouPlaylistTracks(id: playlistID, trackIDs: trackIDs)
            } else {
                try await PlatformMusicAPI.shared.removeKugouPlaylistTracks(id: playlistID, trackIDs: trackIDs)
            }
            return
        }
        try MusicProviderContext.shared.requireNetease()
        let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
        let data = try await client.eapi("/playlist/manipulate/tracks",
                                         ["op": op, "pid": playlistID, "trackIds": ids, "imme": "true"])
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            // 512: already-in-playlist quirk — retry with doubled ids like the reference impl
            if code == 512, op == "add" {
                let doubled = "[" + (trackIDs + trackIDs).map(String.init).joined(separator: ",") + "]"
                _ = try await client.eapi("/playlist/manipulate/tracks",
                                          ["op": op, "pid": playlistID, "trackIds": doubled, "imme": "true"])
                return
            }
            throw MusicAPIError.business(code: code, message: obj["message"] as? String)
        }
    }

    struct IntelligenceResponse: Decodable {
        struct Item: Decodable {
            let songInfo: Track?
            let id: Int?
        }

        let data: [Item]?
    }

    /// 心动模式 — generates a heartbeat-mode queue from a seed song in a playlist.
    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        try MusicProviderContext.shared.requireNetease()
        let resp = try await eapi(IntelligenceResponse.self, "/playmode/intelligence/list",
                                  ["songId": songID, "type": "fromPlayOne",
                                   "playlistId": playlistID, "startMusicId": songID, "count": 1])
        return (resp.data ?? []).compactMap(\.songInfo)
    }

    // MARK: - Tracks

    struct SongURLResponse: Decodable {
        let data: [SongURLData]
    }

    static func songURL(ids: [Int], level: String, using client: MusicClient = .shared) async throws -> [SongURLData] {
        let idString = "[" + ids.map(String.init).joined(separator: ",") + "]"
        var payload: [String: Any] = ["ids": idString, "level": level, "encodeType": "flac"]
        // Parity note (NeteaseAPI.songURL): the desktop profile intermittently
        // returns -460 ("检测到您的网络环境存在风险") for playable tiers.
        // Try the iOS profile first, then the same tier on the desktop profile
        // before the resolver considers a downgrade.
        do {
            let data = try await client.eapi("/song/enhance/player/url/v1", payload,
                                             cookieOverrides: ["os": "ios", "appver": "9.0.90",
                                                               "osver": "16.2", "channel": "distribution"])
            return try client.decoded(SongURLResponse.self, from: data).data
        } catch MusicAPIError.business(code: -460, message: _) {
            let data = try await client.eapi("/song/enhance/player/url/v1", payload)
            return try client.decoded(SongURLResponse.self, from: data).data
        }
    }

    /// `songURL`, asked once more after a moment when the request dies in
    /// transit. The first request after the app sat idle often lands on a
    /// pooled connection the server already closed; URLSession retries a GET
    /// on its own but not this POST, so the first song played failed with
    /// 无法播放 while a second try a moment later worked (#210). Reading a
    /// playback URL changes nothing, so asking twice is safe.
    static func songURLRetrying(ids: [Int], level: String, using client: MusicClient = .shared,
                                retryDelay: Duration = .milliseconds(400)) async throws -> [SongURLData] {
        do {
            return try await songURL(ids: ids, level: level, using: client)
        } catch where TransientRequestFailure.matches(error) {
            try await Task.sleep(for: retryDelay)
            return try await songURL(ids: ids, level: level, using: client)
        }
    }

    /// The NetEase address the player should use, with the refusal kept:
    /// tries the requested tier then standard; the first result that
    /// carries an address wins. When no tier returns an address, the first
    /// url-less result is returned instead of an empty one, so the caller
    /// can say why (its code/fee) rather than only that playback failed.
    /// Only when every tier errored is the last error thrown.
    ///
    /// Total budget for the whole official chain (15s): without it one
    /// song can serially fire 4 requests (two tiers × songURLRetrying's
    /// second attempt) at a 15s single-request timeout, pushing the first
    /// sound minutes out on a slow network. When the budget runs out the
    /// chain stops — a recorded refusal is returned as usual, otherwise
    /// the last error is thrown — so the caller drops a tier or moves to
    /// the unlock chain instead of waiting. The serial, first-wins order
    /// is unchanged.
    static let officialChainBudget: Duration = .seconds(15)

    /// Caps one attempt at the remaining chain budget. Throws
    /// `ChainTimeout` when the budget runs out.
    private struct ChainTimeout: Error {}

    private static func withChainBudget<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw ChainTimeout()
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    static func preferredSongURL(ids: [Int], level: String, using client: MusicClient = .shared) async throws -> SongURLData? {
        var tiers = [level]
        if level != AudioQuality.standard.rawValue { tiers.append(AudioQuality.standard.rawValue) }
        var refused: SongURLData?
        var lastError: Error?
        let deadline = ContinuousClock.now + Self.officialChainBudget
        for tier in tiers {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { break }
            do {
                guard let data = try await withChainBudget(remaining, {
                    try await songURLRetrying(ids: ids, level: tier, using: client)
                }).first else { continue }
                if let url = data.url, !url.isEmpty { return data }
                if refused == nil { refused = data }
            } catch is ChainTimeout {
                break
            } catch {
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        if let refused { return refused }
        if let lastError { throw lastError }
        return nil
    }

    /// Download eligibility is resolved independently of the playback URL.
    /// An injectable client lets the compatibility probe use an isolated cookie
    /// jar without reading or changing the listener's current login.
    /// Which platform's own download chain serves a track — the routing
    /// table for `songDownloadResource`, stated once so the
    /// resolver and its tests read the same rule. Pure: no network, no
    /// singletons. Decided by the track's handles alone, never by the
    /// id's sign and never by which provider tab is currently open (a
    /// download job may resolve long after the listener switched tabs).
    /// Qishui has no case on purpose: its `playback()` may return a local
    /// decrypted file, not a remote file, so it has no own download step
    /// (see `ownPlatformDownloadResource`).
    enum OwnPlatformDownload: Equatable {
        case qq, netease, kugou, bodian, none
    }

    /// The own-platform download step for a track: QQ by its mid, NetEase
    /// by the isolation predicate + a positive id (legacy NetEase tracks
    /// carry no platform song), Kugou/Bodian by the platform song's
    /// source. Anything else — Qishui, local, unknown — has no own step.
    static func ownPlatformDownload(for track: Track) -> OwnPlatformDownload {
        if let qqMid = track.qqMid, !qqMid.isEmpty { return .qq }
        if track.id > 0, track.isNetEaseResolvable { return .netease }
        switch track.platformSong?.source {
        case .kugou: return .kugou
        case .bodian: return .bodian
        default: return .none
        }
    }

    /// Whether a track is offered a download button at all: it has its own
    /// platform download step, or the listener has an enabled custom source
    /// whose unlock race may serve it. A track with neither — Qishui,
    /// local and unknown tracks with no enabled custom source — has no
    /// path: `songDownloadResource` would throw `.unavailable`,
    /// so the button is hidden instead of offering a download that can
    /// only fail. Pure: the caller supplies the custom-source flag, read
    /// from `CustomSourceStore.hasEnabledSources`, which is loaded
    /// synchronously from disk in the store's init — there is no loading
    /// window for the button to flash in. Job management is NOT gated
    /// here: pause/cancel/remove of a live or finished download stays
    /// available through the button's own state; the callers decide that.
    static func isDownloadOffered(for track: Track, hasEnabledCustomSources: Bool) -> Bool {
        ownPlatformDownload(for: track) != .none || hasEnabledCustomSources
    }

    /// The collection form: offered when any track in the collection is
    /// offered. An all-Qishui collection with no enabled custom source
    /// offers nothing.
    static func isDownloadOffered(for tracks: [Track], hasEnabledCustomSources: Bool) -> Bool {
        hasEnabledCustomSources || tracks.contains { ownPlatformDownload(for: $0) != .none }
    }

    /// The download resolver. Custom sources first, the track's own
    /// platform second — the app ships no built-in source, so the
    /// listener's own imported scripts are the primary download path,
    /// and the official step stays as the fallback: with custom sources
    /// off, a song can still download (deleting the official step was
    /// never decided — see the Phase 2 brief). Strict per-platform
    /// isolation (B1) holds on both paths, the same ruling as playback.
    /// Each platform's step, and what it may use:
    /// - NetEase: the playback endpoint at the requested tier then standard
    ///   (`songURLRetrying`), with the strict resource builder (md5/size).
    /// - QQ: the vkey flow (`songURLResult`) — no official download endpoint
    ///   exists, so the vkey playback URL serves as a provisional resource
    ///   (HEAD probe for size, provisional checksum), exactly as before.
    /// - Kugou: its own playback flow (`KugouMusicAPI.playback`, v5/url →
    ///   tracker → web) as a provisional resource, labelled with the tier
    ///   it actually served. Cloud-drive songs (`kugouCloud`) are excluded
    ///   (catalog: no cloud download). Restored from the A leg
    ///   (HAoMusic2-p7a-b1-download, 797325a) on chen's 2026-12-03 call.
    ///   Trial guard: the v5/url trial field could NOT be determined from
    ///   the server egress (all three playback channels answer 20028 /
    ///   30020 there — see docs/0.3.0/phase-7-download-report.md), so
    ///   there is no field-based pre-download check; the backstop is
    ///   `OfflineAudioValidator`: a provisional resource is stored only
    ///   after a full decode whose measured duration agrees with the
    ///   track within max(5s, 10%), so a trial clip can never be stored
    ///   as a complete download — the job fails as `.invalidAudio`
    ///   instead. The field question stays open for a fail-fast check.
    /// - Bodian: its own `audioUrl` flow as a provisional resource, labelled
    ///   with the tier it actually served. Previews throw `previewOnly`
    ///   inside `playback`, so no trial can slip in; the duration is also
    ///   checked against the track (`downloadDurationAgrees`), as the
    ///   NetEase builder does. Restored from the A leg (797325a) on
    ///   chen's 2026-12-03 call.
    /// - Qishui: no own download step. Its `playback()` may return a local
    ///   decrypted file (encrypted streams are downloaded + decrypted by
    ///   `prepare`), not a remote file, so there is no remote URL to save
    ///   and reusing it would download the song twice. Download stays
    ///   unsupported (audit §7.1 grade C) until a remote-URL path exists.
    /// - Local / unknown tracks: no official step.
    ///
    /// What the unlock race is, and is not: it runs ONLY the user's own
    /// imported custom sources (`UnblockService` → `CustomAudioSourceProvider`;
    /// no built-in mirror or platform provider remains). A custom source is
    /// the listener's own import, searched by song name — it is not another
    /// platform's official data, so running it before the track's own
    /// platform has no address is NOT a cross-platform fallback. It is the
    /// same race playback runs, with the same sources and timeouts, except
    /// it asks for the download's tier instead of the playback quality.
    ///
    /// Order is custom-first, official-second, and the first full-length,
    /// non-stream URL wins. Quality is labelled with the tier that actually
    /// served the file, never the tier that was asked for. A dead network
    /// throws its connectivity error (from the official step, or from the
    /// custom step when there is no official one) so the job waits for
    /// the network instead of failing as "unavailable". Only three cases
    /// cannot download: no source has an address (all grey), the address is
    /// an HLS playlist, or the only address is a trial clip.
    static func songDownloadResource(track: Track, level: String,
                                     pin: CustomSourcePin? = nil,
                                     client: MusicClient = .shared) async throws -> OfflineAudioResource {
        try Task.checkCancellation()
        // A pinned download (Phase 7, N14) asks exactly one script,
        // platform and tier — no race, no fallback to another source
        // or to the track's own platform. A pin that fails fails the
        // job with its reason, so a retry re-asks the same pin.
        if let pin {
            return try await pinnedDownloadResource(track: track, pin: pin)
        }
        // Custom sources first. A download tap is an explicit request for
        // the song, so a failure the player remembered for it is cleared
        // first — the same rule manual playback follows — and the unlock
        // race is asked for the download's tier, not the playback one.
        if await CustomSourceStore.shared.hasEnabledSources {
            do {
                return try await unlockDownloadResource(track: track, level: level)
            } catch {
                if error is CancellationError { throw error }
                // No address from any custom source: fall through to the
                // track's own platform step below.
            }
        }
        if let resource = try await ownPlatformDownloadResource(track: track, level: level, client: client) {
            return resource
        }
        throw OfflineAudioError.unavailable
    }

    /// The pinned download step (Phase 7, N14): one script, one
    /// platform, one tier. The identity quality is the tier the
    /// probe actually measured — the download validator still
    /// decodes the file and checks its duration, so a trial clip
    /// cannot pass as a full song.
    private static func pinnedDownloadResource(track: Track, pin: CustomSourcePin) async throws -> OfflineAudioResource {
        await UnblockFailureMemory.shared.remove(source: .custom, trackID: track.id)
        guard let resolved = try await CustomAudioSourceProvider.resolvePinned(track: track, pin: pin),
              !isStreamURL(resolved.url) else { throw OfflineAudioError.unavailable }
        return try await provisionalDownloadResource(url: resolved.url, track: track, source: resolved.displayName,
                                                     quality: resolved.servedQuality?.rawValue ?? AudioQuality.standard.rawValue)
    }

    /// The track's own platform's download step, and nothing else. Returns
    /// the resource when the platform serves a downloadable address, nil
    /// when it has none (the caller then tries the unlock race). Throws
    /// only a connectivity failure — a dead network must leave the job
    /// waiting, not failed as "unavailable" — or cancellation.
    private static func ownPlatformDownloadResource(track: Track, level: String,
                                                    client: MusicClient) async throws -> OfflineAudioResource? {
        switch ownPlatformDownload(for: track) {
        case .qq:
            // A QQ search result downloads straight from QQ (vkey flow) —
            // same as playback. vkey reports the bitrate it actually served,
            // which is the honest quality label; it reports no checksum or
            // size, so the resource is provisional until verification.
            guard let qqMid = track.qqMid, !qqMid.isEmpty else { return nil }
            do {
                if let result = try await QQMusicAPI.shared.songURLResult(
                    songmid: qqMid, mediaMid: track.qqMediaMid,
                    quality: ProviderAudioQuality(rawValue: level) ?? .current),
                   let url = URL(string: result.url), !isStreamURL(url) {
                    return try await provisionalDownloadResource(
                        url: url, track: track, source: String(localized: "QQ 音乐"),
                        quality: result.quality?.rawValue ?? AudioQuality.standard.rawValue)
                }
            } catch {
                if error is CancellationError { throw error }
                if ConnectivityFailure.matches(error) { throw error }
                // vkey refused: no address from QQ.
            }
            return nil
        case .netease:
            // NetEase at the requested tier, then standard — same as
            // playback. The player endpoint returns the same SongURLData
            // the download endpoint would, including md5/size, so the
            // existing resource builder (and its checks) applies unchanged.
            var connectivityError: Error?
            var tiers = [level]
            if level != AudioQuality.standard.rawValue { tiers.append(AudioQuality.standard.rawValue) }
            for tier in tiers {
                do {
                    guard let data = try await songURLRetrying(ids: [track.id], level: tier, using: client).first else { continue }
                    return try downloadResource(data: data, track: track)
                } catch {
                    if error is CancellationError { throw error }
                    if ConnectivityFailure.matches(error) { connectivityError = error }
                    continue
                }
            }
            // The service refused, or offers only a trial. A dead network
            // must leave the job waiting for the network, not failed as
            // "unavailable" — the manager only retries the former.
            if let connectivityError { throw connectivityError }
            return nil
        case .kugou:
            // Kugou's own playback flow as a provisional resource, labelled
            // with the tier it actually served. Cloud-drive songs are
            // excluded (catalog: no cloud download). Trial clips are
            // caught downstream by OfflineAudioValidator (full decode,
            // measured duration must agree with the track within
            // max(5s, 10%) for provisional resources) — see the doc
            // comment above and docs/0.3.0/phase-7-download-report.md.
            guard let song = track.platformSong, song.kugouCloud == nil else { return nil }
            do {
                let (result, _) = try await KugouMusicAPI.shared.playback(
                    song: song, quality: ProviderAudioQuality(rawValue: level) ?? .current)
                if let result, let url = URL(string: result.url), !isStreamURL(url) {
                    return try await provisionalDownloadResource(
                        url: url, track: track, source: song.source.name,
                        quality: result.quality?.rawValue ?? AudioQuality.standard.rawValue)
                }
            } catch {
                if error is CancellationError { throw error }
                if ConnectivityFailure.matches(error) { throw error }
                // Refused: no address from Kugou.
            }
            return nil
        case .bodian:
            // Bodian's own audioUrl flow as a provisional resource, labelled
            // with the tier it actually served. Previews throw inside
            // `playback`; the duration must also agree with the track.
            guard let song = track.platformSong, let reference = song.bodian else { return nil }
            do {
                let resource = try await BodianMusicAPI.shared.playback(
                    reference, quality: AudioQuality(rawValue: level))
                if let url = URL(string: resource.url), !isStreamURL(url),
                   downloadDurationAgrees(resourceDurationMS: resource.durationMS, track: track) {
                    return try await provisionalDownloadResource(
                        url: url, track: track, source: song.source.name,
                        quality: resource.quality.rawValue)
                }
            } catch {
                if error is CancellationError { throw error }
                if ConnectivityFailure.matches(error) { throw error }
                // Refused (preview / no rights): no address from Bodian.
            }
            return nil
        case .none:
            // Qishui, local and unknown tracks have no own download step.
            return nil
        }
    }

    /// Whether a platform's reported duration agrees with the track: when
    /// both are known they must match within the same tolerance the NetEase
    /// builder uses, which also rejects a trial URL passed off as the full
    /// song. A missing duration on either side cannot be checked, so it
    /// is accepted — the same trust the QQ vkey step already extends.
    /// Guards the Bodian download step (its `playback` reports a
    /// duration); the Kugou step has no reported duration and relies on
    /// `OfflineAudioValidator` instead (see above).
    static func downloadDurationAgrees(resourceDurationMS: Int, track: Track) -> Bool {
        guard resourceDurationMS > 0, track.duration > 0 else { return true }
        return abs(Double(resourceDurationMS) / 1000 - track.duration) <= max(2, track.duration * 0.03)
    }

    /// One unlock winner, as a downloadable resource. Unlock sources report
    /// no checksum or size, so the resource is provisional: the file's size
    /// comes from a HEAD probe and its checksum is computed while verifying.
    /// Quality is labelled with the tier the source actually served (the
    /// probe measures it); when the probe cannot tell, the conservative
    /// "standard" floor applies — nothing above standard is ever claimed
    /// without evidence (a FLAC file is relabelled lossless when finalized).
    /// The unlock race is asked for the download's tier, and a failure the
    /// player remembered for this song is cleared first: a download tap is
    /// an explicit request for the song, the same rule manual playback
    /// follows.
    private static func unlockDownloadResource(track: Track, level: String) async throws -> OfflineAudioResource {
        await UnblockFailureMemory.shared.remove(source: .custom, trackID: track.id)
        let quality = AudioQuality(rawValue: level) ?? .standard
        let resolution = await UnblockService.resolve(track, excluding: [], quality: quality)
        guard let source = resolution.source, !isStreamURL(source.url) else { throw OfflineAudioError.unavailable }
        return try await provisionalDownloadResource(url: source.url, track: track, source: source.displayName,
                                                     quality: source.servedQuality?.rawValue ?? AudioQuality.standard.rawValue)
    }

    /// A resource for a bare playback URL (QQ vkey / unlock): no checksum
    /// or size from the source, so the size is probed up front and the
    /// checksum is a stable placeholder until verification replaces it
    /// with the file's real one. The signed URL is used immediately —
    /// the caller (DownloadManager) starts the transfer right after
    /// resolving — and a trial or stream URL never reaches this point.
    /// Downloads are device-scoped now, so the identity always carries
    /// the device scope.
    private static func provisionalDownloadResource(url: URL, track: Track, source: String, quality: String) async throws -> OfflineAudioResource {
        guard track.duration > 0 else { throw OfflineAudioError.unavailable }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw OfflineAudioError.invalidResource }
        components.scheme = "https"
        guard let secureURL = components.url, !isStreamURL(secureURL) else { throw OfflineAudioError.unavailable }
        let (byteCount, mimeType, statusCode) = try await probeAudioURL(secureURL)
        guard let format = OfflineAudioFormat(url: secureURL, mimeType: mimeType),
              format.accepts(mimeType: mimeType) else {
            throw RejectedResponse(statusCode: statusCode, mimeType: mimeType)
        }
        let identity = OfflineAudioIdentity(accountScope: DownloadManager.scope, trackID: track.id, source: source,
                                            quality: quality, format: format,
                                            contentMD5: OfflineAudioIdentity.provisionalMD5(for: secureURL),
                                            md5Provisional: true)
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: byteCount, duration: track.duration)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: secureURL)
    }

    /// HLS playlists have no single file to save.
    private static func isStreamURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8")
    }

    /// Size (+ MIME type) of a direct audio URL without downloading it:
    /// HEAD first, then a one-byte ranged GET for servers that refuse HEAD.
    /// A URL that will not report its size cannot be reserved for or
    /// verified, so it cannot download. The status travels with the result
    /// so a non-audio answer can be reported as a rejection, with its code.
    private static func probeAudioURL(_ url: URL) async throws -> (byteCount: Int64, mimeType: String?, statusCode: Int) {
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 10
        if let probed = try? await probeAudioResponse(head) { return probed }
        var range = URLRequest(url: url)
        range.httpMethod = "GET"
        range.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        range.timeoutInterval = 10
        return try await probeAudioResponse(range)
    }

    private static func probeAudioResponse(_ request: URLRequest) async throws -> (byteCount: Int64, mimeType: String?, statusCode: Int) {
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OfflineAudioError.unavailable }
        guard (200..<300).contains(http.statusCode) else {
            throw RejectedResponse(statusCode: http.statusCode, mimeType: http.mimeType)
        }
        let mimeType = http.mimeType
        // A 206 response reports the *range* length, not the file: the
        // total lives in Content-Range ("bytes 0-0/<total>").
        if http.statusCode == 206,
           let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let total = contentRange.split(separator: "/").last,
           let byteCount = Int64(total), byteCount > 0 {
            return (byteCount, mimeType, http.statusCode)
        }
        guard http.expectedContentLength > 0 else { throw OfflineAudioError.unavailable }
        return (http.expectedContentLength, mimeType, http.statusCode)
    }

    static func downloadResource(data: SongURLData, track: Track) throws -> OfflineAudioResource {
        guard data.id == track.id, data.code == 200, data.freeTrialInfo == nil,
              let md5 = data.md5?.lowercased(), let quality = data.level,
              let format = data.type.flatMap({ OfflineAudioFormat(rawValue: $0.lowercased()) }),
              let rawURL = data.url, var components = URLComponents(string: rawURL),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil else { throw OfflineAudioError.unavailable }
        components.scheme = "https"
        guard let url = components.url else { throw OfflineAudioError.invalidResource }
        // Some download responses omit time, and some songs (cloud drive,
        // simplified entries) omit dt. Whichever is known supplies the duration;
        // when both are, they must agree, which also rejects a trial URL.
        let responseDuration = data.time > 0 ? Double(data.time) / 1000 : 0
        if responseDuration > 0, track.duration > 0, abs(responseDuration - track.duration) > max(2, track.duration * 0.03) {
            throw OfflineAudioError.invalidAudio
        }
        let duration = track.duration > 0 ? track.duration : responseDuration
        guard duration > 0 else { throw OfflineAudioError.unavailable }
        let identity = OfflineAudioIdentity(accountScope: DownloadManager.scope, trackID: track.id, source: Upstream.tag,
                                            quality: quality, format: format, contentMD5: md5)
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: Int64(data.size), duration: duration)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    static func lyric(id: Int) async throws -> LyricResponse {
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        // `/song/lyric/v1` also returns verbatim (word-by-word) `yrc`. Fall back
        // to the classic endpoint if it yields nothing usable, so plain lyrics
        // never regress.
        if let v1 = try? await eapi(LyricResponse.self, "/song/lyric/v1",
            ["id": id, "cp": false,
             "lv": 0, "kv": 0, "tv": 0, "rv": 0, "yv": 0, "ytv": 0, "yrv": 0]),
            (v1.lrc?.lyric?.isEmpty == false) || (v1.yrc?.lyric?.isEmpty == false) {
            return v1
        }
        try Task.checkCancellation()
        return try await eapi(LyricResponse.self, "/song/lyric",
                              ["id": id, "lv": -1, "kv": -1, "tv": -1, "rv": -1])
    }

    struct FMResponse: Decodable {
        let data: [Track]?
    }

    static func personalFM() async throws -> [Track] {
        if MusicProviderContext.shared.current != .netease {
            guard MusicProviderContext.shared.current.supports(.personalFM) else { throw MusicProviderError.unsupported }
            return try await PlatformMusicAPI.shared.recommendations(fm: true)
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(FMResponse.self, "/v1/radio/get").data ?? []
    }

    /// Through the eapi, as the like above: the same radio endpoints, the
    /// same risk control.
    /// Strict per-platform isolation (B1): `/radio/trash/add` is NetEase's
    /// FM feedback endpoint (catalog `.fmFeedback`: QQ/Kugou nil) — a
    /// foreign FM track's id must never reach it. The call sites gate on
    /// `isNetEaseResolvable`; this guard is the second lock, matching the
    /// sibling endpoints (`lyric`, `similarSongs`, `playlistBrief`).
    static func fmTrash(id: Int) async throws {
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/radio/trash/add",
                           ["alg": "RT", "songId": String(id), "time": "25"])
    }

    struct SimiSongResponse: Decodable {
        let songs: [Track]
    }

    static func similarSongs(id: Int, limit: Int = 30) async throws -> [Track] {
        if MusicProviderContext.shared.current == .qq { return try await PlatformMusicAPI.shared.qqSimilarSongs(id: id, limit: limit) }
        try MusicProviderContext.shared.requireNetease()
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(SimiSongResponse.self, "/v1/discovery/simiSong",
                       ["songid": id, "limit": limit, "offset": 0]).songs
    }

    // MARK: - Albums

    static func album(id: Int) async throws -> AlbumDetailResponse {
        try await album(provider: MusicProviderContext.shared.current, id: id)
    }

    /// One platform's album directly (Phase 4 page switching): public
    /// reads work without that platform's session active, so the
    /// NetEase branch calls eapi directly instead of requireNetease —
    /// a NetEase page opened from QQ still loads its public data.
    static func album(provider: MusicProvider, id: Int) async throws -> AlbumDetailResponse {
        if provider != .netease { return try await PlatformMusicAPI.shared.album(provider: provider, id: id) }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(AlbumDetailResponse.self, "/v1/album/\(id)")
    }

    struct NewAlbumsResponse: Decodable {
        let albums: [AlbumSummary]
    }

    static func newAlbums(area: String = "ALL", limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.newAlbums(limit: limit, offset: offset)
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(NewAlbumsResponse.self, "/album/new",
                       ["area": area, "limit": limit, "offset": offset, "total": true]).albums
    }

    struct AlbumDynamicResponse: Decodable {
        let isSub: Bool?
        let subCount: Int?
    }

    static func albumDynamic(id: Int) async throws -> AlbumDynamicResponse {
        try await albumDynamic(provider: MusicProviderContext.shared.current, id: id)
    }

    /// One platform's album subscription state directly (Phase 4 page
    /// switching). Qishui/Kugou have no dynamic endpoint: the star
    /// state stays false there (the toggle still works — it calls
    /// the platform's collection API).
    static func albumDynamic(provider: MusicProvider, id: Int) async throws -> AlbumDynamicResponse {
        if provider == .qq {
            return .init(isSub: try await PlatformMusicAPI.shared.qqAlbumSubscribed(id: id), subCount: nil)
        }
        if provider == .bodian {
            return .init(isSub: try await PlatformMusicAPI.shared.bodianAlbumCollected(id: id), subCount: nil)
        }
        guard provider == .netease else { throw MusicProviderError.unsupported }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(AlbumDynamicResponse.self, "/album/detail/dynamic", ["id": id])
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        try await subscribeAlbum(provider: MusicProviderContext.shared.current, id: id, subscribe: subscribe)
    }

    /// Subscribes/unsubscribes an album on one platform directly
    /// (Phase 4 page switching). A write needs that platform's
    /// session: without it the call fails honestly (login error),
    /// and the detail page toasts it. Kugou has no album-subscribe
    /// endpoint, so it reports unsupported (the previous no-arg path
    /// threw the same error there via requireNetease).
    static func subscribeAlbum(provider: MusicProvider, id: Int, subscribe: Bool) async throws {
        if provider == .qq { try await PlatformMusicAPI.shared.subscribeQQAlbum(id: id, subscribe: subscribe); return }
        if provider == .qishui { try await PlatformMusicAPI.shared.setQishuiCollection(.album, id: id, saved: subscribe); return }
        if provider == .bodian { try await PlatformMusicAPI.shared.setBodianCollection(.album, id: id, saved: subscribe); return }
        guard provider == .netease else { throw MusicProviderError.unsupported }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        _ = try await eapi(CodeOnly.self, "/album/\(subscribe ? "sub" : "unsub")", ["id": id])
    }

    // MARK: - Artists

    struct ArtistResponse: Decodable {
        let artist: ArtistSummary
        let hotSongs: [Track]
    }

    static func artist(id: Int) async throws -> ArtistResponse {
        try await artist(provider: MusicProviderContext.shared.current, id: id)
    }

    /// One platform's artist directly (Phase 4 page switching).
    /// Same public-read rule as album(provider:id:).
    static func artist(provider: MusicProvider, id: Int) async throws -> ArtistResponse {
        if provider != .netease { return try await PlatformMusicAPI.shared.artist(provider: provider, id: id) }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(ArtistResponse.self, "/v1/artist/\(id)")
    }

    struct ArtistAlbumsResponse: Decodable {
        let hotAlbums: [AlbumSummary]
        let more: Bool?
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        try await artistAlbums(provider: MusicProviderContext.shared.current, id: id, limit: limit, offset: offset)
    }

    /// One platform's artist albums directly (Phase 4 page switching).
    /// Same public-read rule as album(provider:id:).
    static func artistAlbums(provider: MusicProvider, id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        if provider != .netease { return try await PlatformMusicAPI.shared.artistAlbums(provider: provider, id: id, limit: limit, offset: offset) }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(ArtistAlbumsResponse.self, "/artist/albums/\(id)",
                       ["limit": limit, "offset": offset, "total": true])
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        try await subscribeArtist(provider: MusicProviderContext.shared.current, id: id, subscribe: subscribe)
    }

    /// Follows/unfollows an artist on one platform directly (Phase 4
    /// page switching). Same session rule as subscribeAlbum(provider:):
    /// a write without that platform's session fails honestly.
    static func subscribeArtist(provider: MusicProvider, id: Int, subscribe: Bool) async throws {
        if provider == .qq { try await PlatformMusicAPI.shared.followQQArtist(id: id, follow: subscribe); return }
        if provider == .qishui { try await PlatformMusicAPI.shared.setQishuiCollection(.artist, id: id, saved: subscribe); return }
        if provider == .bodian { try await PlatformMusicAPI.shared.setBodianCollection(.artist, id: id, saved: subscribe); return }
        if provider == .kugou { try await PlatformMusicAPI.shared.followKugouArtist(id: id, follow: subscribe); return }
        guard client.isLoggedIn else { throw MusicAPIError.needLogin }
        guard id > 0 else { throw MusicAPIError.business(code: -1, message: String(localized: "歌手信息无效，请重新打开页面")) }
        // Through the web API: through the eapi, following is refused with
        // -460, though unfollowing is not.
        let data = try await client.api("/artist/\(subscribe ? "sub" : "unsub")",
                                        ["artistId": String(id), "artistIds": "[\(id)]"])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    struct ToplistArtistResponse: Decodable {
        struct Body: Decodable {
            let artists: [ArtistSummary]
        }

        let list: Body
    }

    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        if MusicProviderContext.shared.current != .netease {
            return try await PlatformMusicAPI.shared.topArtists(limit: limit)
        }
        try MusicProviderContext.shared.requireNetease()
        return try await eapi(ToplistArtistResponse.self, "/toplist/artist",
                       ["type": 1, "limit": limit, "offset": 0, "total": true]).list.artists
    }

    struct SimiArtistResponse: Decodable {
        let artists: [ArtistSummary]
    }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        try await similarArtists(provider: MusicProviderContext.shared.current, id: id)
    }

    /// Similar artists on one platform directly (Phase 4 page
    /// switching). Same public-read rule as album(provider:id:).
    static func similarArtists(provider: MusicProvider, id: Int) async throws -> [ArtistSummary] {
        if provider == .qq { return try await PlatformMusicAPI.shared.qqSimilarArtists(id: id) }
        guard provider == .netease else { throw MusicProviderError.unsupported }
        guard id > 0 else { throw MusicProviderError.missingTrack }
        return try await eapi(SimiArtistResponse.self, "/discovery/simiArtist", ["artistid": id]).artists
    }

    // MARK: - Search

    enum SearchType: Int {
        case songs = 1
        case albums = 10
        case artists = 100
        case playlists = 1000
    }

    struct SearchResult: Decodable {
        let songs: [Track]?
        let albums: [AlbumSummary]?
        let artists: [ArtistSummary]?
        let playlists: [PlaylistSummary]?
        let songCount: Int?
        let albumCount: Int?
        let artistCount: Int?
        let playlistCount: Int?
    }

    struct SearchResponse: Decodable {
        let result: SearchResult?
    }

    static func search(_ keywords: String, type: SearchType,
                       limit: Int = 30, offset: Int = 0) async throws -> SearchResult {
        if MusicProviderContext.shared.current != .netease { return try await PlatformMusicAPI.shared.search(keywords, type: type, limit: limit, offset: offset) }
        try MusicProviderContext.shared.requireNetease()
        return try await searchNetease(keywords, type: type, limit: limit, offset: offset)
    }

    /// 只查网易，不跟随当前平台：解歌的 searchNetEase 要拿网易 id，
    /// 走分发的 search 会在非网易下拿到别家结果。解歌也是直接调 eapi，
    /// 不走 NeteaseAPI.search。
    static func searchNetease(_ keywords: String, type: SearchType,
                              limit: Int = 30, offset: Int = 0) async throws -> SearchResult {
        let resp = try await eapi(SearchResponse.self, "/cloudsearch/pc",
                                  ["s": keywords, "type": type.rawValue,
                                   "limit": limit, "offset": offset, "total": true])
        return resp.result ?? SearchResult(songs: nil, albums: nil, artists: nil, playlists: nil,
                                           songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
    }

    struct SearchSuggestResponse: Decodable {
        struct Body: Decodable {
            let songs: [Track]?
            let artists: [ArtistSummary]?
            let albums: [AlbumSummary]?
            let playlists: [PlaylistSummary]?
        }

        let result: Body?
    }

    static func searchSuggest(_ keywords: String) async throws -> SearchSuggestResponse.Body? {
        try await eapi(SearchSuggestResponse.self, "/search/suggest/web", ["s": keywords]).result
    }

    struct SearchDefaultResponse: Decodable {
        struct Body: Decodable {
            let showKeyword: String?
            let realkeyword: String?
        }

        let data: Body?
    }

    static func searchDefaultKeyword() async throws -> String? {
        try await eapi(SearchDefaultResponse.self, "/search/defaultkeyword/get").data?.showKeyword
    }

    // MARK: - Personalized extras

    struct PersonalizedNewsongResponse: Decodable {
        struct Item: Decodable {
            let id: Int
            let name: String?
            let song: Track?
        }

        let result: [Item]
    }

    static func personalizedNewSongs(limit: Int = 10) async throws -> [Track] {
        let resp = try await eapi(PersonalizedNewsongResponse.self, "/personalized/newsong",
                                  ["type": "recommend", "limit": limit, "areaId": 0])
        return resp.result.compactMap(\.song)
    }
}
