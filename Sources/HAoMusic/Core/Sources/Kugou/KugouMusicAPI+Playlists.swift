// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗歌单（我的歌单、歌单内歌曲、收藏来源、歌单增删改、建歌单、退订）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func userPlaylists() async throws -> [ProviderPlaylist] {
        let auth = KugouMusicAuth.shared
        guard auth.isLoggedIn else { return [] }
        let dataBody: [String: Any] = [
            "total_ver": 979,
            "type": 2,
            "page": 1,
            "pagesize": 200,
            "userid": Int(auth.userId) ?? 0,
            "token": auth.token,
        ]
        let response = try await gatewayRequest(
            "/v7/get_all_list",
            method: "POST",
            params: [
                "total_ver": "979",
                "type": "2",
                "page": "1",
                "pagesize": "200",
                "userid": auth.userId,
                "token": auth.token,
            ],
            data: dataBody,
            headers: ["x-router": "cloudlist.service.kugou.com"]
        )
        let json = response.json
        let code = Self.deepInt(json, names: ["error_code", "errcode", "code"])
        let status = Self.deepInt(json, names: ["status"])
        guard code == 0 || code == 200, status != 0 else { throw ProviderRequestError.unknown("酷狗歌单读取失败，请检查登录凭证后重试") }
        let raw = Self.deepArrays(json, names: ["lists", "list", "info", "data", "listinfo", "collection_list", "playlist"])
        var seen = Set<Int>()
        return raw.compactMap { item in
            guard let playlist = Self.mapPlaylist(item, accountUserID: auth.userId), !seen.contains(playlist.id) else { return nil }
            seen.insert(playlist.id)
            return playlist
        }
    }

    /// 歌单写接口的通用成功判定（公开歌单读取也复用）。

    static func validatePlaylistMutation(_ json: [String: Any]) throws {
        let code = int(json["error_code"] ?? json["errcode"] ?? json["code"])
        guard int(json["status"]) == 1, code == 0 || code == 200 else {
            let message = string(json["error_msg"] ?? json["err_msg"] ?? json["msg"] ?? json["message"])
            throw ProviderRequestError.unknown(message.isEmpty ? "酷狗歌单操作失败（\(code)）" : message)
        }
    }

    // MARK: - 歌单请求身份

    func playlistSongs(playlist: ProviderPlaylist) async throws -> [ProviderSong] {
        if playlist.ownerID == playlistIdentity.userId {
            if playlist.isSubscribed == true {
                guard let id = Self.collectionTrackID(playlist) else {
                    throw ProviderRequestError.unknown("酷狗收藏歌单缺少原歌单编号，请刷新歌单列表")
                }
                return try await publicPlaylistSongs(globalID: id)
            }
            return try await playlistSongs(listID: playlist.id, cloud: true)
        }
        if let source = try? await collectionSource(playlist), let id = Self.collectionTrackID(source) {
            return try await publicPlaylistSongs(globalID: id)
        }
        return try await playlistSongs(listID: playlist.id)
    }

    static func collectionTrackID(_ playlist: ProviderPlaylist) -> String? {
        if let id = playlist.kugouCreateGID, id.hasPrefix("collection_") { return id }
        // 账号收藏的 global ID 指向空引用本身，不是原作者的歌；
        // 只有无 owner 的公开记录才能直接用它。
        if playlist.ownerID == nil, let id = playlist.kugouGlobalCollectionID, id.hasPrefix("collection_") { return id }
        return nil
    }

    func publicPlaylistSongs(globalID: String) async throws -> [ProviderSong] {
        let pageSize = 200
        let maxSongs = 10_000
        var rows: [[String: Any]] = []
        while rows.count < maxSongs {
            let response = try await upstreamRequest("/pubsongs/v2/get_other_list_file_nofilt", params: [
                "global_collection_id": globalID, "begin_idx": String(rows.count),
                "pagesize": String(pageSize), "area_code": "1", "plat": "1", "type": "1",
                "mode": "1", "personal_switch": "1", "extend_fields": "abtags,hot_cmt,popularization"
            ])
            try Self.validatePlaylistMutation(response.json)
            guard let data = response.json["data"] as? [String: Any],
                  let page = data["songs"] as? [[String: Any]] else {
                throw ProviderRequestError.decoding("酷狗公开歌单歌曲格式异常")
            }
            let total = Self.int(data["count"])
            if page.isEmpty {
                guard total <= rows.count else { throw ProviderRequestError.decoding("酷狗歌单歌曲未完整返回，请重试") }
                break
            }
            rows.append(contentsOf: page)
            if total > 0 ? rows.count >= total : page.count < pageSize { break }
        }
        return rows.prefix(maxSongs).compactMap(Self.mapCloudPlaylistTrack)
    }

    func playlistSongs(listID: Int, cloud: Bool = false) async throws -> [ProviderSong] {
        if !cloud, listID >= 1000,
           let songs = try? await officialWebPlaylistSongs(listID: listID),
           !songs.isEmpty {
            return songs
        }
        return try await cloudPlaylistRows(listID: listID).compactMap(Self.mapCloudPlaylistTrack)
    }

    /// 账号歌单原始行，按位置排好序。行里带歌单内 `fileid`，
    /// 删歌那条腿要用；本文件只读歌。

    func cloudPlaylistRows(listID: Int) async throws -> [[String: Any]] {
        let auth = playlistIdentity
        guard !auth.userId.isEmpty, !auth.token.isEmpty else { return [] }
        let pid = "\(listID)"
        var all: [[String: Any]] = []
        var page = 1
        let pageSize = 200
        let maxSongs = 10_000
        repeat {
            let body: [String: Any] = [
                "listid": pid,
                "page": page,
                "pagesize": pageSize,
                "area_code": 1,
                "show_relate_goods": 0,
                "allplatform": 1,
                "show_cover": 1,
                "type": 0,
                "userid": Int(auth.userId) ?? 0,
                "token": auth.token,
            ]
            let json = try await cloudlistRequest("/v4/get_list_all_file", params: ["listid": pid, "page": "\(page)", "pagesize": "200"], data: body)
            try Self.validatePlaylistMutation(json)
            let pageTracks = Self.deepArrays(json, names: ["songs", "songlist", "list", "info", "files", "data"])
            all.append(contentsOf: pageTracks)
            if all.count >= maxSongs { break }
            if pageTracks.count < pageSize { break }
            page += 1
        } while page <= maxSongs / pageSize
        if all.count > maxSongs {
            all = Array(all.prefix(maxSongs))
        }
        return all
            .sorted { (Self.int($0["fsort"] ?? $0["sort"] ?? $0["position"]) ) < (Self.int($1["fsort"] ?? $1["sort"] ?? $1["position"])) }
    }

    /// 收藏歌单没有创建者信息时，从官网歌单页解析 canonical global ID，
    /// 再问公开接口拿创建者编号。

    func collectionSource(_ playlist: ProviderPlaylist) async throws -> ProviderPlaylist {
        if !(playlist.kugouCreateUserID ?? "").isEmpty, !(playlist.kugouCreateListID ?? "").isEmpty { return playlist }
        var globalID = playlist.kugouGlobalCollectionID ?? ""
        // 官网歌单链接里是编码后的分享 ID（gcid_*），收藏接口只认
        // specialInfo 里的 canonical ID。
        if globalID.isEmpty || globalID.hasPrefix("gcid_") {
            let html = try await getString(URL(string: "https://www.kugou.com/yy/special/single/\(playlist.id).html")!, ua: Self.browserUA)
            let info = Self.javascriptJSON(named: "specialInfo", in: html, opening: "{", closing: "}") as? [String: Any]
            globalID = Self.string(info?["global_collection_id"])
        }
        guard !globalID.isEmpty, !globalID.hasPrefix("gcid_") else { throw ProviderRequestError.unknown("未能获取酷狗歌单收藏信息，请刷新后重试") }
        let auth = KugouMusicAuth.shared
        let response = try await upstreamRequest("/v3/get_list_info", method: "POST",
            data: ["data": [["global_collection_id": globalID]], "userid": Int(auth.userId) ?? 0, "token": auth.token],
            headers: ["x-router": "pubsongs.kugou.com"])
        try Self.validatePlaylistMutation(response.json)
        let rows = Self.deepArrays(response.json, names: ["info", "list", "data"])
        guard let raw = rows.first(where: { Self.string($0["global_collection_id"]) == globalID }) ?? rows.first else {
            throw ProviderRequestError.unknown("酷狗歌单收藏信息为空")
        }
        var result = playlist
        result.kugouGlobalCollectionID = globalID
        result.kugouCreateUserID = Self.string(raw["list_create_userid"] ?? raw["create_userid"] ?? raw["userid"])
        result.kugouCreateListID = Self.string(raw["list_create_listid"] ?? raw["create_listid"] ?? raw["listid"])
        result.kugouCreateGID = Self.string(raw["list_create_gid"] ?? raw["create_gid"])
        guard !(result.kugouCreateUserID ?? "").isEmpty, !(result.kugouCreateListID ?? "").isEmpty else {
            throw ProviderRequestError.unknown("酷狗未返回歌单创建者信息")
        }
        return result
    }

    // MARK: - 歌单写操作（喜欢 / 取消喜欢）

    /// 歌单里加歌。写操作与设备注册必须用 token 签发方 3116 的身份。

    func addSongs(listID: Int, songs: [ProviderSong]) async throws {
        try await preparePlaylistDevice()
        guard !songs.isEmpty else { return }
        let auth = playlistIdentity
        let resources = try songs.map(Self.playlistSongResource)
        let json = try await cloudlistRequest("/v6/add_song",
            params: ["last_time": "\(Int(Date().timeIntervalSince1970))", "last_area": "gztx"],
            data: ["userid": Int(auth.userId) ?? 0, "token": auth.token, "listid": listID,
                   "list_ver": 0, "type": 0, "slow_upload": 1, "scene": "false;null", "data": resources])
        try Self.validatePlaylistMutation(json)
    }

    /// 歌单里删歌：先按 hash/专辑音频 id 找到歌单内 `fileid` 再删。
    /// 找不到的歌按“已不在列表”跳过不删：删歌是幂等的，重复删同一首歌
    /// 不应报错；全部都不在列表时直接返回，不发删歌请求。

    func deleteSongs(listID: Int, songs: [ProviderSong]) async throws {
        try await preparePlaylistDevice()
        guard !songs.isEmpty else { return }
        let fileIDs = Self.playlistFileIDs(rows: try await cloudPlaylistRows(listID: listID), songs: songs)
        guard !fileIDs.isEmpty else { return }
        let auth = playlistIdentity
        let json = try await cloudlistRequest("/v4/delete_songs", params: [:],
            data: ["listid": listID, "userid": Int(auth.userId) ?? 0, "token": auth.token, "type": 0, "list_ver": 0,
                   "data": fileIDs.map { ["fileid": $0] }])
        try Self.validatePlaylistMutation(json)
    }

    static func playlistSongResource(_ song: ProviderSong) throws -> [String: Any] {
        guard song.source == .kugou else { throw MusicProviderError.missingTrack }
        let hash = song.kugouHash ?? ""
        // hash 为空但有 album_audio_id 的歌仍可加：用 album_audio_id 定位。
        guard !hash.isEmpty || !(song.kugouAlbumAudioId ?? "").isEmpty else {
            throw MusicProviderError.missingTrack
        }
        return ["number": 1, "name": song.artists.isEmpty ? song.name : "\(song.artists) - \(song.name)",
                "hash": hash, "size": 0, "sort": 0, "timelen": 0, "bitrate": 0,
                "album_id": Int(song.kugouAlbumId ?? "") ?? 0,
                "mixsongid": Int(song.kugouAlbumAudioId ?? "") ?? 0]
    }

    /// 把要删的歌对应到歌单内 `fileid`（删歌接口只认这个编号）。
    /// 行里按 mixsongid/album_audio_id 再按 hash 全量比对；比对不上
    /// 的歌直接跳过（已不在列表），不抛错。

    static func playlistFileIDs(rows: [[String: Any]], songs: [ProviderSong]) -> [Int] {
        songs.compactMap { song in
            let hash = (song.kugouHash ?? "").lowercased()
            let mixIDs = Set([song.kugouMixSongID, song.kugouAlbumAudioId].compactMap { $0 }.filter { !$0.isEmpty && $0 != "0" })
            let row = rows.first { row in
                let rowMix = [row["mixsongid"], row["album_audio_id"], row["MixSongID"]].map(string).filter { !$0.isEmpty && $0 != "0" }
                if rowMix.contains(where: mixIDs.contains) { return true }
                let rowHash = string(row["hash"] ?? row["FileHash"] ?? row["Hash"]).lowercased()
                return !hash.isEmpty && rowHash == hash
            }
            let fileID = int(row?["fileid"] ?? row?["file_id"] ?? row?["FileId"])
            return fileID > 0 ? fileID : nil
        }
    }

    static func createdPlaylistID(_ json: [String: Any]) throws -> Int {
        try validatePlaylistMutation(json)
        let data = json["data"] as? [String: Any] ?? json
        let info = data["info"] as? [String: Any] ?? (data["info"] as? [[String: Any]])?.first ?? data
        let id = int(info["listid"] ?? info["id"])
        guard id > 0 else { throw ProviderRequestError.unknown("酷狗未返回新歌单编号，请刷新歌单列表") }
        return id
    }

    func createPlaylist(name: String, isPrivate: Bool, source: ProviderPlaylist? = nil) async throws -> ProviderPlaylist {
        try await preparePlaylistDevice()
        let auth = playlistIdentity
        var body: [String: Any] = [
            "userid": Int(auth.userId) ?? 0, "token": auth.token, "total_ver": 0,
            "name": name, "type": source == nil ? 0 : 1, "source": 1,
            "is_pri": isPrivate ? 1 : 0, "from_shupinmv": 0,
            "list_create_userid": source?.kugouCreateUserID ?? auth.userId,
            "list_create_listid": source?.kugouCreateListID ?? "0",
            "list_create_gid": source?.kugouCreateGID ?? ""
        ]
        if source != nil { body["is_pri"] = 0 }
        let json = try await cloudlistRequest("/v5/add_list",
            params: ["last_time": "\(Int(Date().timeIntervalSince1970))", "last_area": "gztx"], data: body)
        try Self.validatePlaylistMutation(json)
        let id = try Self.createdPlaylistID(json)
        var item = ProviderPlaylist(id: id, name: name, coverURL: source?.coverURL, trackCount: source?.trackCount ?? 0, source: .kugou)
        item.ownerID = auth.userId
        item.isOwned = source == nil
        item.isSubscribed = source != nil
        item.kugouGlobalCollectionID = source?.kugouGlobalCollectionID
        item.kugouCreateUserID = source?.kugouCreateUserID ?? auth.userId
        item.kugouCreateListID = source?.kugouCreateListID ?? String(id)
        item.kugouCreateGID = source?.kugouCreateGID
        return item
    }

    func unsubscribePlaylist(listID: Int) async throws {
        try await preparePlaylistDevice()
        let auth = playlistIdentity
        guard let password = Self.randomLower(6) else { throw ProviderRequestError.network }
        let data = try JSONSerialization.data(withJSONObject: ["listid": listID, "total_ver": 0, "type": 1])
        let credentials = try JSONSerialization.data(withJSONObject: ["aes": password, "uid": Int(auth.userId) ?? 0, "token": auth.token])
        let key = rsaPublicKeyBase64
        guard let encrypted = Self.aesCBCEncrypt(data, password: password),
              let rsa = Self.rsaEncryptPKCS1(credentials, publicKeyBase64: key) else { throw ProviderRequestError.network }
        let timestamp = "\(Int(Date().timeIntervalSince1970))"
        let response = try await playlistRequest("/v2/delete_list",
            params: ["clienttime": timestamp, "key": "\(appid)\(androidSignKey)\(clientver)\(timestamp)".kgMD5Hex, "last_area": "gztx", "last_time": timestamp, "p": rsa.kgHexString.uppercased()],
            // The endpoint accepts a base64 ciphertext body, not a JSON string.
            dataRaw: Data(encrypted.base64EncodedString().utf8),
            headers: ["x-router": "cloudlist.service.kugou.com", "Content-Type": "application/json"])
        let json = (Self.aesCBCDecrypt(response.rawData, password: password)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? response.json
        try Self.validatePlaylistMutation(json)
    }

    // MARK: - 歌手歌曲 / 专辑歌曲
}
