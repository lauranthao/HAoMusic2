// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 搜索（歌曲/歌手/专辑、目录搜索、搜索建议、热搜词）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    static func photoURL(_ mid: String?, size: String = "300x300") -> URL? {
        guard let mid, !mid.isEmpty else { return nil }
        return URL(string: "https://y.gtimg.cn/music/photo_new/T002R\(size)M000\(mid).jpg")
    }

    /// 歌手头像（T001 歌手模板；T002 专辑模板对歌手 mid 会 404，搜索歌手必须用 T001）

    static func singerPhotoURL(_ mid: String?, size: String = "300x300") -> URL? {
        guard let mid, !mid.isEmpty else { return nil }
        return URL(string: "https://y.gtimg.cn/music/photo_new/T001R\(size)M000\(mid).jpg")
    }

    static func normalizedQQImageURL(_ raw: Any?) -> URL? {
        guard var value = raw as? String else { return nil }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        value = value.replacingOccurrences(of: "\\/", with: "/")
        value = decodeJSONStringValue(value)
        if value.hasPrefix("data:image") { return nil }
        if value.hasPrefix("http://") {
            value = "https://" + String(value.dropFirst(7))
        } else if value.hasPrefix("//") {
            value = "https:" + value
        } else if value.hasPrefix("/") {
            value = "https://y.gtimg.cn" + value
        } else if !value.hasPrefix("https://") {
            value = "https://y.gtimg.cn/" + value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return URL(string: value)
            ?? value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
    }

    func musicuSearchPayload(keyword: String, limit: Int, type: QQSearchType) -> [String: Any] {
        [
            "comm": ["ct": 19, "cv": 1859, "uin": "0", "format": "json"],
            "req_1": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": [
                    "query": keyword,
                    "num_per_page": limit,
                    "page_num": 1,
                    "search_type": type.rawValue,
                    "grp": 1,
                ],
            ],
        ]
    }

    /// search_for_qq_cp 搜索 URL（未登录可用；t：0 单曲 / 8 专辑）

    func clientSearchURL(keyword: String, limit: Int, type: Int, page: Int = 1) -> URL? {
        var comps = URLComponents(string: searchBase)
        comps?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "w", value: keyword),
            URLQueryItem(name: "n", value: "\(limit)"),
            URLQueryItem(name: "p", value: "\(max(page, 1))"),
            URLQueryItem(name: "t", value: "\(type)"),
        ]
        return comps?.url
    }

    // MARK: - 搜索

    /// 搜索歌曲（client_search_cp，本机与手机网络均可）

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        let pageSize = max(limit, 1)
        let page = max(offset, 0) / pageSize + 1
        guard let url = clientSearchURL(keyword: keyword, limit: pageSize, type: 0, page: page) else {
            throw ProviderRequestError.unknown("搜索地址无效")
        }
        let json = try await get(url.absoluteString, referer: "https://y.qq.com/portal/player.html")
        let data = json["data"] as? [String: Any] ?? [:]
        let song = data["song"] as? [String: Any] ?? [:]
        let list = song["list"] as? [[String: Any]] ?? []
        var songs: [ProviderSong] = []
        for item in list {
            guard let songid = item["songid"] as? Int, let mid = item["songmid"] as? String else { continue }
            let singer = (item["singer"] as? [[String: Any]]) ?? []
            let artists = singer.compactMap { $0["name"] as? String }.joined(separator: " / ")
            let albumMid = item["albummid"] as? String ?? item["albumMID"] as? String
            let interval = (item["interval"] as? Int) ?? 0
            let pay = item["pay"] as? [String: Any]
            let fee = (item["fee"] as? Int) ?? (pay?["pay_play"] as? Int) ?? (pay?["payplay"] as? Int) ?? 0
            let file = item["file"] as? [String: Any]
            let mediaMid = file?["media_mid"] as? String
                ?? item["strMediaMid"] as? String
                ?? item["media_mid"] as? String
            songs.append(ProviderSong(
                id: songid,
                name: item["songname"] as? String ?? "",
                artists: artists,
                album: item["albumname"] as? String ?? item["albumName"] as? String ?? "",
                coverURL: Self.photoURL(albumMid),
                duration: TimeInterval(interval),
                source: .qq,
                qqMid: mid,
                qqMediaMid: mediaMid,
                fee: fee
            ))
        }
        return songs
    }

    /// 搜索歌手（musicu search_type=1 为主，字段 singerName/singerMID；musicu 被风控返回 2001 时用 smartbox_new 兜底）

    func searchArtists(keyword: String, limit: Int = 30) async throws -> [ProviderArtist] {
        if let json = try? await musicu(musicuSearchPayload(keyword: keyword, limit: limit, type: .artist)) {
            let list = nestedArray(json, path: ["req_1", "data", "body", "singer", "list"])
            var artists: [ProviderArtist] = []
            for item in list {
                let name = item["singerName"] as? String ?? (item["name"] as? String ?? (item["title"] as? String ?? ""))
                guard !name.isEmpty else { continue }
                let mid = item["singerMID"] as? String ?? (item["mid"] as? String)
                let numericID = item["singerID"] as? Int ?? (item["id"] as? Int ?? 0)
                artists.append(ProviderArtist(
                    id: mid ?? "qq-\(numericID)-\(name)",
                    name: name,
                    coverURL: Self.singerPhotoURL(mid),
                    source: .qq
                ))
            }
            if !artists.isEmpty { return artists }
        }
        // 兜底：smartbox_new.fcg 联想接口（含歌手/专辑，数据中心与移动网络均可用）
        if let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?format=json&s_from=pc_header&type=1&key=\(encoded)"),
           let json = try? await get(url.absoluteString) {
            let singer = (json["data"] as? [String: Any])?["singer"] as? [String: Any] ?? [:]
            let list = singer["itemlist"] as? [[String: Any]] ?? []
            var artists: [ProviderArtist] = []
            for item in list.prefix(limit) {
                let name = item["name"] as? String ?? ""
                guard !name.isEmpty else { continue }
                let mid = item["mid"] as? String
                let numericID = item["id"] as? String ?? ""
                artists.append(ProviderArtist(
                    id: mid ?? "qq-\(numericID)-\(name)",
                    name: name,
                    coverURL: Self.normalizedQQImageURL(item["pic"]) ?? Self.singerPhotoURL(mid),
                    source: .qq
                ))
            }
            if !artists.isEmpty { return artists }
        }
        // 兜底 2：歌曲搜索结果里的歌手名去重（保证关键词搜索始终能出歌手）
        if let songs = try? await searchSongs(keyword: keyword, limit: 40) {
            var seen = Set<String>()
            var artists: [ProviderArtist] = []
            for song in songs {
                for part in song.artists.components(separatedBy: " / ") {
                    let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !seen.contains(name) else { continue }
                    seen.insert(name)
                    artists.append(ProviderArtist(id: "qq-name-\(name)", name: name, coverURL: nil, source: .qq))
                    if artists.count >= limit { break }
                }
                if artists.count >= limit { break }
            }
            if !artists.isEmpty { return artists }
        }
        return []
    }

    /// 搜索专辑（client_search_cp t=8 为主，与歌曲搜索同源、数据中心/移动网络均可用；musicu search_type=2 常被风控返回 2001 作为次选）

    func searchAlbums(keyword: String, limit: Int = 30) async throws -> [ProviderAlbum] {
        if let url = clientSearchURL(keyword: keyword, limit: limit, type: 8),
           let json = try? await get(url.absoluteString, referer: "https://y.qq.com/portal/player.html") {
            let data = json["data"] as? [String: Any] ?? [:]
            let album = data["album"] as? [String: Any] ?? [:]
            let list = album["list"] as? [[String: Any]] ?? []
            if !list.isEmpty {
                return parseAlbumItems(list)
            }
        }
        if let json = try? await musicu(musicuSearchPayload(keyword: keyword, limit: limit, type: .album)) {
            let list = nestedArray(json, path: ["req_1", "data", "body", "album", "list"])
            if !list.isEmpty {
                return parseAlbumItems(list)
            }
        }
        return []
    }

    func parseAlbumItems(_ items: [[String: Any]]) -> [ProviderAlbum] {
        var albums: [ProviderAlbum] = []
        for item in items {
            let name = item["name"] as? String ?? (item["albumname"] as? String ?? item["albumName"] as? String ?? "")
            guard !name.isEmpty else { continue }
            let mid = item["mid"] as? String ?? (item["albummid"] as? String ?? item["albumMID"] as? String)
            let singer = (item["singer"] as? [[String: Any]]) ?? []
            var artistName = singer.compactMap { $0["name"] as? String }.joined(separator: " / ")
            if artistName.isEmpty { artistName = item["singerName"] as? String ?? "" }
            let numericID = item["id"] as? Int ?? 0
            albums.append(ProviderAlbum(
                id: mid ?? "qq-album-\(numericID)-\(name)",
                name: name,
                artistName: artistName,
                coverURL: Self.photoURL(mid),
                source: .qq,
                trackCount: item["total"] as? Int
            ))
        }
        return albums
    }

    func catalogSearch(keyword: String, type: QQCatalogSearchType, limit: Int, offset: Int) async throws -> CatalogSearchPage {
        let listKey: String
        let searchType: Int
        switch type {
        case .songs: listKey = "item_song"; searchType = 0
        case .artists: listKey = "singer"; searchType = 1
        case .albums: listKey = "item_album"; searchType = 2
        case .playlists: listKey = "item_songlist"; searchType = 3
        }
        let pageSize = 20
        var start = offset % pageSize
        var next = offset / pageSize + 1
        var items: [[String: Any]] = []
        var total: Int?
        let credential = currentAuth.collectionCredential
        while items.count < limit {
            var params: [String: Any] = [
                "search_id": Self.searchID(), "remoteplace": "search.android.keyboard", "query": keyword, "search_type": searchType,
                "num_per_page": pageSize, "page_num": next, "highlight": 0, "nqc_flag": 0, "page_id": 1, "grp": 1
            ]
            let module = "music.search.SearchCgiService"
            let method = "DoSearchForQQMusicLite"
            let data: [String: Any]
            if let credential {
                data = try await collectionOperation(module, method, params, credential: credential)
            } else {
                if type == .songs { params["search_type"] = 7 }
                let json = try await musicu([
                    "comm": ["ct": 11, "cv": "1003006", "v": "1003006", "tmeAppID": "qqmusiclight",
                             "nettype": "NETWORK_WIFI", "udid": "0", "uid": "0"],
                    "req_0": ["module": module, "method": method, "param": params]
                ], cookie: "tmeLoginType=-1", userAgent: "okhttp/3.14.9")
                guard let block = json["req_0"] as? [String: Any], json["code"] as? Int == 0, block["code"] as? Int == 0,
                      let response = block["data"] as? [String: Any] else {
                    throw ProviderRequestError.decoding("QQ Music catalog search")
                }
                data = response
            }
            guard let body = data["body"] as? [String: Any], let rows = body[listKey] as? [[String: Any]],
                  let meta = data["meta"] as? [String: Any] else { throw ProviderRequestError.decoding("QQ Music catalog search") }
            total = Int(Self.text(meta["sum"]))
            items.append(contentsOf: rows.dropFirst(start))
            let nextPage = Self.integerValue(meta["nextpage"])
            guard nextPage > next, !rows.isEmpty else { break }
            start = 0
            next = nextPage
        }
        let rows = items.prefix(limit)
        var result = CatalogSearchPage(total: total)
        switch type {
        case .songs:
            result.songs = rows.compactMap { song(from: $0) }
        case .artists:
            result.artists = rows.compactMap { row in
                guard let mid = row["singerMID"] as? String, !mid.isEmpty, let name = row["singerName"] as? String else { return nil }
                return .init(id: mid, name: name, coverURL: Self.normalizedQQImageURL(row["singerPic"]) ?? Self.singerPhotoURL(mid), source: .qq)
            }
        case .albums:
            result.albums = rows.compactMap { row in
                guard let mid = row["albummid"] as? String, !mid.isEmpty, let name = row["name"] as? String else { return nil }
                return .init(id: mid, name: name, artistName: Self.text(row["singer"]),
                             coverURL: Self.normalizedQQImageURL(row["pic"]) ?? Self.photoURL(mid),
                             source: .qq, trackCount: Int(Self.text(row["song_num"])))
            }
        case .playlists:
            result.playlists = rows.compactMap(Self.playlist(fromQQDiss:))
        }
        return result
    }

    func searchSuggestions(keyword: String) async throws -> [String] {
        let data = try await operation("music.smartboxCgi.SmartBoxCgi", "GetSmartBoxResult",
            ["search_id": Self.searchID(), "query": keyword, "num_per_page": 0, "page_idx": 0])
        let rows = data["items"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return rows.compactMap { row in
            guard row["type"] as? Int == 0, let hint = row["hint"] as? String else { return nil }
            let keyword = hint.trimmingCharacters(in: .whitespacesAndNewlines)
            return !keyword.isEmpty && seen.insert(keyword).inserted ? keyword : nil
        }
    }

    static func searchID() -> String {
        String(Int64.random(in: 100_000_000_000_000_000...999_999_999_999_999_999))
    }

    /// QQ 音乐热搜词

    func hotKeys(limit: Int = 10) async throws -> [String] {
        let data = try await operation("music.musicsearch.HotkeyService", "GetHotkeyForQQMusicMobile", [:])
        let rows = data["vec_hotkey"] as? [[String: Any]] ?? []
        return Array(rows.compactMap { $0["query"] as? String }.prefix(limit))
    }

    // MARK: - 歌单管理（创建 / 删除 / 我喜欢）

    /// 我喜欢（红心）歌单歌曲列表（dirid=201 解析真实歌单 ID，再拉歌单详情）
    /// QQ“我的喜欢”歌曲列表。limit <= 0 表示持续分页直到接口没有更多歌曲。
}
