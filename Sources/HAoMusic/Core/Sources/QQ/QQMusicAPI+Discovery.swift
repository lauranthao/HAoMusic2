// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 发现（评论、排行榜、推荐、电台、歌手、每日推荐、听歌排行）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    func comments(songID: Int, limit: Int = 25, pagenum: Int = 0) async throws -> QQCommentPage {
        let json = try await postForm("https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg?format=json&cid=205360772&reqtype=2", body: [
            "biztype": 1,
            "topid": songID,
            "LoginUin": 0,
            "cmd": 8,
            "pagenum": max(pagenum, 0),
            "pagesize": min(max(limit, 1), 25)
        ])
        let hot = pagenum == 0 ? (((json["hot_comment"] as? [String: Any])?["commentlist"] as? [[String: Any]]) ?? []) : []
        let normal = ((json["comment"] as? [String: Any])?["commentlist"] as? [[String: Any]]) ?? []
        let commentTotal = ((json["comment"] as? [String: Any])?["commenttotal"] as? Int) ?? 0
        var seen = Set<String>()
        var result: [ProviderSongComment] = []
        for item in hot + normal {
            let rootID = item["rootcommentid"] as? String ?? ""
            let commentID = item["commentid"] as? String ?? ""
            let key = rootID + "_" + commentID
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            var content = Self.decodeCommentEmoji(item["rootcommentcontent"] as? String ?? "")
            content = content.replacingOccurrences(of: "\\n", with: "\n")
            guard !content.isEmpty else { continue }
            var nick = item["nick"] as? String ?? ""
            if nick.isEmpty { nick = item["rootcommentnick"] as? String ?? "" }
            if nick.hasPrefix("@") { nick = String(nick.dropFirst()) }
            let avatar = item["avatarurl"] as? String ?? ""
            let time = item["time"] as? TimeInterval ?? 0
            result.append(ProviderSongComment(
                id: key.hashValue,
                content: content,
                nickname: nick,
                avatarURL: avatar.isEmpty ? nil : URL(string: avatar),
                time: time > 0 ? Date(timeIntervalSince1970: time) : Date(),
                likedCount: item["praisenum"] as? Int ?? 0,
                isHot: true
            ))
        }
        return QQCommentPage(comments: result, total: commentTotal)
    }

    /// QQ 评论表情解码（[em]eXXXXXX[/em] → 对应 Unicode 表情）

    static let commentEmojis: [String: String] = [
        "e400846": "😘",
        "e400874": "😴",
        "e400825": "😃",
        "e400847": "😙",
        "e400835": "😍",
        "e400873": "😳",
        "e400836": "😎",
        "e400867": "😭",
        "e400832": "😊",
        "e400837": "😏",
        "e400875": "😫",
        "e400831": "😉",
        "e400855": "😡",
        "e400823": "😄",
        "e400862": "😨",
        "e400844": "😖",
        "e400841": "😓",
        "e400830": "😈",
        "e400828": "😆",
        "e400833": "😋",
        "e400822": "😀",
        "e400843": "😕",
        "e400829": "😇",
        "e400824": "😂",
        "e400834": "😌",
        "e400877": "😷",
        "e400132": "🍉",
        "e400181": "🍺",
        "e401067": "☕️",
        "e400186": "🥧",
        "e400343": "🐷",
        "e400116": "🌹",
        "e400126": "🍃",
        "e400613": "💋",
        "e401236": "❤️",
        "e400622": "💔",
        "e400637": "💣",
        "e400643": "💩",
        "e400773": "🔪",
        "e400102": "🌛",
        "e401328": "🌞",
        "e400420": "👏",
        "e400914": "🙌",
        "e400408": "👍",
        "e400414": "👎",
        "e401121": "✋",
        "e400396": "👋",
        "e400384": "👉",
        "e401115": "✊",
        "e400402": "👌",
        "e400905": "🙈",
        "e400906": "🙉",
        "e400907": "🙊",
        "e400562": "👻",
        "e400932": "🙏",
        "e400644": "💪",
        "e400611": "💉",
        "e400185": "🎁",
        "e400655": "💰",
        "e400325": "🐥",
        "e400612": "💊",
        "e400198": "🎉",
        "e401685": "⚡️",
        "e400631": "💝",
        "e400768": "🔥",
        "e400432": "👑",
    ]

    static func decodeCommentEmoji(_ raw: String) -> String {
        var text = raw
        while let range = text.range(of: #"\[em\]e\d+\[/em\]"#, options: .regularExpression) {
            let token = String(text[range])
            let code = token.replacingOccurrences(of: "[em]", with: "").replacingOccurrences(of: "[/em]", with: "")
            text.replaceSubrange(range, with: commentEmojis[code] ?? "")
        }
        return text
    }

    /// QQ 峰尖榜总览（榜单列表在响应的 data.topList，字段为 topTitle / picUrl）

    func topLists() async throws -> [QQTopInfo] {
        let url = "https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg?format=json"
        let json = try await get(url)
        let data = json["data"] as? [String: Any] ?? json
        let list = data["topList"] as? [[String: Any]] ?? []
        var result: [QQTopInfo] = []
        for item in list {
            guard let id = item["id"] as? Int else { continue }
            let name = item["topTitle"] as? String ?? (item["title"] as? String ?? "")
            // 总览接口同时返回 MV/有声等非歌曲榜单；它们的详情接口没有可解析的歌曲，
            // 继续展示会让用户点进一个空白榜单。只保留歌曲榜单。
            guard !Self.isNonSongTopList(id: id, name: name) else { continue }
            let songs = (item["songList"] as? [[String: Any]]) ?? []
            let topNames = songs.compactMap { $0["songname"] as? String }.prefix(3).map { $0 }
            result.append(QQTopInfo(
                id: id,
                name: name,
                subTitle: item["subTitle"] as? String ?? "",
                topSongNames: topNames,
                coverURL: Self.normalizedQQImageURL(item["picUrl"])
            ))
        }
        return result
    }

    static func isNonSongTopList(id: Int, name: String) -> Bool {
        // These IDs are currently exposed by QQ's overview endpoint but return no
        // playable song records from fcg_v8_toplist_cp.fcg.
        if id == 201 || id == 75 { return true }
        let normalized = name.lowercased()
        return normalized.contains("mv") || name.contains("有声") || name.contains("电台")
    }

    func topListEntries(topid: Int, limit: Int = 100) async throws -> [ToplistEntry] {
        let payload = try await operation("musicToplist.ToplistInfoServer", "GetDetail",
                                          ["topid": topid, "offset": 0, "num": limit])
        let chart = payload["data"] as? [String: Any] ?? [:]
        let ranks = chart["song"] as? [[String: Any]] ?? []
        let infos = payload["songInfoList"] as? [[String: Any]] ?? []
        let songs = Dictionary(infos.compactMap { raw -> (Int, ProviderSong)? in
            guard let song = song(from: raw) else { return nil }
            return (song.id, song)
        }, uniquingKeysWith: { first, _ in first })
        return ranks.compactMap { raw in
            guard let id = Self.chartInteger(raw["songId"]), let song = songs[id] else { return nil }
            let movement = Self.toplistMovement(raw)
            return ToplistEntry(song: song, previousRank: movement.previousRank, growthRatio: movement.growthRatio)
        }
    }

    static func chartInteger(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        return (value as? String).flatMap(Int.init)
    }

    static func toplistMovement(_ raw: [String: Any]) -> (previousRank: Int?, growthRatio: Double?) {
        guard let rank = chartInteger(raw["rank"]), rank > 0,
              let type = chartInteger(raw["rankType"]) else { return (nil, nil) }
        let value = raw["rankValue"].map { String(describing: $0) } ?? ""
        switch type {
        case 1, 2:
            guard let delta = Int(value), delta >= 0 else { return (nil, nil) }
            let previous = type == 1 ? rank + delta : rank - delta
            return (previous > 0 ? previous : nil, nil)
        case 3: return (rank, nil)
        case 4: return (0, nil)
        case 6:
            guard let ratio = Double(value.replacingOccurrences(of: "%", with: "")), ratio.isFinite else { return (nil, nil) }
            return (nil, ratio)
        default: return (nil, nil)
        }
    }

    /// 某个峰尖榜的歌曲列表

    func topListSongs(topid: Int, limit: Int = 30) async throws -> [ProviderSong] {
        let url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?format=json&page=detail&type=top&topid=\(topid)&song_begin=0&song_num=\(limit)"
        let json = try await get(url)
        let list = json["songlist"] as? [[String: Any]] ?? []
        return list.compactMap { item -> ProviderSong? in
            if let data = item["data"] as? [String: Any] {
                return song(from: data)
            }
            return song(from: item)
        }
    }

    /// QQ 每日推荐：热歌/新歌/飙升 三榜混合，按日期种子确定性打乱，每日轮换且与单个榜单内容区分

    func recommendSongs(limit: Int = 30) async throws -> [ProviderSong] {
        let day = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 0
        var songs: [ProviderSong] = []
        var seen = Set<String>()
        let per = max(8, (limit + 2) / 3)
        for topid in [26, 27, 62] {
            guard let list = try? await topListSongs(topid: topid, limit: per) else { continue }
            for song in list where !seen.contains(song.identityKey) {
                seen.insert(song.identityKey)
                songs.append(song)
            }
        }
        var rng = SeededRNG(state: UInt64(day) &* 2654435761)
        songs.shuffle(using: &rng)
        return Array(songs.prefix(limit))
    }

    func discoveryPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        let module = "music.playlist.PlaylistSquare"
        let fields = ["From": 0, "Size": min(60, limit)]
        let data: [String: Any]
        if let credential = currentAuth.collectionCredential {
            data = try await collectionOperation(module, "GetRecommendFeed", fields, credential: credential)
        } else {
            data = try await operation(module, "GetRecommendFeed", fields)
        }
        let items = (data["List"] as? [[String: Any]] ?? []).compactMap { $0["Playlist"] as? [String: Any] }
        return items.compactMap(Self.feedPlaylist)
    }

    func playlistCategories() async throws -> [QQMusicCatalogOption] {
        let data = try await operation("music.web_category_svr", "get_hot_category", ["qq": ""])
        let groups = data["category"] as? [[String: Any]] ?? []
        var seen = Set<Int>()
        return groups.flatMap { $0["items"] as? [[String: Any]] ?? [] }.compactMap { item in
            guard let id = item["item_id"] as? Int, id > 0, seen.insert(id).inserted,
                  let name = item["item_name"] as? String, !name.isEmpty else { return nil }
            return .init(id: id, name: name)
        }
    }

    func categoryPlaylists(id: Int, page: Int) async throws -> (items: [ProviderPlaylist], more: Bool) {
        let size = 25
        let data = try await operation("music.playlist.PlayListCategory", "get_category_content",
            ["caller": "0", "category_id": id, "page": page, "size": size, "use_page": 1])
        guard Self.integerValue(data["retcode"]) == 0, let content = data["content"] as? [String: Any],
              let rows = content["v_item"] as? [[String: Any]] else { throw ProviderRequestError.decoding("QQ Music category playlists") }
        return (rows.compactMap(Self.feedPlaylist), (page + 1) * size < Self.integerValue(content["total_cnt"]))
    }

    static func feedPlaylist(_ row: [String: Any]) -> ProviderPlaylist? {
        guard var basic = row["basic"] as? [String: Any] else { return nil }
        if let cover = basic["cover"] as? [String: Any] {
            basic["picurl"] = ["default_url", "big_url", "medium_url", "small_url"].lazy
                .compactMap { cover[$0] as? String }.first { !$0.isEmpty }
        }
        return playlist(fromQQDiss: basic)
    }

    func newSongs() async throws -> [ProviderSong] {
        let data = try await operation("newsong.NewSongServer", "get_new_song_info", ["type": 5])
        return try recommendationSongs(data["songlist"])
    }

    func radios() async throws -> [ProviderPlaylist] {
        let credential = try collectionCredential()
        let data = try await collectionOperation("pf.radiosvr", "GetRadiolist", ["uin": credential.id], credential: credential)
        let groups = data["radio_list"] as? [[String: Any]] ?? []
        var seen = Set<Int>()
        return groups.flatMap { $0["list"] as? [[String: Any]] ?? [] }.compactMap { row in
            guard let id = row["id"] as? Int, id > 0, seen.insert(id).inserted,
                  let name = row["title"] as? String, !name.isEmpty else { return nil }
            var item = ProviderPlaylist(id: id, name: name, coverURL: Self.normalizedQQImageURL(row["pic_url"]), source: .qq)
            item.isQQRadio = true
            return item
        }
    }

    func radioSongs(id: Int) async throws -> [ProviderSong] {
        if id == 99 { return try await guessYouLike() }
        let data = try await collectionOperation("pf.radiosvr", "GetRadiosonglist",
            ["id": id, "firstplay": 0, "num": 9], credential: collectionCredential())
        return try recommendationSongs(data["track_list"])
    }

    func singers(limit: Int) async throws -> [ProviderArtist] {
        let data = try await operation("music.musichallSinger.SingerList", "GetSingerListIndex",
            ["area": -100, "sex": -100, "genre": -100, "index": -100, "sin": 0, "cur_page": 1])
        let list = data["singerlist"] as? [[String: Any]] ?? []
        return Array(list.compactMap { row -> ProviderArtist? in
            guard let id = row["singer_mid"] as? String, !id.isEmpty, let name = row["singer_name"] as? String else { return nil }
            return .init(id: id, name: name, coverURL: Self.normalizedQQImageURL(row["singer_pic"]) ?? Self.singerPhotoURL(id), source: .qq)
        }.prefix(limit))
    }

    func singerProfile(mid: String, name: String) async throws -> (name: String, cover: URL?, description: String) {
        let mid = try await resolvedSingerMID(mid, name: name)
        let data = try await operation("music.musichallSinger.SingerInfoInter", "GetSingerDetail",
            ["singer_mids": [mid], "pic": 1, "group_singer": 1, "wiki_singer": 1, "ex_singer": 1])
        guard let row = (data["singer_list"] as? [[String: Any]])?.first,
              let basic = row["basic_info"] as? [String: Any], basic["singer_mid"] as? String == mid else {
            throw ProviderRequestError.decoding("QQ Music singer profile")
        }
        let extra = row["ex_info"] as? [String: Any]
        let pic = row["pic"] as? [String: Any]
        return (basic["name"] as? String ?? name, Self.normalizedQQImageURL(pic?["pic"] ?? pic?["big_black"]),
                extra?["desc"] as? String ?? "")
    }

    func dailySongs() async throws -> [ProviderSong] {
        let data = try await collectionOperation("music.srfDissInfo.aiDissInfo", "uniform_get_Dissinfo",
            ["dirid": 202, "optype": 3, "tag": 1, "userinfo": 0, "pic_dpi": 300], credential: collectionCredential())
        return try recommendationSongs(data["songlist"])
    }

    func radioRadar(page: Int) async throws -> (songs: [ProviderSong], more: Bool) {
        let data = try await collectionOperation("music.recommend.TrackRelationServer", "GetRadarSong",
            ["Page": page, "ReqType": 0, "FavSongs": [], "EntranceSongs": []], credential: collectionCredential())
        let rows = (data["VecSongs"] as? [[String: Any]] ?? []).compactMap { $0["Track"] as? [String: Any] }
        return (try recommendationSongs(rows), data["HasMore"] as? Bool == true)
    }

    func guessYouLike(poolID: String? = nil) async throws -> [ProviderSong] {
        let credential = try collectionCredential()
        var params: [String: Any] = ["id": 99, "firstplay": 1, "num": 15]
        if let poolID {
            params = ["id": 99, "num": 5, "ext": ["scene_id": poolID]]
        }
        let data = try await collectionOperation("music.radioProxy.MbTrackRadioSvr", "get_radio_track", params, credential: credential)
        return try recommendationSongs(data["tracks"])
    }

    /// The logged-in user's QQ Music profile name and avatar. Web profile calls can
    /// return 1000 or the blank QQ nickname, while the app session sees the music profile.

    func loginProfileHeader() async throws -> (name: String, avatar: String?) {
        let credential = try collectionCredential()
        return try await loginProfileHeader(credential: credential)
    }

    /// The same profile header for any saved account's credentials, not
    /// just the active session's (F1: add-time avatar + list-open
    /// backfill). No renewal — an expired key throws and the caller keeps
    /// the stored nickname/avatar. Calls the transport directly with the
    /// given credential instead of `collectionOperation`, which only
    /// serves the current session's credential.
    func loginProfileHeader(credential: QQMusicCollectionCredential) async throws -> (name: String, avatar: String?) {
        var lastError: Error = ProviderRequestError.decoding("QQ Music profile header")
        for uin in [credential.encryptedID, credential.id] where !uin.isEmpty {
            do {
                let data = try await collections.call("music.UnifiedHomepage.UnifiedHomepageSrv", "GetHomepageHeader",
                    ["uin": uin, "IsQueryTabDetail": 0], credential: credential) { true }
                let base = (data["Info"] as? [String: Any])?["BaseInfo"] as? [String: Any]
                let name = Self.text(base?["Name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let avatar = [base?["BigAvatar"], base?["Avatar"]].map { Self.text($0) }.first { !$0.isEmpty }
                return (name, avatar)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func recommendationSongs(_ value: Any?) throws -> [ProviderSong] {
        guard let rows = value as? [[String: Any]] else { throw ProviderRequestError.decoding("QQ Music recommendations") }
        return rows.compactMap { song(from: Self.unwrapQQSong($0)) }
    }

    /// Checks a saved login with an account-only call. It never renews the key, so checking
    /// an inactive account cannot rotate credentials that another session still holds.
    /// Static so the login-validity check can run in a @Sendable closure without
    /// capturing the (non-Sendable) API object.

    static func sessionValidity(transport: QQMusicCollectionTransport, credential: QQMusicCollectionCredential?) async -> MusicAccountValidity {
        guard let credential else { return .invalid }
        do {
            _ = try await transport.call("music.individuation.ListenReportSvr", "GetRank",
                ["type": 1, "uin": "", "version": "v2", "token": ""], credential: credential) { true }
            return .valid
        } catch QQMusicSessionError.expired {
            return .invalid
        } catch {
            return .unknown
        }
    }

    /// Instance entry kept for existing callers (account manager).

    func sessionValidity(credential: QQMusicCollectionCredential?) async -> MusicAccountValidity {
        await Self.sessionValidity(transport: collections, credential: credential)
    }

    func listeningRank(period: Int, date: String? = nil) async throws -> [(song: ProviderSong, count: Int)] {
        var fields: [String: Any] = ["type": period, "uin": "", "version": "v2", "token": ""]
        fields["date"] = date
        let data = try await collectionOperation("music.individuation.ListenReportSvr", "GetRank", fields,
            credential: collectionCredential())
        return (data["rank"] as? [[String: Any]] ?? []).compactMap { row in
            guard let track = row["track"] as? [String: Any], let item = song(from: track),
                  let count = row["listenCnt"] as? Int, count >= 0 else { return nil }
            return (item, count)
        }
    }

    func songVersions(songID: Int) async throws -> [ProviderSong] {
        let data = try await operation("music.musichallSong.OtherVersionServer", "GetOtherVersionSongs", ["songid": songID])
        return (data["versionList"] as? [[String: Any]] ?? []).compactMap { song(from: Self.unwrapQQSong($0)) }
    }

    func songLabels(songID: Int) async throws -> [String] {
        let data = try await operation("music.recommend.TrackRelationServer", "GetSongLabels", ["songid": songID])
        return (data["labels"] as? [[String: Any]] ?? []).compactMap { $0["tagTxt"] as? String }.filter { !$0.isEmpty }
    }

    func songFavoriteCount(songID: Int) async throws -> Int? {
        let data = try await operation("music.musicasset.SongFavRead", "GetSongFansNumberById", ["v_songId": [songID]])
        let counts = data["m_numbers"] as? [String: Any]
        return Int(Self.text(counts?[String(songID)]))
    }

    func similarSongs(songID: Int, limit: Int) async throws -> [ProviderSong] {
        let data = try await collectionOperation("music.recommend.TrackRelationServer", "GetSimilarSongs",
            ["songid": songID], credential: collectionCredential())
        let groups = data["vecSongNew"] as? [[String: Any]] ?? []
        let rows = groups.flatMap { $0["songs"] as? [[String: Any]] ?? [] }.compactMap { $0["track"] as? [String: Any] }
        return Array(try recommendationSongs(rows).prefix(limit))
    }

    func relatedPlaylists(songID: Int) async throws -> [ProviderPlaylist] {
        let data = try await collectionOperation("music.recommend.TrackRelationServer", "GetRelatedPlaylist",
            ["songid": songID, "vecPlaylist": []], credential: collectionCredential())
        let groups = data["vecPlaylistNew"] as? [[String: Any]] ?? []
        return groups.flatMap { $0["playlists"] as? [[String: Any]] ?? [] }.compactMap(Self.playlist(fromQQDiss:))
    }

    func newAlbums(area: Int = 1, limit: Int, offset: Int) async throws -> [ProviderAlbum] {
        let data = try await operation("newalbum.NewAlbumServer", "get_new_album_info",
            ["area": area, "sin": 0, "start": offset, "num": min(60, limit)])
        let rows = data["albums"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let mid = row["mid"] as? String, !mid.isEmpty, let name = row["name"] as? String else { return nil }
            let singers = (row["singers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let extras = row["ex"] as? [String: Any]
            return .init(id: mid, name: name, artistName: singers.joined(separator: " / "), coverURL: Self.photoURL(mid),
                         source: .qq, trackCount: extras?["track_nums"] as? Int)
        }
    }

    func similarArtists(mid: String, name: String) async throws -> [ProviderArtist] {
        let mid = try await resolvedSingerMID(mid, name: name)
        let data = try await operation("music.SimilarSingerSvr", "GetSimilarSingerList", ["singerMid": mid, "number": 10])
        return (data["singerlist"] as? [[String: Any]] ?? []).compactMap { row in
            guard let mid = row["singerMid"] as? String, !mid.isEmpty, let name = row["singerName"] as? String else { return nil }
            return .init(id: mid, name: name, coverURL: Self.normalizedQQImageURL(row["singerPic"]) ?? Self.singerPhotoURL(mid), source: .qq)
        }
    }
}

/// 可播种随机数生成器（用于每日推荐按日期确定性打乱，同一天内刷新结果一致）
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}
