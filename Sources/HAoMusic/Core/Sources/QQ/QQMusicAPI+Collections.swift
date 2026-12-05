// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 收藏与歌单读取（我喜欢、云盘歌单、歌单列表、歌单内歌曲、艺人/专辑歌曲）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    func favoriteSongs(limit: Int = 0) async throws -> [ProviderSong] {
        let qqAuth = currentAuth
        let pageSize = 300
        let targetLimit = limit > 0 ? limit : Int.max
        guard qqAuth.isLoggedIn else {
            return []
        }
        if let credential = try await libraryCredential(), !credential.encryptedID.isEmpty {
            return try await ownedSongs(tid: 0, dirID: 201, limit: targetLimit, credential: credential)
        }
        let cookieCandidates = [qqAuth.playlistCookieHeader, qqAuth.cookieHeader]
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { result, value in
                if !result.contains(value) { result.append(value) }
            }
        let identityCandidates = qqAuth.playlistIdentityCandidates

        // 保留旧版已验证的主路径：201 接口返回真实 map 后，详情请求必须使用
        // loginUin=0 + 完整 Cookie。部分微信登录态换成 wxuin 或裁剪 Cookie 后会返回空。
        let legacyFavURL = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_musiclist_getmyfav.fcg?dirid=201&dirinfo=1&g_tk=\(qqAuth.gtk)&format=json&utf8=1"
        if let favJson = try? await get(legacyFavURL, referer: "https://y.qq.com/n/yqq/playlist", cookie: qqAuth.cookieHeader),
           let mapid = Self.likedMapID(favJson), mapid > 0 {
            let detailURL = "https://c.y.qq.com/qzone/fcgi-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(mapid)&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            if let detailJson = try? await get(detailURL, referer: "https://y.qq.com/", cookie: qqAuth.cookieHeader),
               let cdlist = detailJson["cdlist"] as? [[String: Any]],
               let rawSongs = cdlist.first?["songlist"] as? [[String: Any]] {
                let songs = rawSongs.prefix(targetLimit).compactMap { song(from: Self.unwrapQQSong($0)) }
                if !songs.isEmpty && (limit > 0 || rawSongs.count < pageSize) { return songs }
            } else {
            }
        } else {
        }

        // 官方“我的喜欢”详情接口。它不依赖普通歌单的 disstid，
        // 而是用 dirid=201 返回专属收藏夹内容。
        let officialPayload: [String: Any] = [
            "comm": [
                "ct": 24,
                "cv": 0,
                "uin": qqAuth.playlistUin,
                "g_tk": qqAuth.gtk,
                "platform": "yqq",
            ],
            "req_1": [
                "module": "music.srfDissInfo.DissInfo",
                "method": "CgiGetDiss",
                "param": [
                    "new_format": 1,
                    "disstid": 201,
                    "dirid": 201,
                    "song_begin": 0,
                    "song_num": pageSize,
                    "enc_host_uin": qqAuth.playlistUin,
                    "onlysonglist": 0,
                    "userinfo": 1,
                ],
            ],
        ]
        for cookie in cookieCandidates {
            var allSongs: [ProviderSong] = []
            var seen = Set<String>()
            var begin = 0
            while allSongs.count < targetLimit {
                var pagePayload = officialPayload
                if var req = pagePayload["req_1"] as? [String: Any],
                   var param = req["param"] as? [String: Any] {
                    param["song_begin"] = begin
                    req["param"] = param
                    pagePayload["req_1"] = req
                }
                guard let json = try? await musicu(pagePayload, cookie: cookie, timeout: 20) else { break }
                let rawPage = Self.favoriteSongArray(from: json)
                let pageSongs = rawPage.compactMap { song(from: Self.unwrapQQSong($0)) }
                let newSongs = pageSongs.filter { seen.insert($0.identityKey).inserted }
                allSongs.append(contentsOf: newSongs)
                if rawPage.count < pageSize || newSongs.isEmpty { break }
                begin += rawPage.count
            }
            if !allSongs.isEmpty {
                return limit > 0 ? Array(allSongs.prefix(limit)) : allSongs
            }
        }

        // 201 收藏夹接口在不同登录态下有两种返回形式：
        // 有的直接返回 songlist，有的只返回 map/歌单 ID。必须先消费直接返回的歌曲，
        // 否则微信登录时会因为拿不到普通歌单 ID 而显示空列表。
        for identity in identityCandidates {
            let favURL = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_musiclist_getmyfav.fcg?dirid=201&dirinfo=1&uin=\(identity)&loginUin=\(identity)&hostUin=0&g_tk=\(qqAuth.gtk)&format=json&utf8=1"
            for cookie in cookieCandidates {
                guard let favJson = try? await get(favURL, referer: "https://y.qq.com/n/ryqq_v2/profile/create", cookie: cookie) else { continue }
                let songs = Self.favoriteSongArray(from: favJson)
                    .prefix(targetLimit)
                    .compactMap { song(from: ($0["track_info"] as? [String: Any]) ?? $0) }
                if !songs.isEmpty { return songs }
            }
        }

        guard let mapid = await likedPlaylistID(qqAuth: qqAuth, cookies: cookieCandidates), mapid > 0 else {
            return []
        }
        let fallbackLimit = limit > 0 ? limit : pageSize
        for cookie in cookieCandidates {
            let songs = try await playlistSongs(listID: mapid, preferredCookie: cookie, limit: fallbackLimit)
            if !songs.isEmpty { return songs }
        }
        let songs = try await playlistSongs(listID: mapid, preferredCookie: nil, limit: fallbackLimit)
        return songs
    }

    /// 解析「我的喜欢」的真实歌单 ID。该歌单通常不会出现在 profile/create 的创建歌单列表中，
    /// 需要通过 dirid=201 专用接口或 GetUserPlaylist order=3 单独获取。

    func likedPlaylistID(qqAuth: QQMusicAuth, cookies: [String]) async -> Int? {
        let favURL = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_musiclist_getmyfav.fcg?dirid=201&dirinfo=1&g_tk=\(qqAuth.gtk)&format=json&utf8=1"
        for cookie in cookies {
            guard let favJson = try? await get(favURL, referer: "https://y.qq.com/n/yqq/playlist", cookie: cookie) else { continue }
            if let id = Self.likedMapID(favJson), id > 0 { return id }

            let data = favJson["data"] as? [String: Any] ?? favJson
            if let first = (data["cdlist"] as? [[String: Any]])?.first {
                let id = Self.integerValue(first["dissid"] ?? first["diss_id"])
                if id > 0 { return id }
            }
        }

        let identities = qqAuth.playlistIdentityCandidates
        for identity in identities {
            let numericUin = Int(identity) ?? 0
            let payload: [String: Any] = [
                "comm": [
                    "ct": 24,
                    "cv": 0,
                    "uin": numericUin,
                    "g_tk": qqAuth.gtk,
                    "platform": "yqq",
                ],
                "req_1": [
                    "module": "music.musichallSong.PlayListDataServer",
                    "method": "GetUserPlaylist",
                    "param": [
                        "uin": numericUin,
                        "sin": 0,
                        "size": 100,
                        "order": 3,
                    ],
                ],
            ]
            for cookie in cookies {
                guard let json = try? await musicu(payload, cookie: cookie, timeout: 15) else { continue }
                for item in Self.playlistArray(from: json) {
                    let id = Self.integerValue(item["dissid"] ?? item["diss_id"] ?? item["tid"])
                    if id > 0 { return id }
                }
            }
        }
        return nil
    }

    /// fcg_musiclist_getmyfav 的 map 可能是标量、嵌套在 data 中，或是 {"201": 真实歌单 ID}。

    static func likedMapID(_ json: [String: Any]) -> Int? {
        let data = json["data"] as? [String: Any] ?? [:]
        for value in [json["map"], json["mapid"], json["id"], data["map"], data["mapid"], data["id"]] {
            if let dict = value as? [String: Any] {
                let preferredID = integerValue(dict["201"])
                if preferredID > 0 { return preferredID }
                if let id = dict.values.lazy.map({ integerValue($0) }).first(where: { $0 > 0 }) { return id }
            } else {
                let id = integerValue(value)
                if id > 0 { return id }
            }
        }
        return nil
    }

    /// 递归提取 fcg_musiclist_getmyfav 可能返回的 songlist/songList 数组。

    static func favoriteSongArray(from json: [String: Any]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        func walk(_ value: Any) {
            guard result.isEmpty else { return }
            if let dict = value as? [String: Any] {
                for key in ["songlist", "songList", "song_list", "tracks", "tracklist"] {
                    if let list = dict[key] as? [[String: Any]], !list.isEmpty {
                        result = list
                        return
                    }
                }
                for child in dict.values { walk(child) }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(json)
        return result
    }

    /// 收藏接口的曲目有时会包在 songInfo/data/track_info 内，统一解包到歌曲字段层。

    static func unwrapQQSong(_ item: [String: Any]) -> [String: Any] {
        if item["songmid"] != nil || item["mid"] != nil || item["songname"] != nil {
            return item
        }
        for key in ["songInfo", "songinfo", "track_info", "trackInfo", "data", "song"] {
            if let nested = item[key] as? [String: Any] {
                let unwrapped = unwrapQQSong(nested)
                if unwrapped["songmid"] != nil || unwrapped["mid"] != nil || unwrapped["songname"] != nil {
                    return unwrapped
                }
            }
        }
        return item
    }

    // MARK: - 红心收藏

    func ownedSongs(tid: Int, dirID: Int, limit: Int, credential: QQMusicCollectionCredential) async throws -> [ProviderSong] {
        var result: [ProviderSong] = []
        var seen = Set<String>()
        var offset = 0
        while result.count < limit {
            let data = try await collectionOperation("music.srfDissInfo.DissInfo", "CgiGetDiss",
                ["disstid": tid, "dirid": dirID, "tag": true, "song_begin": offset, "song_num": min(limit - result.count, 100),
                 "userinfo": true, "orderlist": true, "enc_host_uin": credential.encryptedID], credential: credential)
            guard let rows = data["songlist"] as? [[String: Any]] else {
                throw ProviderRequestError.decoding("QQ Music owned playlist songs")
            }
            let page = rows.compactMap { song(from: Self.unwrapQQSong($0)) }.filter { seen.insert($0.identityKey).inserted }
            result.append(contentsOf: page)
            offset += rows.count
            guard Self.integerValue(data["hasmore"]) == 1 else { break }
            guard !page.isEmpty else { throw ProviderRequestError.decoding("QQ Music repeated owned playlist page") }
        }
        return Array(result.prefix(limit))
    }

    /// like() 的详情核对逻辑单抽出来：只有 mid、没有 songid 的歌
    /// （song.id == 0），加歌单前先查详情取 remoteID 再写，与点喜欢
    /// 走同一条核对。

    func remoteSongID(songmid: String) async throws -> Int {
        let credential = try collectionCredential()
        let detail = try await collectionOperation("music.pf_song_detail_svr", "get_song_detail_yqq",
            ["song_type": 0, "song_mid": songmid], credential: credential)
        guard let track = detail["track_info"] as? [String: Any], track["mid"] as? String == songmid,
              let remoteID = Int(Self.text(track["id"])), remoteID > 0 else {
            throw ProviderRequestError.unknown("QQ 音乐无法确认歌曲编号，请重新打开歌曲")
        }
        return remoteID
    }

    func like(songID: Int, songmid: String, liked: Bool) async throws {
        let credential = try collectionWriteCredential()
        let detail = try await collectionOperation("music.pf_song_detail_svr", "get_song_detail_yqq",
            ["song_type": 0, "song_mid": songmid], credential: credential)
        guard let track = detail["track_info"] as? [String: Any], track["mid"] as? String == songmid,
              let remoteID = Int(Self.text(track["id"])), remoteID > 0, songID <= 0 || songID == remoteID else {
            throw ProviderRequestError.unknown("QQ 音乐无法确认歌曲编号，请重新打开歌曲")
        }

        func state() async throws -> Bool {
            try await fanStatus("Song", "IsSongFanByMid", id: songmid, fields: ["v_songMid": [songmid]], credential: credential)
        }
        try await mutateCollection(liked, state: state) {
            let data = try await collectionOperation("music.musicasset.PlaylistDetailWrite", liked ? "AddSonglist" : "DelSonglist",
                ["dirId": 201, "v_songInfo": [["songId": remoteID, "songType": 0]]], credential: credential)
            try checkCollectionResult(data, key: "retCode")
            guard let result = data["result"] as? [String: Any], let dir = result["dirId"] as? Int,
                  let tid = Int(Self.text(result["tid"])), (dir == 201 && tid > 0) || (dir == 0 && tid == 0) else {
                throw ProviderRequestError.decoding("QQ Music favorite directory")
            }
        }
    }

    // MARK: - 播放 / 歌词

    /// 一档音质的 vkey 结果。`verified` 表示 CDN 探测确认可播，只有确认过的地址才会缓存。

    func cloudEntries() async throws -> [CloudEntry] {
        let credential = try collectionCredential()
        var result: [CloudEntry] = []
        var seen = Set<String>()
        for page in 1...10 {
            let data = try await collectionOperation("music.WeiyunMusic.WeiyunMusicRead", "GetMatchAudio",
                ["uin": credential.id, "file_id": "", "page_no": page, "page_size": 2000], credential: credential)
            let rows = data["info_list"] as? [[String: Any]] ?? []
            let previous = result.count
            for (index, row) in rows.enumerated() {
                let id = Self.text(row["file_id"])
                let fileID = id.isEmpty ? "\(page):\(index)" : id
                guard seen.insert(fileID).inserted else { continue }
                var name = Self.text(row["filename"])
                if let bytes = Data(base64Encoded: name), let decoded = String(data: bytes, encoding: .utf8),
                   !decoded.isEmpty, decoded.rangeOfCharacter(from: .controlCharacters) == nil { name = decoded }
                let track = (row["song_info"] as? [String: Any]).flatMap { song(from: $0) }
                let playable = Self.integerValue(row["matched"]) != 2 && track?.qqMid?.isEmpty == false
                result.append(.init(fileID: fileID, fileName: name.isEmpty ? track?.name ?? "" : name, song: playable ? track : nil))
            }
            if Self.integerValue(data["has_more"]) != 1 || result.count == previous { break }
        }
        return result
    }

    /// 用户歌单（创建 + 收藏合并）。
    /// 微信网页登录可能没有 QQ uin，优先使用带微信 Cookie 的官方 GetUserPlaylist 接口，
    /// 同时保留旧版 fcg 接口作为 QQ 登录和部分旧账号的快速通道。

    func userPlaylists(uin: String) async throws -> [ProviderPlaylist] {
        let qqAuth = currentAuth
        guard qqAuth.isLoggedIn else { return [] }

        let requestUin = qqAuth.playlistUin
        let cookieCandidates = [qqAuth.playlistCookieHeader, qqAuth.cookieHeader]
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { result, value in
                if !result.contains(value) { result.append(value) }
            }
        let legacyUins = (qqAuth.playlistIdentityCandidates + [requestUin, uin])
            .filter { !$0.isEmpty && $0 != "0" }
            .reduce(into: [String]()) { result, value in
                if !result.contains(value) { result.append(value) }
            }

        var playlists: [ProviderPlaylist] = []
        var seen = Set<Int>()

        func append(_ item: [String: Any], owned: Bool) {
            guard var playlist = Self.playlist(fromQQDiss: item), !seen.contains(playlist.id) else { return }
            let text = playlist.name + " " + (item["hostname"] as? String ?? "")
            if text.lowercased().contains("qzone") || text.contains("空间") || text.contains("背景音乐") { return }
            seen.insert(playlist.id)
            playlist.isOwned = owned
            if owned { playlist.ownerID = qqAuth.uin }
            playlist.isSubscribed = !owned
            playlists.append(playlist)
        }

        var createdLoaded = false
        var collectedLoaded = false
        let credential = try await libraryCredential()
        let usesModernLibrary = credential?.encryptedID.isEmpty == false
        if let credential, usesModernLibrary {
            try await ownedPlaylistRows(credential: credential).forEach { append($0, owned: true) }
            var offset = 0
            for _ in 0..<100 {
                let data = try await collectionOperation("music.musicasset.PlaylistFavRead", "CgiGetPlaylistFavInfo",
                    ["uin": credential.encryptedID, "offset": offset, "size": 100], credential: credential)
                guard let rows = data["v_list"] as? [[String: Any]] else {
                    throw ProviderRequestError.decoding("QQ Music favorite playlists")
                }
                let previous = playlists.count
                rows.forEach { append($0, owned: false) }
                offset += rows.count
                if Self.integerValue(data["hasmore"]) != 1 { break }
                if playlists.count == previous { throw ProviderRequestError.decoding("QQ Music repeated favorite playlists page") }
            }
            createdLoaded = true
            collectedLoaded = true
        } else if let credential, let rows = try? await ownedPlaylistRows(credential: credential) {
            rows.forEach { append($0, owned: true) }
            createdLoaded = true
        }
        try Task.checkCancellation()

        // QQ/微信登录都尝试旧接口；部分微信态账号必须显式带 wxuin 才会返回歌单。
        for legacyUin in legacyUins where !createdLoaded {
            let createdURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin=\(legacyUin)&sin=0&size=200&g_tk=\(qqAuth.gtk)&loginUin=\(legacyUin)&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            for cookie in cookieCandidates {
                guard let created = try? await get(createdURL, referer: "https://y.qq.com/portal/profile.html", cookie: cookie) else { continue }
                let data = created["data"] as? [String: Any] ?? created
                let disslist = (data["disslist"] as? [[String: Any]]) ?? (created["disslist"] as? [[String: Any]]) ?? []
                if !disslist.isEmpty {
                    createdLoaded = true
                    disslist.forEach { append($0, owned: true) }
                    break
                }
            }
            if createdLoaded { break }
        }

        for legacyUin in legacyUins where !collectedLoaded {
            let collectURL = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=\(legacyUin)&reqtype=3&sin=0&ein=80&g_tk=\(qqAuth.gtk)"
            for cookie in cookieCandidates {
                guard let collected = try? await get(collectURL, referer: "https://y.qq.com/portal/profile.html", cookie: cookie) else { continue }
                let data = collected["data"] as? [String: Any] ?? collected
                let cdlist = (data["cdlist"] as? [[String: Any]]) ?? (collected["cdlist"] as? [[String: Any]]) ?? []
                if !cdlist.isEmpty {
                    collectedLoaded = true
                    cdlist.forEach { append($0, owned: false) }
                    break
                }
            }
            if collectedLoaded { break }
        }

        // 官方 App 接口按多个身份候选依次尝试，兼容 QQ 登录和微信网页登录。
        // order：1=创建，2=收藏，3=我喜欢。空响应仍继续尝试下一个身份参数。
        let officialUins = (qqAuth.playlistIdentityCandidates + [requestUin, "0"]).reduce(into: [String]()) { result, value in
            if !result.contains(value) { result.append(value) }
        }
        for (order, loaded) in [(1, createdLoaded), (2, collectedLoaded), (3, usesModernLibrary)] {
            if loaded { continue }
            for officialUin in officialUins {
                let numericUin = Int(officialUin) ?? 0
                let payload: [String: Any] = [
                    "comm": [
                        "ct": 24,
                        "cv": 0,
                        "uin": numericUin,
                        "g_tk": qqAuth.gtk,
                        "platform": "yqq",
                    ],
                    "req_1": [
                        "module": "music.musichallSong.PlayListDataServer",
                        "method": "GetUserPlaylist",
                        "param": [
                            "uin": numericUin,
                            "sin": 0,
                            "size": 200,
                            "order": order,
                        ],
                    ],
                ]
                for cookie in cookieCandidates {
                    guard let json = try? await musicu(payload, cookie: cookie, timeout: 15) else { continue }
                    let list = Self.playlistArray(from: json)
                    if !list.isEmpty {
                        list.forEach { append($0, owned: order != 2) }
                        break
                    }
                }
                if !playlists.isEmpty && order != 3 { break }
            }
        }

        // The built-in favorites directory stays visible even when the API omits it.
        if !seen.contains(Self.qqLikedPlaylistID) {
            var liked = ProviderPlaylist(id: Self.qqLikedPlaylistID, name: "我的喜欢", coverURL: Self.qqLikedCoverURL, source: .qq)
            liked.isOwned = true
            liked.isSubscribed = false
            playlists.insert(liked, at: 0)
        }

        playlists.sort { lhs, rhs in
            let a = lhs.name.contains("我喜欢") || lhs.name.contains("我的喜欢") || lhs.name.contains("喜欢的音乐")
            let b = rhs.name.contains("我喜欢") || rhs.name.contains("我的喜欢") || rhs.name.contains("喜欢的音乐")
            if a != b { return a }
            return lhs.name < rhs.name
        }
        return playlists
    }

    /// QQ 歌单项解析，兼容旧 fcg 和 musicu GetUserPlaylist 的字段命名。

    static func playlist(fromQQDiss item: [String: Any]) -> ProviderPlaylist? {
        let rawName = text(item["dirName"] ?? item["diss_name"] ?? item["dissname"] ?? item["name"] ?? item["title"] ?? item["dissName"])
        let dirid = integerValue(item["dirid"] ?? item["dirId"])
        let dissid = integerValue(item["dissid"] ?? item["diss_id"] ?? item["dissId"])
        let tid = integerValue(item["tid"])

        let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if dirid == 201 || (dirid == 0 && ["我喜欢", "我的喜欢", "喜欢的音乐"].contains(trimmedName)) {
            return ProviderPlaylist(
                id: Self.qqLikedPlaylistID,
                name: "我的喜欢",
                coverURL: URL(string: "https://y.gtimg.cn/mediastyle/global/img/cover_like.png"),
                trackCount: integerValue(item["songNum"] ?? item["song_cnt"] ?? item["songnum"] ?? item["total_song_num"]),
                source: .qq
            )
        }

        // 目录项没有真实歌单 ID，不能展示成可打开但永远为空的歌单。
        if dissid == 0 && tid == 0 && dirid > 0 { return nil }
        let id = dissid > 0 ? dissid : (tid > 0 ? tid : (dirid > 0 ? dirid : integerValue(item["id"])))
        guard id > 0, !trimmedName.isEmpty else { return nil }

        let coverURL = [
            "diss_cover", "dir_pic_url", "logo", "albumPicUrl", "bigpicUrl", "picUrl", "picurl", "pic_url",
            "cover", "cover_url", "headurl", "imgurl",
        ].lazy.compactMap { normalizedQQImageURL(item[$0]) }.first
        let count = integerValue(item["songNum"] ?? item["song_cnt"] ?? item["songnum"] ?? item["total_song_num"] ?? item["song_count"])
        var playlist = ProviderPlaylist(id: id, name: trimmedName, coverURL: coverURL, trackCount: count, source: .qq)
        if dirid > 0 { playlist.qqDirectoryID = dirid }
        return playlist
    }

    static func integerValue(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? Double { return Int(value) }
        if let value = value as? String { return Int(value) ?? 0 }
        return 0
    }

    static func decodeJSONStringValue(_ value: String) -> String {
        let quoted = "\"\(value)\""
        guard let data = quoted.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? String else {
            return value
        }
        return decoded
    }

    static func initialData(from html: String) -> [String: Any]? {
        guard let marker = html.range(of: "window.__INITIAL_DATA__") ?? html.range(of: "__INITIAL_DATA__"),
              let start = html[marker.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < html.endIndex {
            let ch = html[index]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = inString
            } else if ch == "\"" {
                inString.toggle()
            } else if !inString {
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        let jsonText = String(html[start...index])
                        return try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any]
                    }
                }
            }
            index = html.index(after: index)
        }
        return nil
    }

    static func hotRecommendArray(from json: [String: Any]) -> [[String: Any]] {
        if let list = json["hotRecommend"] as? [[String: Any]], !list.isEmpty { return list }
        var result: [[String: Any]] = []
        func walk(_ value: Any) {
            guard result.isEmpty else { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if key == "hotRecommend", let list = child as? [[String: Any]], !list.isEmpty {
                        result = list
                        return
                    }
                    walk(child)
                }
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        return result
    }

    static func hotRecommendPlaylist(_ item: [String: Any]) -> ProviderPlaylist? {
        let id = integerValue(item["dissid"] ?? item["diss_id"] ?? item["tid"] ?? item["id"])
        let name = (item["dissname"] as? String) ?? (item["title"] as? String) ?? (item["name"] as? String) ?? ""
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id > 0, !trimmedName.isEmpty else { return nil }
        let cover = normalizedQQImageURL(item["imgurl"] ?? item["picurl"] ?? item["pic_url"] ?? item["cover"])
        let count = integerValue(item["listennum"] ?? item["songnum"] ?? item["song_cnt"] ?? item["listen_num"])
        return ProviderPlaylist(id: id, name: trimmedName, coverURL: cover, trackCount: count, source: .qq)
    }

    /// 兼容 GetUserPlaylist 在不同客户端版本中的嵌套位置。

    static func playlistArray(from json: [String: Any]) -> [[String: Any]] {
        let paths = [
            ["req_1", "data", "v_playlist"],
            ["req_1", "data", "playlist"],
            ["req_1", "data", "list"],
            ["req_1", "data", "data", "v_playlist"],
            ["req_1", "data", "body", "v_playlist"],
        ]
        for path in paths {
            var current: Any = json
            for key in path {
                guard let dict = current as? [String: Any], let next = dict[key] else {
                    current = NSNull()
                    break
                }
                current = next
            }
            if let list = current as? [[String: Any]], !list.isEmpty {
                return list
            }
        }

        var result: [[String: Any]] = []
        func walk(_ value: Any) {
            guard result.isEmpty else { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if key == "v_playlist", let list = child as? [[String: Any]], !list.isEmpty {
                        result = list
                        return
                    }
                    walk(child)
                }
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        return result
    }

    /// QQ 官网首页热门歌单。
    /// 官网首页会把这组数据放在 SSR 的 __INITIAL_DATA__.hotRecommend 中，
    /// 比旧的 RecommendPlaylist musicu 接口更接近官网实际展示内容。

    func hotPlaylists(limit: Int = 18) async throws -> [ProviderPlaylist] {
        guard let url = URL(string: "https://y.qq.com/") else {
            throw ProviderRequestError.unknown("QQ 音乐官网地址无效")
        }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 QQMusic/9.0.5", forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200, let html = String(data: data, encoding: .utf8) else {
            throw ProviderRequestError.network
        }

        if let initialData = Self.initialData(from: html) {
            var seen = Set<Int>()
            let playlists = Self.hotRecommendArray(from: initialData)
                .compactMap(Self.hotRecommendPlaylist)
                .filter { playlist in
                    guard !seen.contains(playlist.id) else { return false }
                    seen.insert(playlist.id)
                    return true
                }
                .prefix(max(1, limit))
            if !playlists.isEmpty {
                return await enrichHotPlaylistCovers(Array(playlists))
            }
        } else {
        }

        let pattern = #""imgurl"\s*:\s*"([^"]+)".*?"dissname"\s*:\s*"([^"]*)".*?"listennum"\s*:\s*([0-9]+).*?"dissid"\s*:\s*([0-9]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            throw ProviderRequestError.decoding("QQ 官网热门歌单解析器初始化失败")
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var playlists: [ProviderPlaylist] = []
        var seen = Set<Int>()
        for match in regex.matches(in: html, range: range) {
            guard match.numberOfRanges == 5,
                  let imageRange = Range(match.range(at: 1), in: html),
                  let nameRange = Range(match.range(at: 2), in: html),
                  let countRange = Range(match.range(at: 3), in: html),
                  let idRange = Range(match.range(at: 4), in: html),
                  let id = Int(html[idRange]),
                  !seen.contains(id) else { continue }
            let image = Self.decodeJSONStringValue(String(html[imageRange]))
            let name = Self.decodeJSONStringValue(String(html[nameRange]))
            let count = Int(html[countRange]) ?? 0
            guard !name.isEmpty else { continue }
            seen.insert(id)
            playlists.append(ProviderPlaylist(id: id, name: name, coverURL: Self.normalizedQQImageURL(image), trackCount: count, source: .qq))
            if playlists.count >= max(1, limit) { break }
        }
        if !playlists.isEmpty { return await enrichHotPlaylistCovers(playlists) }
        return try await recommendPlaylistsFallback(limit: limit)
    }

    /// 官网 SSR 为了懒加载通常只返回占位 data URI，使用歌单详情接口一次性补齐真实 logo。

    func enrichHotPlaylistCovers(_ playlists: [ProviderPlaylist]) async -> [ProviderPlaylist] {
        let ids = playlists.map(\.id).map(String.init).joined(separator: ",")
        guard !ids.isEmpty else { return playlists }
        let url = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(ids)&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
        guard let json = try? await get(url, referer: "https://y.qq.com/") else {
            return playlists
        }
        let cdlist = json["cdlist"] as? [[String: Any]] ?? []
        var covers: [Int: URL] = [:]
        for item in cdlist {
            let id = Self.integerValue(item["disstid"] ?? item["dissid"])
            if let cover = Self.normalizedQQImageURL(item["logo"]) ?? Self.normalizedQQImageURL(item["coveradurl"]) {
                covers[id] = cover
            }
        }
        let result = playlists.map { playlist -> ProviderPlaylist in
            var updated = playlist
            if let cover = covers[playlist.id] {
                updated.coverURL = cover
            }
            return updated
        }
        return result
    }

    /// QQ 推荐歌单 musicu 兜底接口

    func recommendPlaylistsFallback(limit: Int = 12) async throws -> [ProviderPlaylist] {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req_1": [
                "module": "music.srfDissInfo.RecommendPlaylist",
                "method": "GetRecommendPlaylist",
                "param": ["uin": 0, "lastDissid": 0, "songtype": 1, "scene": 0]
            ]
        ]
        let json = try await musicu(payload)
        let list = nestedArray(json, path: ["req_1", "data", "v_playlist"])
        var playlists: [ProviderPlaylist] = []
        for item in list {
            guard let id = item["tid"] as? Int ?? (item["id"] as? Int) else { continue }
            let name = item["title"] as? String ?? ""
            let pic = Self.normalizedQQImageURL(item["cover"]) ?? Self.normalizedQQImageURL(item["pic_url"])
            let songNum = item["songnum"] as? Int ?? 0
            playlists.append(ProviderPlaylist(id: id, name: name, coverURL: pic, trackCount: songNum, source: .qq))
        }
        return playlists
    }

    /// QQ 歌单内歌曲（主通道 fcg_ucc_getcdinfo_byids_cp，Mineradio 逆向；兜底 musicu GetPlaylistDetail）

    func playlistSongs(listID: Int, ownedDirectoryID: Int? = nil) async throws -> [ProviderSong] {
        if let ownedDirectoryID, (1..<200).contains(ownedDirectoryID),
           let credential = try await libraryCredential(), !credential.encryptedID.isEmpty {
            return try await ownedSongs(tid: listID, dirID: ownedDirectoryID, limit: .max, credential: credential)
        }
        return try await playlistSongsUnlimited(listID: listID)
    }

    func playlistSongs(listID: Int, preferredCookie: String?, limit: Int) async throws -> [ProviderSong] {
        if listID == Self.qqLikedPlaylistID {
            return try await favoriteSongs(limit: limit)
        }
        let qqAuth = currentAuth
        let cookie = preferredCookie ?? (qqAuth.isLoggedIn ? qqAuth.playlistCookieHeader : "")
        let loginUins = (qqAuth.isLoggedIn ? qqAuth.playlistIdentityCandidates : ["0"])
            .reduce(into: [String]()) { result, value in
                if !result.contains(value) { result.append(value) }
            }
        for loginUin in loginUins {
            let detailURL = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(listID)&loginUin=\(loginUin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            if let detailJson = try? await get(detailURL, referer: "https://y.qq.com/n/yqq/playlist", cookie: cookie),
               let cdlist = detailJson["cdlist"] as? [[String: Any]],
               let songlist = cdlist.first?["songlist"] as? [[String: Any]],
               !songlist.isEmpty {
                let songs = songlist.prefix(limit).compactMap { item -> ProviderSong? in
                    // 部分接口返回会把歌曲包在 track_info 里，先解包再走统一解析
                    let raw = (item["track_info"] as? [String: Any]) ?? item
                    return song(from: raw)
                }
                if !songs.isEmpty { return songs }
            }
        }
        // 兜底：musicu GetPlaylistDetail
        for loginUin in loginUins {
            let payload: [String: Any] = [
                "comm": ["ct": 24, "cv": 0, "uin": Int(loginUin) ?? 0, "g_tk": qqAuth.gtk, "platform": "yqq"],
                "req_1": [
                    "module": "music.playlist.PlayListDataServer",
                    "method": "GetPlaylistDetail",
                    "param": ["id": listID, "uin": Int(loginUin) ?? 0, "song_begin": 0, "song_num": limit]
                ]
            ]
            guard let json = try? await musicu(payload, cookie: cookie) else { continue }
            let list = nestedArray(json, path: ["req_1", "data", "songlist"])
            let songs = list.prefix(limit).compactMap { item -> ProviderSong? in
                let raw = (item["track_info"] as? [String: Any]) ?? item
                return song(from: raw)
            }
            if !songs.isEmpty { return songs }
        }
        return []
    }

    /// 加载 QQ 普通歌单的全部歌曲。QQ 单次接口最多返回约 300 首，
    /// 这里按 song_begin 分页，直到接口返回不足一页或没有新歌曲。

    func playlistSongsUnlimited(listID: Int) async throws -> [ProviderSong] {
        if listID == Self.qqLikedPlaylistID {
            return try await favoriteSongs(limit: 0)
        }

        let pageSize = 300
        let firstPage = try await playlistSongs(listID: listID, preferredCookie: nil, limit: pageSize)
        guard firstPage.count >= pageSize else { return firstPage }

        let qqAuth = currentAuth
        let cookie = qqAuth.isLoggedIn ? qqAuth.playlistCookieHeader : ""
        let loginUin = qqAuth.playlistIdentityCandidates.first ?? "0"
        var songs = firstPage
        var seen = Set(firstPage.map(\.identityKey))
        var begin = firstPage.count

        while true {
            let detailURL = "https://c.y.qq.com/qzone/fcgi-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(listID)&loginUin=\(loginUin)&hostUin=0&song_begin=\(begin)&song_num=\(pageSize)&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            guard let detailJson = try? await get(detailURL, referer: "https://y.qq.com/n/yqq/playlist", cookie: cookie),
                  let cdlist = detailJson["cdlist"] as? [[String: Any]],
                  let songlist = cdlist.first?["songlist"] as? [[String: Any]],
                  !songlist.isEmpty else { break }

            let pageSongs = songlist.compactMap { item -> ProviderSong? in
                let raw = (item["track_info"] as? [String: Any]) ?? item
                return song(from: raw)
            }
            let newSongs = pageSongs.filter { seen.insert($0.identityKey).inserted }
            songs.append(contentsOf: newSongs)
            if songlist.count < pageSize || newSongs.isEmpty { break }
            begin += songlist.count
        }
        return songs
    }

    // Protocol references: ThirdPartyNotices/QQMusicProtocolReferences.md.
    /// Modern musicu endpoints retain the singer MID and report service errors.

    func artistHotSongs(mid: String?, name: String, limit: Int = 120) async throws -> [ProviderSong] {
        let mid = try await resolvedSingerMID(mid, name: name)
        var result: [ProviderSong] = []
        var seen = Set<String>()
        var begin = 0
        while result.count < limit {
            let count = min(100, limit - result.count)
            let data = try await operation("musichall.song_list_server", "GetSingerSongList",
                ["singerMid": mid, "order": 1, "begin": begin, "num": count])
            guard let list = data["songList"] as? [[String: Any]] else { throw ProviderRequestError.decoding("Singer song list") }
            let page = list.compactMap { song(from: ($0["songInfo"] as? [String: Any]) ?? $0) }
            let fresh = page.filter { seen.insert($0.identityKey).inserted }
            result += fresh
            begin += list.count
            if list.count < count || fresh.isEmpty { break }
        }
        return result
    }

    func artistAlbums(mid: String?, name: String, limit: Int = 30) async throws -> [ProviderAlbum] {
        let mid = try await resolvedSingerMID(mid, name: name)
        var result: [ProviderAlbum] = []
        var seen = Set<String>()
        var begin = 0
        while result.count < limit {
            let count = min(80, limit - result.count)
            let data = try await operation("music.musichallAlbum.AlbumListServer", "GetAlbumList",
                ["singerMid": mid, "order": 1, "begin": begin, "num": count])
            guard let list = data["albumList"] as? [[String: Any]] else { throw ProviderRequestError.decoding("Singer album list") }
            var added = 0
            for raw in list {
                let album = (raw["albumInfo"] as? [String: Any]) ?? raw
                let id = Self.text(album["albumMid"] ?? album["albumMID"] ?? album["mid"])
                let title = Self.text(album["albumName"] ?? album["name"])
                guard !id.isEmpty, !title.isEmpty, seen.insert(id).inserted else { continue }
                result.append(ProviderAlbum(id: id, name: title, artistName: name, coverURL: Self.photoURL(id),
                    source: .qq, trackCount: Int(Self.text(album["totalNum"] ?? album["songnum"] ?? album["songNum"])), releaseType: album["albumType"] as? String))
                added += 1
            }
            begin += list.count
            if list.count < count || added == 0 { break }
        }
        return result
    }

    func albumSongs(mid: String) async throws -> [ProviderSong] {
        let mid = Self.normalizedAlbumMID(mid)
        var result: [ProviderSong] = []
        var seen = Set<String>()
        var begin = 0
        while true {
            let data = try await operation("music.musichallAlbum.AlbumSongList", "GetAlbumSongList",
                ["albumMid": mid, "begin": begin, "num": 100, "order": 2])
            guard let list = (data["songList"] ?? data["songlist"]) as? [[String: Any]] else { throw ProviderRequestError.decoding("Album song list") }
            let page = list.compactMap { song(from: ($0["songInfo"] as? [String: Any]) ?? $0) }
            let fresh = page.filter { seen.insert($0.identityKey).inserted }
            result += fresh; begin += list.count
            if list.count < 100 || fresh.isEmpty { break }
        }
        return result
    }

    func resolvedSingerMID(_ mid: String?, name: String) async throws -> String {
        if let mid, !mid.isEmpty, !mid.hasPrefix("qq-") { return mid }
        let candidates = try await searchArtists(keyword: name, limit: 20)
        guard let resolved = candidates.first(where: { $0.name == name && !$0.id.hasPrefix("qq-") && !$0.id.isEmpty }) else {
            throw ProviderRequestError.unknown("未取得歌手 MID，请重新搜索并打开歌手页面")
        }
        return resolved.id
    }

    static func normalizedAlbumMID(_ id: String) -> String {
        // Earlier releases persisted the legacy adapter's display identifier.
        if id.hasPrefix("qq-album-") {
            return String(id.dropFirst("qq-album-".count).split(separator: "-", maxSplits: 1).first ?? "")
        }
        return id
    }

    static func text(_ value: Any?) -> String {
        if let value = value as? String { return value }
        return (value as? NSNumber)?.stringValue ?? ""
    }
}
