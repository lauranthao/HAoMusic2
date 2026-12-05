// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗搜索（歌曲/歌手/专辑/歌单、搜索建议、推荐歌单、歌单排序）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func searchSongs(keyword: String, limit: Int = 30) async throws -> [ProviderSong] {
        if let upstream = try? await upstreamSearchSongs(keyword: keyword, limit: limit), !upstream.isEmpty {
            return upstream
        }
        var components = URLComponents(string: "https://songsearch.kugou.com/song_search_v2")!
        components.queryItems = [
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: "\(min(max(limit, 1), 100))"),
        ]
        guard let url = components.url else {
            throw ProviderRequestError.unknown("酷狗搜索地址无效")
        }
        let json = try await getJSON(url, ua: Self.browserUA)
        return Self.deepArrays(json, names: ["info", "songs", "song", "list", "data"]).compactMap(Self.mapTrack)
    }

    /// 搜索建议：酷狗公开联想接口 searchtip.kugou.com/getSearchTip，
    /// 无需登录（2026-12-03 实测：裸 GET 返回 status 1 + HintInfo 行）。
    /// 失败时抛错，调用方 try? 后返回空（与 QQ 的 searchSuggestions 同款）。

    func searchSuggestions(keyword: String) async throws -> [String] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var components = URLComponents(string: "https://searchtip.kugou.com/getSearchTip")!
        components.queryItems = [
            URLQueryItem(name: "MusicTipCount", value: "5"),
            URLQueryItem(name: "MusicTipFormat", value: "json"),
            URLQueryItem(name: "keyword", value: trimmed),
        ]
        guard let url = components.url else {
            throw ProviderRequestError.unknown("酷狗搜索建议地址无效")
        }
        let json = try await getJSON(url, ua: Self.browserUA)
        return Self.suggestionKeywords(from: json)
    }

    /// 纯映射步骤：从联想接口 JSON 里按顺序取全部 data[].RecordDatas[].HintInfo，
    /// 去重、去空。保持纯函数（无网络）以便单测直接覆盖真实返回结构。
    /// status 非 1 / 结构不对时返回空，不抛错、不编数据。

    nonisolated static func suggestionKeywords(from json: [String: Any]) -> [String] {
        guard int(json["status"]) == 1 else { return [] }
        guard let groups = json["data"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for group in groups {
            guard let records = group["RecordDatas"] as? [[String: Any]] else { continue }
            for record in records {
                guard let hint = record["HintInfo"] as? String else { continue }
                let keyword = hint.trimmingCharacters(in: .whitespacesAndNewlines)
                if !keyword.isEmpty, seen.insert(keyword).inserted { result.append(keyword) }
            }
        }
        return result
    }

    func upstreamSearchSongs(keyword: String, limit: Int) async throws -> [ProviderSong] {
        let pageSize = min(max(limit, 1), 30)
        // 上游常一页只给 15 行，limit 大时多翻几页再停。
        let pageCount = max(1, min(40, Int(ceil(Double(max(limit, 1)) / 15.0)) + 2))
        var result: [ProviderSong] = []
        var seen = Set<String>()
        for page in 1...pageCount {
            let response = try await upstreamRequest(
                "/v2/search/song",
                params: [
                    "privilegefilter": "0",
                    "area_code": "1",
                    "dopicfull": "1",
                    "iscorrection": "1",
                    "keyword": keyword,
                    "nocollect": "0",
                    "page": "\(page)",
                    "pagesize": "\(pageSize)",
                    "platform": "AndroidFilter",
                ],
                headers: ["x-router": "complexsearch.kugou.com"]
            )
            let batch = Self.deepArrays(
                response.json,
                names: ["lists", "info", "songs", "song", "list", "data"]
            ).compactMap(Self.mapCompleteTrack)
            if batch.isEmpty { break }
            let before = result.count
            for song in batch where seen.insert(song.identityKey).inserted {
                result.append(song)
                if result.count >= limit { return Array(result.prefix(limit)) }
            }
            if result.count == before { break }
        }
        return result
    }

    /// 搜索歌手：上游 author 接口为主，空了再从歌曲搜索结果里按歌手名聚合。

    func searchArtists(keyword: String, limit: Int = 40) async throws -> [ProviderArtist] {
        if let artists = try? await upstreamSearchArtists(keyword: keyword, limit: limit), !artists.isEmpty {
            return artists
        }
        let songs = try await searchSongs(keyword: keyword, limit: limit)
        var result: [ProviderArtist] = []
        var seen = Set<String>()
        for song in songs {
            for name in song.artists.split(separator: "/").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                let value = String(name)
                guard !value.isEmpty, seen.insert(value).inserted else { continue }
                result.append(ProviderArtist(id: value, name: value, coverURL: song.coverURL, source: .kugou))
            }
        }
        return result
    }

    func upstreamSearchArtists(keyword: String, limit: Int) async throws -> [ProviderArtist] {
        let pageSize = min(max(limit, 1), 30)
        let pageCount = max(1, min(10, Int(ceil(Double(max(limit, 1)) / Double(pageSize)))))
        var result: [ProviderArtist] = []
        var seen = Set<String>()
        for page in 1...pageCount {
            let response = try await upstreamRequest(
                "/v1/search/author",
                params: [
                    "albumhide": "0",
                    "iscorrection": "1",
                    "keyword": keyword,
                    "nocollect": "0",
                    "page": "\(page)",
                    "pagesize": "\(pageSize)",
                    "platform": "AndroidFilter",
                ],
                headers: ["x-router": "complexsearch.kugou.com"]
            )
            let rows = Self.deepArrays(
                response.json,
                names: ["lists", "info", "authors", "artists", "author", "list", "data"]
            )
            if rows.isEmpty { break }
            for item in rows {
                let id = Self.string(
                    item["AuthorId"] ?? item["author_id"] ?? item["authorid"] ?? item["singerid"] ?? item["singer_id"] ?? item["id"]
                )
                let name = Self.clean(
                    Self.string(item["AuthorName"] ?? item["author_name"] ?? item["authorname"] ?? item["singername"] ?? item["name"])
                )
                guard !id.isEmpty, !name.isEmpty, seen.insert(id).inserted else { continue }
                let cover = Self.normalizeURL(
                    Self.string(item["Avatar"] ?? item["avatar"] ?? item["pic"] ?? item["imgurl"] ?? item["img_url"] ?? item["author_pic"])
                        .replacingOccurrences(of: "{size}", with: "400")
                )
                result.append(ProviderArtist(id: id, name: name, coverURL: URL(string: cover), source: .kugou))
                if result.count >= limit { return result }
            }
            if rows.count < pageSize { break }
        }
        return result
    }

    /// 搜索专辑：酷狗没有单独的专辑搜索接口，从歌曲搜索结果里按专辑聚合。

    func searchAlbums(keyword: String, limit: Int = 40) async throws -> [ProviderAlbum] {
        let songs = try await searchSongs(keyword: keyword, limit: limit)
        var result: [ProviderAlbum] = []
        var seen = Set<String>()
        for song in songs where !song.album.isEmpty {
            let key = song.kugouAlbumId.flatMap { Int64($0) }.map(String.init) ?? "\(song.album)|\(song.artists)"
            guard seen.insert(key).inserted else { continue }
            result.append(ProviderAlbum(
                id: key,
                name: song.album,
                artistName: song.artists,
                coverURL: song.coverURL,
                source: .kugou,
                trackCount: nil
            ))
        }
        return result
    }

    /// 搜索歌单：上游 complexsearch 的 special 接口。

    func searchPlaylists(keyword: String, page: Int = 1, limit: Int = 30) async throws -> [ProviderPlaylist] {
        let response = try await upstreamRequest("/v1/search/special",
            params: ["albumhide": "0", "iscorrection": "1", "keyword": keyword, "nocollect": "0",
                     "page": "\(max(page, 1))", "pagesize": "\(min(max(limit, 1), 30))", "platform": "AndroidFilter"],
            headers: ["x-router": "complexsearch.kugou.com"])
        var seen = Set<Int>()
        return Self.deepArrays(response.json, names: ["lists", "list", "info"]).compactMap { row in
            guard var playlist = Self.mapPlaylist(row), seen.insert(playlist.id).inserted else { return nil }
            playlist.ownerID = nil
            return playlist
        }
    }

    // MARK: - 歌单广场与歌单歌曲

    /// 酷狗官方歌单广场（移动站点 JSON）。
    /// 上游接口优先，失败依次回落官网 HTML、移动站 JSON。

    func recommendPlaylists(limit: Int = 12) async throws -> [ProviderPlaylist] {
        if let upstream = try? await upstreamRecommendPlaylists(limit: limit), !upstream.isEmpty {
            return upstream
        }
        if let playlists = try? await officialWebPlaylists(limit: limit), !playlists.isEmpty {
            return playlists
        }
        guard let url = URL(string: "https://m.kugou.com/plist/index?json=true&page=1") else {
            throw ProviderRequestError.unknown("酷狗歌单广场地址无效")
        }
        let json = try await getJSON(url, ua: Self.browserUA)
        let rows = (((json["plist"] as? [String: Any])?["list"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
        return rows.prefix(limit).compactMap { item in
            let id = Self.int(item["specialid"] ?? item["id"])
            guard id > 0 else { return nil }
            let name = Self.string(item["specialname"] ?? item["name"] ?? item["title"])
            guard !name.isEmpty else { return nil }
            let cover = Self.normalizeURL(Self.string(item["imgurl"] ?? item["pic"] ?? item["cover"])
                .replacingOccurrences(of: "{size}", with: "400")
            )
            return ProviderPlaylist(
                id: id,
                name: name,
                coverURL: URL(string: cover),
                trackCount: Self.int(item["songcount"] ?? item["song_count"]),
                source: .kugou
            )
        }
    }

    func upstreamRecommendPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        let auth = KugouMusicAuth.shared
        let clientTime = Int(Date().timeIntervalSince1970)
        let specialRecommend: [String: Any] = [
            "withtag": 1,
            "withsong": 1,
            "sort": 1,
            "ugc": 1,
            "is_selected": 0,
            "withrecommend": 1,
            "area_code": 1,
            "categoryid": 0,
        ]
        let response = try await upstreamRequest(
            "/v2/special_recommend",
            method: "POST",
            data: [
                "appid": upstreamAppID,
                "mid": auth.mid,
                "clientver": upstreamClientVersion,
                "platform": "android",
                "clienttime": clientTime,
                "userid": Int(auth.userId) ?? 0,
                "module_id": 1,
                "page": 1,
                "pagesize": min(max(limit, 1), 30),
                "key": upstreamParamsKey("\(clientTime)"),
                "special_recommend": specialRecommend,
                "req_multi": 1,
                "retrun_min": 5,
                "return_special_falg": 1,
            ],
            headers: ["x-router": "specialrec.service.kugou.com"]
        )
        let rows = Self.deepArrays(
            response.json,
            names: ["special_recommend", "playlists", "playlist", "list", "info", "data"]
        )
        var seen = Set<Int>()
        return rows.compactMap { item in
            guard let playlist = Self.mapPlaylist(item), seen.insert(playlist.id).inserted else { return nil }
            return playlist
        }.prefix(max(limit, 1)).map { $0 }
    }

    /// 网页版歌单广场的排序，用作探索页分类。

    func sortedPlaylists(_ sort: PlaylistSort, limit: Int = 40) async throws -> [ProviderPlaylist] {
        try await officialWebPlaylists(limit: limit, page: "https://www.kugou.com/yy/special/index/1-\(sort.rawValue)-0.html")
    }

    /// 官网歌单广场 HTML 解析。`page` 默认为广场首页。

    func officialWebPlaylists(limit: Int, page: String = "https://www.kugou.com/yy/html/special.html") async throws -> [ProviderPlaylist] {
        guard let url = URL(string: page) else {
            throw ProviderRequestError.unknown("酷狗官网歌单广场地址无效")
        }
        let html = try await getString(url, ua: Self.browserUA)
        let pattern = #"<li class="s_(\d+)"[\s\S]*?<a[^>]+title="([^"]+)" href="https://www\.kugou\.com/songlist/(gcid_[^/]+)/"[\s\S]*?_src="([^"]+)""#
        var seen = Set<Int>()
        let rows = Self.regexMatches(pattern, in: html).compactMap { groups -> ProviderPlaylist? in
            guard groups.count >= 5 else { return nil }
            let id = Int(groups[1]) ?? 0
            guard id > 0, seen.insert(id).inserted else { return nil }
            let cover = Self.normalizeURL(groups[4].replacingOccurrences(of: "{size}", with: "400"))
            var playlist = ProviderPlaylist(
                id: id,
                name: Self.clean(Self.htmlDecode(groups[2])),
                coverURL: URL(string: cover),
                trackCount: 0,
                source: .kugou
            )
            playlist.kugouGlobalCollectionID = groups[3]
            return playlist
        }
        return Array(rows.prefix(limit))
    }

    func officialWebPlaylistSongs(listID: Int) async throws -> [ProviderSong] {
        guard let url = URL(string: "https://www.kugou.com/yy/special/single/\(listID).html") else {
            throw ProviderRequestError.unknown("酷狗官网歌单歌曲地址无效")
        }
        let html = try await getString(url, ua: Self.browserUA)
        guard let rows = Self.javascriptArray(named: "data", in: html) else {
            throw ProviderRequestError.decoding("酷狗官网歌单歌曲格式异常")
        }
        return rows.compactMap(Self.mapCompleteTrack)
    }

    /// 歌单歌曲。账号自建歌单走云端接口；收藏歌单是他人公开歌单的
    /// 引用，先解析出原歌单编号再走公开接口；公开歌单直接读。
}
