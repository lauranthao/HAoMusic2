// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗曲库与社交（关注歌手/专辑、艺人歌曲、评论、播放历史、云盘）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    var libraryCredentials: [String: String] {
        playlistCredentials ?? playbackCredentials ?? KugouMusicAuth.shared.exportedCredentials
    }

    func libraryIdentity() throws -> (credentials: [String: String], uid: String, token: String) {
        let credentials = libraryCredentials
        let uid = credentials["userid"] ?? credentials["user_id"] ?? ""
        let token = credentials["token"] ?? ""
        // 上游这里抛 NeteaseAPIError.needLogin；HAo 没有这个类型，
        // 用歌单登录态缺失时同款的提示代替。
        guard !uid.isEmpty, !token.isEmpty else { throw ProviderRequestError.unknown("请先登录酷狗音乐") }
        return (credentials, uid, token)
    }

    /// 账号侧通用请求：3116 签名 + 登录 token，响应先过成功判定。

    static func validateLibraryResponse(_ json: [String: Any], requiresData: Bool = true) throws {
        guard int(json["status"]) == 1, int(json["error_code"] ?? 0) == 0,
              (!requiresData || json["data"] is [String: Any]) else {
            throw ProviderRequestError.unknown("酷狗账号数据读取失败（\(int(json["error_code"]))），请刷新或重新登录")
        }
    }

    /// 当前账号关注的歌手。`p` 参数是 clienttime + token 经 RSA 裸加密
    /// 后的十六进制（数据补零到 128 字节再加密）。

    func followedSingers() async throws -> [ProviderArtist] {
        let identity = try libraryIdentity()
        let clientTime = Int(Date().timeIntervalSince1970)
        let message = try JSONSerialization.data(withJSONObject: ["clienttime": clientTime, "token": identity.token], options: [.sortedKeys])
        guard let encrypted = Self.rsaEncryptRaw(message, publicKeyBase64: rsaPublicKeyBase64) else { throw ProviderRequestError.network }
        let json = try await libraryRequest("/v4/follow_list", params: ["plat": "1", "clienttime": String(clientTime)],
            data: ["merge": 2, "need_iden_type": 1, "ext_params": "k_pic,jumptype,singerid,score", "userid": identity.uid,
                   "type": 0, "id_type": 0, "p": encrypted.kgHexString.uppercased()],
            requiresData: false, headers: ["x-router": "relationuser.kugou.com"])
        return Self.followedSingers(in: json)
    }

    static func followedSingers(in json: [String: Any]) -> [ProviderArtist] {
        var seen = Set<String>()
        return deepArrays(json, names: ["lists", "list", "info"]).compactMap { row in
            let id = string(row["singerid"] ?? row["singer_id"] ?? row["userid"])
            let name = clean(string(row["nickname"] ?? row["singername"] ?? row["name"]))
            guard !id.isEmpty, id != "0", !name.isEmpty, seen.insert(id).inserted else { return nil }
            let cover = string(row["k_pic"] ?? row["pic"] ?? row["avatar"]).replacingOccurrences(of: "{size}", with: "240")
            return ProviderArtist(id: id, name: name, coverURL: URL(string: cover), source: .kugou)
        }
    }

    /// RSA 裸加密（无填充，数据补零到 128 字节）：关注接口的信封用。

    func artistSongs(authorID: String, page: Int = 1, limit: Int = 100) async throws -> [ProviderSong] {
        let target = min(max(limit, 1), 100)
        var songs: [ProviderSong] = []
        var seen = Set<String>()

        let upstream = (try? await upstreamArtistSongs(authorID: authorID, page: page, limit: target)) ?? []
        for song in upstream where seen.insert(song.identityKey).inserted {
            songs.append(song)
        }

        if songs.count < target {
            let singer = (try? await officialArtistSongs(authorID: authorID, page: page, limit: target)) ?? []
            if !singer.isEmpty {
                for song in singer where seen.insert(song.identityKey).inserted {
                    songs.append(song)
                }
            }
        }

        if songs.count < target {
            let legacy = (try? await legacyArtistSongs(authorID: authorID, page: page, limit: target)) ?? []
            if !legacy.isEmpty {
                for song in legacy where seen.insert(song.identityKey).inserted {
                    songs.append(song)
                }
            }
        }

        return Array(songs.prefix(target))
    }

    func upstreamArtistSongs(authorID: String, page: Int, limit: Int) async throws -> [ProviderSong] {
        let target = min(max(limit, 1), 100)
        let response = try await upstreamRequest(
            "/openapi/kmr/v2/audio_group/author",
            params: [
                "author_id": authorID,
                "area_code": "all",
                "sort": "1",
                "page": "\(max(page, 1))",
                "pagesize": "\(target)",
                "replace_api_version": "1",
                "mvdata_need": "1",
                "show_audio_honor": "1",
                "show_audio_tag": "1",
                "replace_need": "1",
            ],
            headers: ["kg-tid": "36"]
        )
        let rows = Self.deepArrays(
            response.json,
            names: ["songs", "songlist", "list", "info", "audio", "data"]
        )
        return rows.compactMap(Self.mapCompleteTrack)
    }

    /// 酷狗移动端歌手歌曲列表，通常比作者接口更完整。

    func officialArtistSongs(authorID: String, page: Int, limit: Int) async throws -> [ProviderSong] {
        let target = min(max(limit, 1), 100)
        var components = URLComponents(string: "https://mobilecdn.kugou.com/api/v3/singer/song")!
        components.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "singerid", value: authorID),
            URLQueryItem(name: "page", value: "\(max(page, 1))"),
            URLQueryItem(name: "pagesize", value: "\(target)"),
            URLQueryItem(name: "sorttype", value: "2"),
            URLQueryItem(name: "sort", value: "1"),
            URLQueryItem(name: "with_res_tag", value: "1"),
            URLQueryItem(name: "identity", value: "3"),
            URLQueryItem(name: "plat", value: "0"),
            URLQueryItem(name: "area_code", value: "1"),
            URLQueryItem(name: "version", value: "9108"),
        ]
        guard let url = components.url else { return [] }
        let json = try await getJSON(url, ua: Self.browserUA)
        let rows = Self.deepArrays(json, names: ["info", "songs", "songlist", "list", "data"])
        let songs = rows.compactMap(Self.mapCompleteTrack)
        if !songs.isEmpty {
        }
        return songs
    }

    /// 老版作者歌曲接口作为分页补充，避免新版接口固定只返回 19 首。

    func legacyArtistSongs(authorID: String, page: Int, limit: Int) async throws -> [ProviderSong] {
        let auth = KugouMusicAuth.shared
        let clientTime = Int(Date().timeIntervalSince1970)
        var data: [String: Any] = [
            "appid": upstreamAppID,
            "clientver": upstreamClientVersion,
            "mid": auth.mid,
            "clienttime": clientTime,
            "key": upstreamParamsKey("\(clientTime)"),
            "author_id": authorID,
            "pagesize": min(max(limit, 1), 100),
            "page": max(page, 1),
            "sort": 1,
            "area_code": "all",
        ]
        if !auth.userId.isEmpty {
            data["userid"] = Int(auth.userId) ?? 0
            data["kguid"] = Int(auth.userId) ?? 0
        }
        if !auth.token.isEmpty { data["token"] = auth.token }
        let body = try JSONSerialization.data(withJSONObject: data)
        let bodyString = String(data: body, encoding: .utf8) ?? ""
        var params = upstreamBaseParams()
        params["clienttime"] = "\(clientTime)"
        params["signature"] = upstreamAndroidSignature(params: params, data: bodyString)
        let response = try await request(
            "/kmr/v1/audio_group/author",
            baseURL: "https://openapi.kugou.com",
            method: "POST",
            params: params,
            body: body,
            headers: upstreamHeaders(extra: [
                "x-router": "openapi.kugou.com",
                "kg-tid": "220",
                "clienttime": "\(clientTime)",
                "Content-Type": "application/json",
            ])
        )
        let rows = Self.deepArrays(response.json, names: ["songs", "songlist", "list", "info", "audio", "data"])
        return rows.compactMap(Self.mapCompleteTrack)
    }

    /// 基于酷狗官方歌曲搜索结果聚合专辑，保留官方专辑名、歌手与封面。

    func albumSongs(album: ProviderAlbum) async throws -> [ProviderSong] {
        var albumID = Int64(album.id)
        if albumID == nil {
            let candidates = try await searchSongs(keyword: "\(album.artistName) \(album.name)", limit: 100)
            let ids = Set(candidates.filter {
                $0.album.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare(album.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame &&
                !$0.artists.isEmpty && $0.artists.localizedCaseInsensitiveCompare(album.artistName) == .orderedSame
            }.compactMap { $0.kugouAlbumId.flatMap(Int64.init) })
            guard ids.count == 1 else { throw ProviderRequestError.unknown("无法确定此专辑的唯一编号，请重新搜索专辑") }
            albumID = ids.first
        }
        guard let albumID, albumID > 0 else { throw ProviderRequestError.unknown("专辑编号无效") }
        var result: [ProviderSong] = []
        var seen = Set<String>()
        for page in 1...100 {
            let response = try await upstreamRequest("/v1/album_audio/lite", method: "POST",
                data: ["album_id": albumID, "is_buy": "", "page": page, "pagesize": 30],
                headers: ["x-router": "openapi.kugou.com", "kg-tid": "255"])
            guard Self.int(response.json["status"]) == 1,
                  let data = response.json["data"] as? [String: Any],
                  let rows = data["songs"] as? [[String: Any]] else {
                throw ProviderRequestError.unknown("专辑曲目加载失败")
            }
            var added = 0
            for row in rows {
                guard let song = Self.mapAlbumTrack(row, albumID: String(albumID)),
                      seen.insert(song.identityKey).inserted else { continue }
                result.append(song); added += 1
            }
            let total = Self.int(data["total"])
            if rows.count < 30 || (total > 0 && result.count >= total) { return result }
            guard added > 0 else { throw ProviderRequestError.unknown("专辑分页没有返回新的曲目") }
        }
        throw ProviderRequestError.unknown("专辑曲目超出分页范围")
    }

    func comments(mixSongID: String, hash: String?, page: Int = 1, limit: Int = 30) async throws -> KugouCommentPage {
        var commentID = mixSongID.trimmingCharacters(in: .whitespacesAndNewlines)
        if commentID.isEmpty || Int(commentID) == nil {
            commentID = try await commentAudioID(hash: hash) ?? commentID
        }
        guard !commentID.isEmpty else {
            throw ProviderRequestError.unknown("酷狗评论缺少歌曲 ID")
        }
        let params = [
            "mixsongid": commentID,
            "need_show_image": "1",
            "p": "\(max(page, 1))",
            "pagesize": "\(min(max(limit, 1), 30))",
            "show_classify": "1",
            "show_hotword_list": "1",
            "extdata": "0",
            "code": "fc4be23b4e972707f36b8a828a93ba8a",
        ]
        let json: [String: Any]
        do {
            let response = try await gatewayRequest(
                "/mcomment/v1/cmtlist",
                baseURL: gateway,
                method: "POST",
                params: params,
                headers: ["x-router": "mcomment.service.kugou.com"]
            )
            json = response.json
        } catch {
            do {
                json = try await gatewayCommentJSON(params: params)
            } catch {
                json = try await legacyCommentJSON(childrenID: commentID, page: page, limit: limit)
            }
        }
        let parsed = Self.parseComments(json: json, page: page, songName: commentID)
        if parsed.comments.isEmpty, let legacy = try? await legacyCommentJSON(childrenID: commentID, page: page, limit: limit) {
            return Self.parseComments(json: legacy, page: page, songName: commentID)
        }
        return parsed
    }

    func gatewayCommentJSON(params: [String: String]) async throws -> [String: Any] {
        do {
            let response = try await gatewayRequest(
                "/mcomment/v1/cmtlist",
                baseURL: gateway,
                method: "GET",
                params: params,
                headers: ["x-router": "mcomment.service.kugou.com"]
            )
            return response.json
        } catch {
            let response = try await gatewayRequest(
                "/m.comment.service/v1/cmtlist",
                baseURL: gateway,
                method: "GET",
                params: params,
                headers: ["x-router": "m.comment.service.kugou.com"]
            )
            return response.json
        }
    }

    func legacyCommentJSON(childrenID: String, page: Int, limit: Int) async throws -> [String: Any] {
        var components = URLComponents(string: "http://m.comment.service.kugou.com/index.php")!
        components.queryItems = [
            URLQueryItem(name: "r", value: "commentsv2/getCommentWithLike"),
            URLQueryItem(name: "childrenid", value: childrenID),
            URLQueryItem(name: "code", value: "fc4be23b4e972707f36b8a828a93ba8a"),
            URLQueryItem(name: "extdata", value: "0"),
            URLQueryItem(name: "p", value: "\(max(page, 1))"),
            URLQueryItem(name: "pagesize", value: "\(min(max(limit, 1), 30))"),
        ]
        guard let url = components.url else { throw ProviderRequestError.network }
        return try await getJSON(url, ua: Self.browserUA)
    }

    func commentAudioID(hash: String?) async throws -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        var components = URLComponents(string: "https://wwwapi.kugou.com/yy/index.php")!
        components.queryItems = [
            URLQueryItem(name: "r", value: "play/getdata"),
            URLQueryItem(name: "hash", value: hash.uppercased()),
            URLQueryItem(name: "appid", value: "1014"),
            URLQueryItem(name: "platid", value: "4"),
        ]
        guard let url = components.url else { return nil }
        let json = try await getJSON(url, ua: Self.browserUA)
        let value = Self.deepString(json, names: ["album_audio_id", "audio_id", "mixsongid", "songid", "id"])
        return value.isEmpty ? nil : value
    }

    func uploadPlayHistory(songID: String, playedAt: Date) async throws {
        guard Int64(songID).map({ $0 > 0 }) == true else { throw MusicProviderError.missingTrack }
        let identity = try libraryIdentity()
        _ = try await libraryRequest("/playhistory/v1/upload_songs", params: ["plat": "3"],
            data: ["userid": Int64(identity.uid) ?? 0, "token": identity.token,
                   "songs": [["mxid": songID, "op": 1, "ot": Int64(playedAt.timeIntervalSince1970), "pc": 1]]],
            requiresData: false)
    }

    func recentSongPlays(limit: Int = 500) async throws -> [HistoryEntry] {
        let identity = try libraryIdentity()
        let target = min(max(limit, 1), 500)
        var entries: [HistoryEntry] = []
        var seenSongs = Set<String>(), cursors = Set<String>()
        var cursor: String?
        for _ in 0..<20 {
            try Task.checkCancellation()
            var body: [String: Any] = ["userid": Int64(identity.uid) ?? 0, "token": identity.token,
                                      "source_classify": "app", "to_subdivide_sr": 1]
            if let cursor { body["bp"] = cursor }
            let json = try await libraryRequest("/playhistory/v1/get_songs", data: body)
            guard let data = json["data"] as? [String: Any] else { throw ProviderRequestError.decoding("酷狗历史记录格式无法识别") }
            guard let rows = data["songs"] as? [[String: Any]] else { throw ProviderRequestError.unknown("酷狗历史记录格式无法识别") }
            for row in rows {
                guard var info = row["info"] as? [String: Any] else { continue }
                if info["mixsongid"] == nil { info["mixsongid"] = row["mxid"] }
                guard let song = Self.mapAccountSong(info),
                      let hash = song.kugouHash, seenSongs.insert(hash.lowercased()).inserted else { continue }
                let time = Self.double(row["ot"])
                guard time > 0 else { continue }
                entries.append(.init(song: song, playedAt: Date(timeIntervalSince1970: time > 10_000_000_000 ? time / 1000 : time)))
            }
            if entries.count >= target || Self.int(data["has_more"]) != 1 { break }
            let next = Self.string(data["bp"])
            guard !rows.isEmpty, !next.isEmpty, cursors.insert(next).inserted else { break }
            cursor = next
        }
        return Array(entries.sorted { $0.playedAt > $1.playedAt }.prefix(target))
    }

    func listeningRanking(week: Bool) async throws -> [ListeningEntry] {
        let identity = try libraryIdentity()
        let timestamp = Int(Date().timeIntervalSince1970)
        let message = try JSONSerialization.data(withJSONObject: ["clienttime": timestamp, "token": identity.token], options: [.sortedKeys])
        guard let encrypted = Self.rsaEncryptRaw(message, publicKeyBase64: rsaPublicKeyBase64) else { throw ProviderRequestError.network }
        let json = try await libraryRequest("/v2/get_list", baseURL: "https://listenservice.kugou.com",
            params: ["clienttime": String(timestamp), "plat": "0"],
            data: ["t_userid": identity.uid, "userid": identity.uid, "list_type": week ? 0 : 1,
                   "area_code": 1, "cover": 2, "p": encrypted.kgHexString.uppercased()])
        guard let data = json["data"] as? [String: Any] else { throw ProviderRequestError.decoding("酷狗听歌排行格式无法识别") }
        guard let rows = data["lists"] as? [[String: Any]] else { throw ProviderRequestError.unknown("酷狗听歌排行格式无法识别") }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let song = Self.mapAccountSong(row), let hash = song.kugouHash,
                  seen.insert(hash.lowercased()).inserted else { return nil }
            return ListeningEntry(song: song, count: max(0, Self.int(row["listen_count"])))
        }
    }

    func cloudLibrary() async throws -> CloudLibrary {
        let identity = try libraryIdentity()
        var songs: [ProviderSong] = [], seen = Set<String>()
        var used: Int64?, maximum: Int64?
        for page in 1...100 {
            try Task.checkCancellation()
            let decoded = try await cloudServiceRequest("/v1/get_list", payload: ["page": page, "pagesize": 100, "getkmr": 1],
                                                        uid: Int64(identity.uid) ?? 0, identity: identity)
            try Self.validateLibraryResponse(decoded)
            guard let data = decoded["data"] as? [String: Any] else { throw ProviderRequestError.decoding("酷狗云盘列表格式无法识别") }
            used = Int64(Self.string(data["used_size"]))
            maximum = Int64(Self.string(data["max_size"]))
            let rows: [[String: Any]]
            if let list = data["list"] as? [[String: Any]] { rows = list }
            else if Self.int(data["list_count"]) == 0 { rows = [] }
            else { throw ProviderRequestError.unknown("酷狗云盘列表格式无法识别") }
            let previousCount = songs.count
            for row in rows {
                guard let song = Self.mapCloudSong(row, ownerID: identity.uid),
                      let hash = song.kugouHash, seen.insert(hash.lowercased()).inserted else { continue }
                songs.append(song)
            }
            if rows.count < 100 || page * 100 >= Self.int(data["list_count"]) { break }
            guard songs.count > previousCount else { throw ProviderRequestError.unknown("酷狗云盘分页未继续，请重试") }
            if page == 100 { throw ProviderRequestError.unknown("云盘歌曲过多，暂无法完整载入") }
        }
        return CloudLibrary(songs: songs, usedBytes: used, maxBytes: maximum)
    }

    func userCloudURL(song: ProviderSong) async throws -> String {
        let identity = try libraryIdentity()
        guard let cloud = song.kugouCloud, cloud.ownerID == identity.uid, let hash = song.kugouHash else { throw MusicProviderError.missingTrack }
        let lower = hash.lowercased()
        let json = try await libraryRequest("/bsstrackercdngz/v2/query_musicclound_url", method: "GET", params: [
            "hash": lower, "ssa_flag": "is_fromtrack", "version": "20102", "ssl": "1", "pid": "20026",
            "album_audio_id": song.kugouAlbumAudioId ?? "0", "audio_id": cloud.audioID,
            "kv_id": "2", "key": "musicclound\(lower)20026ebd1ac3134c880bda6a2194537843caa0162e2e7".kgMD5Hex,
            "bucket": "musicclound", "name": cloud.name, "with_res_tag": "0"])
        guard let data = json["data"] as? [String: Any] else { throw ProviderRequestError.decoding("酷狗云盘播放地址格式无法识别") }
        let address = Self.string(data["url"] ?? data["backup_url"])
        guard let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw OfflineAudioError.unavailable }
        return address
    }

    /// mcloudservice 请求：AES-CBC 加密请求体，RSA 信封携带 AES 口令与账号凭证。

    func setFollowed(singerID: Int, follow: Bool) async throws {
        let identity = try libraryIdentity()
        guard singerID > 0, let tempKey = Self.randomLower(16),
              let envelope = Self.followEnvelope(["singerid": singerID, "token": identity.token], tempKey: tempKey) else {
            throw MusicProviderError.missingTrack
        }
        let clientTime = Int(Date().timeIntervalSince1970)
        let portrait = try JSONSerialization.data(withJSONObject: ["clienttime": clientTime, "key": envelope.key], options: [.sortedKeys])
        guard let rsa = Self.rsaEncryptPKCS1(portrait, publicKeyBase64: rsaPublicKeyBase64) else { throw ProviderRequestError.network }
        _ = try await libraryRequest("/followservice/v3/\(follow ? "follow_singer" : "unfollow_singer")",
            params: ["clienttime": String(clientTime)],
            data: ["plat": 0, "userid": Int(identity.uid) ?? 0, "singerid": singerID, "source": 7,
                   "p": rsa.kgHexString, "params": envelope.params], requiresData: false)
    }
}
