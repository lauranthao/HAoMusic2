// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗发现（私人 FM、每日推荐、歌单卡片、新歌/新碟、热门歌手、排行榜）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func personalFM(limit: Int = 12) async throws -> [ProviderSong] {
        let auth = KugouMusicAuth.shared
        guard auth.isLoggedIn else { return [] }
        auth.prepareDevice()

        let target = max(limit, 1)
        var songs: [ProviderSong] = []
        var seen = Set<String>()
        var lastHash: String?
        var lastSongID: String?
        let batchCount = max(1, min(8, Int(ceil(Double(target) / 3.0)) + 1))

        for _ in 0..<batchCount {
            let clientTime = Int(Date().timeIntervalSince1970 * 1000)
            var data: [String: Any] = [
                "appid": upstreamAppID,
                "clienttime": clientTime,
                "mid": auth.mid,
                "action": "play",
                "recommend_source_locked": 0,
                "song_pool_id": 0,
                "callerid": 0,
                "m_type": 1,
                "platform": "ios",
                "area_code": 1,
                "remain_songcnt": 0,
                "clientver": upstreamClientVersion,
                "is_overplay": lastHash == nil ? 0 : 1,
                "mode": "normal",
                "fakem": "ca981cfc583a4c37f28d2d49000013c16a0a",
                "key": upstreamParamsKey("\(clientTime)"),
            ]
            if !auth.userId.isEmpty {
                data["userid"] = Int(auth.userId) ?? 0
                data["kguid"] = Int(auth.userId) ?? 0
            }
            if !auth.token.isEmpty { data["token"] = auth.token }
            if auth.vipType > 0 { data["vip_type"] = auth.vipType }
            if let lastHash { data["hash"] = lastHash }
            if let lastSongID { data["songid"] = lastSongID }
            if let lastHash, let lastSongID {
                data["playtime"] = max(0, Int(songs.last?.duration ?? 0))
                data["hash"] = lastHash
                data["songid"] = lastSongID
            }

            let response = try await upstreamRequest(
                "/v2/personal_recommend",
                method: "POST",
                data: data,
                headers: ["x-router": "persnfm.service.kugou.com"]
            )
            let rows = Self.deepArrays(
                response.json,
                names: ["songs", "song", "songlist", "list", "data", "recommend", "recommend_list", "recommend_song", "personal_fm", "result"]
            )
            let batch = rows.compactMap(Self.mapCompleteTrack)
            if batch.isEmpty {
                break
            }
            for song in batch where seen.insert(song.identityKey).inserted {
                songs.append(song)
                if songs.count >= target { return Array(songs.prefix(target)) }
            }
            lastHash = batch.last?.kugouHash
            lastSongID = batch.last?.kugouAlbumAudioId
            if lastHash == nil && lastSongID == nil { break }
        }

        if songs.isEmpty,
           let fallback = try? await everydayRecommend(limit: target),
           !fallback.isEmpty {
            return Array(fallback.prefix(target))
        }
        return songs
    }

    /// 酷狗每日推荐，替代首页原先用“热门歌曲”搜索模拟推荐的方式。

    func everydayRecommend(limit: Int = 30) async throws -> [ProviderSong] {
        KugouMusicAuth.shared.prepareDevice()
        let response = try await upstreamRequest(
            "/everyday_song_recommend",
            method: "POST",
            params: ["platform": "ios"],
            headers: ["x-router": "everydayrec.service.kugou.com"]
        )
        let rows = Self.deepArrays(
            response.json,
            names: ["songs", "songlist", "list", "data", "recommend", "recommend_list"]
        )
        return Array(rows.compactMap(Self.mapCompleteTrack).prefix(max(limit, 1)))
    }

    /// 酷狗手机版首页的歌曲推荐卡片。

    enum SongCard: Int, CaseIterable, Sendable {
        case forYou = 1, classics = 2, hot = 3, hiddenGems = 4, vip = 6
    }

    /// 歌曲推荐卡片。未登录也能返回，登录后“专属好歌”按账号推荐。

    func cardSongs(_ card: SongCard, limit: Int = 30) async throws -> [ProviderSong] {
        let auth = KugouMusicAuth.shared
        let clientTime = Int(Date().timeIntervalSince1970 * 1000)
        let fakem = "60f7ebf1f812edbac3c63a7310001701760f"
        let response = try await upstreamRequest(
            "/singlecardrec.service/v1/single_card_recommend",
            method: "POST",
            params: ["card_id": "\(card.rawValue)", "fakem": fakem, "area_code": "1", "platform": "ios"],
            data: [
                "appid": Int(upstreamAppID) ?? 1005, "clientver": Int(upstreamClientVersion) ?? 20489,
                "platform": "android", "clienttime": clientTime, "userid": Int(auth.userId) ?? 0,
                "key": upstreamParamsKey("\(clientTime)"), "fakem": fakem, "area_code": 1, "mid": auth.mid,
                "uuid": "-", "client_playlist": [], "u_info": "a0c35cd40af564444b5584c2754dedec",
            ]
        )
        guard let data = response.json["data"] as? [String: Any],
              let rows = data["song_list"] as? [[String: Any]] else {
            throw ProviderRequestError.decoding("酷狗推荐卡片数据格式异常")
        }
        return Self.uniqueSongs(rows.compactMap(Self.mapCompleteTrack), limit: limit)
    }

    /// 新歌速递（酷狗手机版首页同名模块）。

    func newSongs(page: Int = 1, limit: Int = 30) async throws -> [ProviderSong] {
        let response = try await upstreamRequest(
            "/musicadservice/container/v1/newsong_publish",
            method: "POST",
            data: ["rank_id": 21608, "userid": Int(KugouMusicAuth.shared.userId) ?? 0,
                   "page": max(page, 1), "pagesize": min(max(limit, 1), 30), "tags": []]
        )
        guard let rows = response.json["data"] as? [[String: Any]] else {
            throw ProviderRequestError.decoding("酷狗新歌速递数据格式异常")
        }
        return Self.uniqueSongs(rows.compactMap(Self.mapCompleteTrack), limit: limit)
    }

    static func uniqueSongs(_ songs: [ProviderSong], limit: Int) -> [ProviderSong] {
        var seen = Set<String>()
        return Array(songs.filter { seen.insert($0.identityKey).inserted }.prefix(max(limit, 1)))
    }

    // MARK: - 新碟与歌手

    /// 新碟上架。接口按华语、欧美、日本、韩国分组，每组固定只返回几张，不支持翻页；
    /// 这里按地区轮流合并，避免首页前几张全是同一地区。

    func newAlbums(limit: Int = 20) async throws -> [ProviderAlbum] {
        let response = try await upstreamRequest(
            "/musicadservice/v1/mobile_newalbum_sp",
            method: "POST",
            data: ["apiver": 20, "page": 1, "pagesize": 30, "withpriv": 1],
            anonymous: true
        )
        guard let data = response.json["data"] as? [String: Any] else {
            throw ProviderRequestError.decoding("酷狗新碟数据格式异常")
        }
        let groups = ["chn", "eur", "jpn", "kor"].compactMap { data[$0] as? [[String: Any]] }
        var result: [ProviderAlbum] = []
        var seen = Set<String>()
        for index in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where index < group.count {
                let item = group[index]
                let id = Self.string(item["albumid"])
                let name = Self.clean(Self.string(item["albumname"]))
                guard Int64(id) ?? 0 > 0, !name.isEmpty, seen.insert(id).inserted else { continue }
                let cover = Self.normalizeURL(Self.string(item["imgurl"]).replacingOccurrences(of: "{size}", with: "400"))
                let date = Self.string(item["publishtime"])
                result.append(ProviderAlbum(
                    id: id, name: name,
                    artistName: Self.clean(Self.string(item["singername"])),
                    coverURL: URL(string: cover), source: .kugou,
                    trackCount: Self.int(item["songcount"]) > 0 ? Self.int(item["songcount"]) : nil,
                    releaseDateMS: Self.publishDateFormatter.date(from: date).map { Int($0.timeIntervalSince1970 * 1000) }
                ))
            }
        }
        return Array(result.prefix(max(limit, 1)))
    }

    static let publishDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// 热门歌手（歌手列表的“热门”分组）。

    func hotSingers(limit: Int = 30) async throws -> [ProviderArtist] {
        let response = try await upstreamRequest(
            "/ocean/v6/singer/list",
            params: ["musician": "0", "sextype": "0", "showtype": "2", "type": "0",
                     "hotsize": "\(min(max(limit, 1), 100))", "sort": "1", "filtrate": "0",
                     "pagesize": "30", "page": "1"],
            anonymous: true
        )
        guard let data = response.json["data"] as? [String: Any],
              let groups = data["info"] as? [[String: Any]],
              let hot = groups.first?["singer"] as? [[String: Any]] else {
            throw ProviderRequestError.decoding("酷狗歌手列表数据格式异常")
        }
        var seen = Set<String>()
        return Array(hot.compactMap { item -> ProviderArtist? in
            let id = Self.string(item["singerid"])
            let name = Self.clean(Self.string(item["singername"]))
            guard Int(id) ?? 0 > 0, !name.isEmpty, seen.insert(id).inserted else { return nil }
            let cover = Self.normalizeURL(Self.string(item["imgurl"]).replacingOccurrences(of: "{size}", with: "400"))
            return ProviderArtist(id: id, name: name, coverURL: URL(string: cover), source: .kugou)
        }.prefix(max(limit, 1)))
    }

    // MARK: - 排行榜

    /// 酷狗官方排行榜列表（移动站点 JSON）。
    /// 上游接口优先，失败依次回落官网 HTML、移动站 JSON。

    func topLists(limit: Int = 10) async throws -> [KugouTopInfo] {
        if let upstream = try? await upstreamTopLists(limit: limit), !upstream.isEmpty {
            return upstream
        }
        if let lists = try? await officialWebTopLists(limit: limit), !lists.isEmpty {
            return lists
        }
        guard let url = URL(string: "https://m.kugou.com/rank/list?json=true") else {
            throw ProviderRequestError.unknown("酷狗排行榜地址无效")
        }
        let json = try await getJSON(url, ua: Self.browserUA)
        guard let rank = json["rank"] as? [String: Any],
              let list = rank["list"] as? [[String: Any]] else {
            throw ProviderRequestError.decoding("酷狗排行榜数据格式异常")
        }
        return list.prefix(limit).compactMap { item in
            let id = Self.int(item["rankid"] ?? item["id"])
            guard id > 0 else { return nil }
            let name = Self.string(item["rankname"] ?? item["name"])
            guard !name.isEmpty else { return nil }
            let cover = Self.normalizeURL(Self.string(item["album_img_9"] ?? item["img_9"] ?? item["imgurl"])
                .replacingOccurrences(of: "{size}", with: "400")
            )
            return KugouTopInfo(
                id: id,
                name: name,
                updateFrequency: Self.string(item["update_frequency"] ?? item["updateFrequency"]),
                coverURL: URL(string: cover)
            )
        }
    }

    func upstreamTopLists(limit: Int) async throws -> [KugouTopInfo] {
        let response = try await upstreamRequest(
            "/ocean/v6/rank/list",
            params: [
                "plat": "2",
                "withsong": "1",
                "parentid": "0",
            ]
        )
        let rows = Self.deepArrays(response.json, names: ["rank", "list", "ranklist", "data", "info"])
        var seen = Set<Int>()
        return rows.compactMap { item in
            let id = Self.int(item["rankid"] ?? item["rank_id"] ?? item["id"])
            let name = Self.clean(Self.string(item["rankname"] ?? item["rank_name"] ?? item["name"] ?? item["title"]))
            guard id > 0, !name.isEmpty, seen.insert(id).inserted else { return nil }
            let cover = Self.normalizeURL(
                Self.string(item["imgurl"] ?? item["img_url"] ?? item["img_9"] ?? item["album_img_9"] ?? item["cover"])
                    .replacingOccurrences(of: "{size}", with: "400")
            )
            return KugouTopInfo(
                id: id,
                name: name,
                updateFrequency: Self.clean(Self.string(item["update_frequency"] ?? item["updateFrequency"])),
                coverURL: URL(string: cover)
            )
        }.prefix(max(limit, 1)).map { $0 }
    }

    func officialWebTopLists(limit: Int) async throws -> [KugouTopInfo] {
        guard let url = URL(string: "https://www.kugou.com/yy/html/rank.html") else {
            throw ProviderRequestError.unknown("酷狗官网排行榜地址无效")
        }
        let html = try await getString(url, ua: Self.browserUA)
        let pattern = #"<a title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank"[\s\S]*?background-image:url\(([^\)]+)\)"#
        var seen = Set<Int>()
        let rows = Self.regexMatches(pattern, in: html).compactMap { groups -> KugouTopInfo? in
            guard groups.count >= 4 else { return nil }
            let id = Int(groups[2]) ?? 0
            guard id > 0, seen.insert(id).inserted else { return nil }
            let cover = Self.normalizeURL(groups[3].trimmingCharacters(in: .whitespacesAndNewlines))
            return KugouTopInfo(
                id: id,
                name: Self.clean(Self.htmlDecode(groups[1])),
                updateFrequency: "酷狗官网热门榜单",
                coverURL: URL(string: cover)
            )
        }
        return Array(rows.prefix(limit))
    }

    /// 酷狗官方排行榜歌曲。主源 KMR 顺序不变，行数不够时用官网
    /// 与移动站补齐；主源缺封面的再用移动站补封面，不改顺序。

    func rankSongs(rankID: Int, limit: Int = 100) async throws -> [ProviderSong] {
        let target = max(limit, 1)
        let upstream = (try? await upstreamRankSongs(rankID: rankID, limit: target)) ?? []

        var merged = upstream
        if merged.count < target,
           let official = try? await officialWebRankSongs(rankID: rankID, limit: target),
           !official.isEmpty {
            merged = Self.mergeRankSongs(primary: merged, fallback: official, limit: target)
        }

        if merged.count < target,
           let mobile = try? await mobileRankSongs(rankID: rankID, limit: target),
           !mobile.isEmpty {
            merged = Self.mergeRankSongs(primary: merged, fallback: mobile, limit: target)
        }

        if merged.isEmpty {
            throw ProviderRequestError.decoding("酷狗排行榜歌曲为空")
        }

        if merged.contains(where: { $0.coverURL == nil }),
           let mobile = try? await mobileRankSongs(rankID: rankID, limit: target),
           !mobile.isEmpty {
            merged = Self.mergeRankCovers(primary: merged, fallback: mobile)
        }
        return Array(merged.prefix(target))
    }

    func upstreamRankSongs(rankID: Int, limit: Int) async throws -> [ProviderSong] {
        let target = max(limit, 1)
        // KMR 接口单次常被截到约 20 行左右，分多页取。
        let pageSize = min(max(target, 1), 100)
        let pageCount = max(1, min(50, Int(ceil(Double(target) / 30.0)) + 2))
        var songs: [ProviderSong] = []
        var seen = Set<String>()

        for page in 1...pageCount {
            let response = try await upstreamRequest(
                "/openapi/kmr/v2/rank/audio",
                method: "POST",
                data: [
                    "show_portrait_mv": 1,
                    "show_type_total": 1,
                    "filter_original_remarks": 1,
                    "area_code": 1,
                    "pagesize": pageSize,
                    "rank_cid": 0,
                    "type": 1,
                    "page": page,
                    "rank_id": rankID,
                ],
                headers: ["kg-tid": "369"]
            )
            let rows = Self.deepArrays(
                response.json,
                names: ["songs", "songlist", "list", "info", "data", "audio"]
            )
            let batch = rows.compactMap(Self.mapCompleteTrack)
            if batch.isEmpty { break }

            let before = songs.count
            for song in batch where seen.insert(song.identityKey).inserted {
                songs.append(song)
                if songs.count >= target { return Array(songs.prefix(target)) }
            }
            // 有些榜单变体不支持翻页，会重复返回第一页；直接停，不要空转。
            if songs.count == before { break }
        }

        return Array(songs.prefix(target))
    }

    func officialWebRankSongs(rankID: Int, limit: Int) async throws -> [ProviderSong] {
        guard let url = URL(string: "https://www.kugou.com/yy/rank/home/1-\(rankID).html?from=rank") else {
            throw ProviderRequestError.unknown("酷狗官网排行榜歌曲地址无效")
        }
        let html = try await getString(url, ua: Self.browserUA)
        guard let rows = Self.javascriptArray(named: "global.features", in: html) else {
            throw ProviderRequestError.decoding("酷狗官网排行榜歌曲格式异常")
        }
        return rows.prefix(limit).compactMap(Self.mapCompleteTrack)
    }

    func mobileRankSongs(rankID: Int, limit: Int) async throws -> [ProviderSong] {
        let target = max(limit, 1)
        let pageSize = min(max(target, 1), 100)
        let pageCount = max(1, min(50, Int(ceil(Double(target) / 20.0)) + 2))
        var songs: [ProviderSong] = []
        var seen = Set<String>()

        for page in 1...pageCount {
            var components = URLComponents(string: "https://m.kugou.com/rank/info")!
            components.queryItems = [
                URLQueryItem(name: "rankid", value: "\(rankID)"),
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "pagesize", value: "\(pageSize)"),
                URLQueryItem(name: "json", value: "true"),
            ]
            guard let url = components.url else { throw ProviderRequestError.unknown("酷狗排行榜地址无效") }
            let json = try await getJSON(url, ua: Self.browserUA)
            let rows = (json["songs"] as? [String: Any])?["list"] as? [[String: Any]] ?? []
            let batch = rows.compactMap(Self.mapCompleteTrack)
            if batch.isEmpty { break }

            let before = songs.count
            for song in batch where seen.insert(song.identityKey).inserted {
                songs.append(song)
                if songs.count >= target { return Array(songs.prefix(target)) }
            }
            if songs.count == before { break }
        }

        return Array(songs.prefix(target))
    }

    static func mergeRankSongs(primary: [ProviderSong], fallback: [ProviderSong], limit: Int) -> [ProviderSong] {
        let target = max(limit, 1)
        var result: [ProviderSong] = []
        var seenIdentity = Set<String>()
        var seenContent = Set<String>()

        for song in primary + fallback {
            let contentKey = rankSongContentKey(song)
            guard seenIdentity.insert(song.identityKey).inserted else { continue }
            if !contentKey.isEmpty, !seenContent.insert(contentKey).inserted { continue }
            result.append(song)
            if result.count >= target { break }
        }
        return result
    }

    static func mergeRankCovers(primary: [ProviderSong], fallback: [ProviderSong]) -> [ProviderSong] {
        var byHash: [String: ProviderSong] = [:]
        var byAudioId: [String: ProviderSong] = [:]
        var byTitle: [String: ProviderSong] = [:]
        for song in fallback where song.coverURL != nil {
            if let hash = song.kugouHash?.lowercased(), !hash.isEmpty { byHash[hash] = song }
            if let audioId = song.kugouAlbumAudioId, !audioId.isEmpty { byAudioId[audioId] = song }
            byTitle[rankCoverMatchKey(song)] = song
        }
        return primary.map { song in
            guard song.coverURL == nil else { return song }
            let fallbackSong: ProviderSong?
            if let hash = song.kugouHash?.lowercased(), !hash.isEmpty, let hit = byHash[hash] {
                fallbackSong = hit
            } else if let audioId = song.kugouAlbumAudioId, !audioId.isEmpty, let hit = byAudioId[audioId] {
                fallbackSong = hit
            } else {
                fallbackSong = byTitle[rankCoverMatchKey(song)]
            }
            guard let coverURL = fallbackSong?.coverURL else { return song }
            return ProviderSong(
                id: song.id,
                name: song.name,
                artists: song.artists,
                album: song.album,
                coverURL: coverURL,
                duration: song.duration,
                source: song.source,
                qqMid: song.qqMid,
                qqMediaMid: song.qqMediaMid,
                kugouHash: song.kugouHash,
                kugouAlbumAudioId: song.kugouAlbumAudioId,
                kugouMixSongID: song.kugouMixSongID,
                kugouAlbumId: song.kugouAlbumId,
                kugouQualityHashes: song.kugouQualityHashes,
                fee: song.fee
            )
        }
    }

    static func rankSongContentKey(_ song: ProviderSong) -> String {
        if let hash = song.kugouHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !hash.isEmpty {
            return "hash:\(hash)"
        }
        if let audioID = song.kugouAlbumAudioId?.trimmingCharacters(in: .whitespacesAndNewlines), !audioID.isEmpty {
            return "audio:\(audioID)"
        }
        return "meta:\(song.name.lowercased())|\(song.artists.lowercased())|\(song.album.lowercased())|\(Int(song.duration))"
    }

    static func rankCoverMatchKey(_ song: ProviderSong) -> String {
        "\(song.name)|\(song.artists)".lowercased()
    }

    // MARK: - 搜索

    /// 搜索歌曲：上游 complexsearch 接口为主，空了再回落公开 song_search_v2。
    /// 综合搜索（complexsearch/v3/search/mixed）要 searchSignature 盐，
    /// 0.1.7 定了不抄，这里不走那条线。
}
