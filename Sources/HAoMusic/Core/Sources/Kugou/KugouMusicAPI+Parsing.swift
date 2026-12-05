// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗解析（JSON 取值、歌曲/歌单/专辑映射、评论解析、HTML/JS 提取）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    static func mapCloudPlaylistTrack(_ raw: [String: Any]) -> ProviderSong? {
        var normalized = raw
        func firstText(_ values: Any?...) -> String? {
            values.map { clean(string($0)) }.first { !$0.isEmpty }
        }
        normalized["filename"] = firstText(raw["filename"], raw["FileName"], raw["name"])
        normalized["songname"] = firstText(raw["songname"], raw["song_name"], raw["SongName"], raw["OriSongName"])
        let singers = raw["singerinfo"] as? [[String: Any]] ?? raw["authors"] as? [[String: Any]] ?? []
        let artistNames = singers.compactMap { firstText($0["name"], $0["author_name"], $0["singername"]) }
        normalized["singername"] = firstText(
            raw["singername"], raw["SingerName"], raw["singer_name"], raw["author_name"],
            raw["artist"], artistNames.joined(separator: " / ")
        )
        let albumInfo = raw["albuminfo"] as? [String: Any] ?? [:]
        normalized["album_name"] = firstText(raw["album_name"], raw["AlbumName"], raw["albumname"], albumInfo["name"], raw["album"])
        return mapCompleteTrack(normalized)
    }

    /// 完整版曲目行转歌曲：先把各接口大小写不一的字段名对齐，再进 mapTrack。

    static func mapCompleteTrack(_ raw: [String: Any]) -> ProviderSong? {
        var normalized = raw
        if normalized["singername"] == nil,
           let authors = raw["authors"] as? [[String: Any]] {
            let names = authors.compactMap { author -> String? in
                let name = string(author["author_name"] ?? author["name"])
                return name.isEmpty ? nil : name
            }
            if !names.isEmpty { normalized["singername"] = names.joined(separator: " / ") }
        }
        normalized["songname"] = raw["SongName"] ?? raw["OriSongName"] ?? raw["songname"] ?? raw["FileName"]
        normalized["filename"] = raw["FileName"] ?? raw["SongName"] ?? raw["filename"]
        normalized["singername"] = raw["SingerName"] ?? raw["singername"] ?? normalized["singername"]
        normalized["album_name"] = raw["AlbumName"] ?? raw["album_name"]
        normalized["hash"] = raw["FileHash"] ?? raw["Hash"] ?? raw["hash"]
        normalized["album_audio_id"] = raw["AlbumAudioID"] ?? raw["MixSongID"] ?? raw["album_audio_id"] ?? raw["albumAudioId"]
        normalized["mixsongid"] = raw["MixSongID"] ?? raw["mixsongid"] ?? raw["mix_song_id"]
        normalized["audio_id"] = raw["audio_id"] ?? raw["Audioid"] ?? raw["audioid"] ?? raw["encrypt_id"]
        normalized["album_id"] = raw["AlbumID"] ?? raw["album_id"]
        normalized["duration"] = raw["Duration"] ?? raw["duration"] ?? raw["timeLen"] ?? raw["timelength"]
        normalized["album_sizable_cover"] = raw["Image"] ?? raw["ImageUrl"] ?? raw["AlbumImg"] ?? raw["album_sizable_cover"]
        normalized["pay_type"] = raw["PayType"] ?? raw["Privilege"] ?? raw["pay_type"]
        normalized["feetype"] = raw["FeeType"] ?? raw["feetype"]
        normalized["privilege"] = raw["Privilege"] ?? raw["privilege"]
        normalized["pay_type_320"] = raw["PayType320"] ?? raw["pay_type_320"]
        normalized["pay_type_sq"] = raw["PayTypeSQ"] ?? raw["pay_type_sq"]
        return mapTrack(normalized)
    }

    static func mapPlaylist(_ raw: [String: Any], accountUserID: String? = nil) -> ProviderPlaylist? {
        let id = int(raw["listid"] ?? raw["id"] ?? raw["global_collection_id"] ?? raw["specialid"])
        guard id > 0 else { return nil }
        let name = string(raw["name"] ?? raw["listname"] ?? raw["list_name"] ?? raw["specialname"] ?? raw["title"])
        let cover = string(raw["pic"] ?? raw["img"] ?? raw["cover"] ?? raw["sizable_cover"] ?? raw["list_pic"]).replacingOccurrences(of: "{size}", with: "240")
        let count = int(raw["count"] ?? raw["song_count"] ?? raw["total"] ?? raw["file_count"] ?? raw["songcount"])
        var item = ProviderPlaylist(id: id, name: name.isEmpty ? "酷狗歌单" : name, coverURL: URL(string: cover), trackCount: count, source: .kugou)
        item.kugouGlobalCollectionID = string(raw["global_collection_id"] ?? raw["collection_id"])
        item.kugouCreateUserID = string(raw["list_create_userid"] ?? raw["create_userid"] ?? raw["userid"])
        item.kugouCreateListID = string(raw["list_create_listid"] ?? raw["create_listid"])
        item.kugouCreateGID = string(raw["list_create_gid"] ?? raw["create_gid"])
        if item.kugouGlobalCollectionID?.isEmpty != false { item.kugouGlobalCollectionID = string(raw["gid"]) }
        item.kugouIntro = raw["intro"].map(string)
        item.kugouTags = (raw["tags"] as? String) ?? (raw["tags"] as? [Any])?.map { string(($0 as? [String: Any])?["tag_name"] ?? $0) }.joined(separator: ",")
        item.kugouSort = raw["sort"].map(int)
        if let accountUserID {
            item.ownerID = accountUserID
            item.isSubscribed = int(raw["type"]) == 1
            item.isOwned = item.isSubscribed != true
        }
        return item
    }

    static func mapTrack(_ raw: [String: Any]) -> ProviderSong? {
        let trans = raw["trans_param"] as? [String: Any] ?? raw["transParam"] as? [String: Any] ?? [:]
        let qualityHashes = qualityHashes(raw: raw, trans: trans)
        let hash = string(raw["hash"] ?? raw["Hash"] ?? raw["file_hash"] ?? raw["FileHash"] ?? raw["audio_hash"] ?? qualityHashes["exhigh"] ?? qualityHashes["standard"] ?? qualityHashes["lossless"])
        let albumAudioId = string(raw["album_audio_id"] ?? raw["albumAudioId"] ?? raw["audio_id"] ?? raw["audioid"] ?? raw["mixsongid"] ?? raw["songid"] ?? raw["id"])
        let explicitMixID = string(raw["MixSongID"] ?? raw["mixsongid"] ?? raw["mix_song_id"])
        let inferredMixID = raw["AlbumAudioID"] == nil ? string(raw["album_audio_id"] ?? raw["albumAudioId"]) : ""
        let mixSongID = explicitMixID.isEmpty ? inferredMixID : explicitMixID
        let stable = (hash.isEmpty ? albumAudioId : hash).hashValue & Int.max
        var title = clean(string(raw["songname"] ?? raw["song_name"] ?? raw["name"] ?? raw["title"]))
        var artist = clean(string(raw["singername"] ?? raw["singer_name"] ?? raw["author_name"] ?? raw["singer"] ?? raw["artist"]))
        let filename = clean(string(raw["filename"] ?? raw["FileName"]))
        if !filename.isEmpty {
            let parts = filename.components(separatedBy: " - ")
            if parts.count >= 2 {
                if artist.isEmpty { artist = clean(parts[0]) }
                if title.isEmpty || title == filename { title = clean(parts.dropFirst().joined(separator: " - ")) }
            } else if title.isEmpty {
                title = filename
            }
        }
        guard !title.isEmpty, !hash.isEmpty || !albumAudioId.isEmpty else { return nil }
        let album = string(raw["album_name"] ?? raw["albumname"] ?? raw["album"] ?? (raw["albuminfo"] as? [String: Any])?["name"])
        let cover = normalizeURL(
            string(raw["pic"] ?? raw["img"] ?? raw["image"] ?? raw["cover"] ?? raw["album_sizable_cover"] ?? raw["sizable_cover"] ?? trans["union_cover"])
                .replacingOccurrences(of: "{size}", with: "300")
        )
        let durRaw = double(raw["timelength"] ?? raw["time_length"] ?? raw["timelen"] ?? raw["duration"] ?? raw["interval"])
        let seconds = durRaw > 1000 ? durRaw / 1000.0 : durRaw
        return ProviderSong(
            id: stable,
            name: title,
            artists: artist.isEmpty ? clean(string(raw["h5_author_name"] ?? raw["authors"])) : artist,
            album: album,
            coverURL: URL(string: cover),
            duration: seconds,
            source: .kugou,
            kugouHash: hash,
            kugouAlbumAudioId: albumAudioId,
            kugouMixSongID: mixSongID.isEmpty ? nil : mixSongID,
            kugouAlbumId: string(raw["album_id"] ?? raw["albumid"] ?? raw["AlbumID"] ?? raw["albumId"]),
            kugouQualityHashes: qualityHashes.isEmpty ? nil : qualityHashes,
            fee: kugouVIPFee(raw)
        )
    }

    static func qualityHashes(raw: [String: Any], trans: [String: Any]) -> [String: String] {
        let values: [(String, String)] = [
            ("standard", string(raw["128hash"] ?? raw["hash"] ?? raw["Hash"] ?? raw["file_hash"] ?? raw["FileHash"] ?? trans["ogg_128_hash"])),
            ("exhigh", string(raw["320hash"] ?? raw["HQFileHash"] ?? raw["HQHash"] ?? trans["ogg_320_hash"])),
            ("lossless", string(raw["sqhash"] ?? raw["SQFileHash"] ?? raw["flac_hash"] ?? raw["SQHash"] ?? trans["sqhash"])),
            ("hires", string(raw["hrhash"] ?? raw["high_hash"] ?? raw["ResFileHash"] ?? raw["HiResHash"] ?? trans["high_hash"])),
        ]
        var result: [String: String] = [:]
        for (key, value) in values where !value.isEmpty {
            result[key] = value
        }
        return result
    }

    // MARK: - 文本与 JSON 小工具

    static func clean(_ value: String) -> String {
        value
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: #"\.(mp3|flac|m4a|aac|ogg|wav)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 付费/VIP 标记：显式 fee/pay_type 优先，其次 privilege ≥ 9，再次 VIP 布尔旗。

    static func kugouVIPFee(_ raw: [String: Any]) -> Int {
        let explicitKeys: Set<String> = [
            "fee", "feetype", "fee_type", "pay_type", "paytype", "paytype320",
            "pay_type_320", "pay_type_sq", "media_pay_type", "needpay", "need_pay"
        ]
        let boolKeys: Set<String> = [
            "vip", "isvip", "is_vip", "onlyvipplayable", "only_vip_playable",
            "viprequired", "vip_required", "needvip", "need_vip"
        ]
        var explicit = 0
        var privilege = 0
        var flag = false
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    let normalized = key
                        .replacingOccurrences(of: "_", with: "")
                        .replacingOccurrences(of: "-", with: "")
                        .lowercased()
                    let lower = key.lowercased()
                    if explicitKeys.contains(lower) || explicitKeys.contains(normalized) {
                        explicit = max(explicit, int(child))
                    }
                    if lower == "privilege" || lower == "media_privilege" || lower == "320privilege" || lower == "sqprivilege" {
                        privilege = max(privilege, int(child))
                    }
                    if boolKeys.contains(lower) || boolKeys.contains(normalized) {
                        if let bool = child as? Bool, bool { flag = true }
                        if int(child) > 0 { flag = true }
                        let text = string(child).lowercased()
                        if text == "true" || text.contains("vip") || text.contains("会员") { flag = true }
                    }
                    walk(child)
                }
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(raw)
        if explicit > 0 { return explicit }
        if privilege >= 9 { return 1 }
        if flag { return 1 }
        return 0
    }

    static func deepString(_ obj: Any, names: [String]) -> String {
        if let value = deepValue(obj, names: names), let array = value as? [Any] {
            return array.first.map { string($0) } ?? ""
        }
        return string(deepValue(obj, names: names))
    }

    static func deepInt(_ obj: Any, names: [String]) -> Int { int(deepValue(obj, names: names)) }

    /// 在嵌套 JSON 里找名字匹配的数组，返回其中最长的一组（行列表）。

    static func deepArrays(_ obj: Any, names: [String]) -> [[String: Any]] {
        var best: [[String: Any]] = []
        func walk(_ value: Any) {
            if let array = value as? [[String: Any]], array.count > best.count {
                best = array
            } else if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if names.contains(where: { $0.lowercased() == key.lowercased() }) {
                        walk(child)
                    }
                }
                if best.isEmpty {
                    dict.values.forEach(walk)
                }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(obj)
        return best
    }

    static func deepValue(_ obj: Any, names: [String]) -> Any? {
        let wanted = Set(names.map { $0.lowercased() })
        func walk(_ value: Any) -> Any? {
            if let dict = value as? [String: Any] {
                for (key, child) in dict where wanted.contains(key.lowercased()) {
                    return child
                }
                for child in dict.values {
                    if let found = walk(child) { return found }
                }
            } else if let array = value as? [Any] {
                for child in array {
                    if let found = walk(child) { return found }
                }
            }
            return nil
        }
        return walk(obj)
    }

    static func string(_ value: Any?) -> String {
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    static func int(_ value: Any?) -> Int {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) ?? 0 }
        return 0
    }

    static func double(_ value: Any?) -> Double {
        if let d = value as? Double { return d }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) ?? 0 }
        return 0
    }

    static func urlEncode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
    }

    static var browserUA: String {
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    }

    static func normalizeURL(_ value: String) -> String {
        if value.hasPrefix("//") { return "https:" + value }
        if value.hasPrefix("http://") { return "https://" + String(value.dropFirst("http://".count)) }
        return value
    }

    static func htmlDecode(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    static func javascriptArray(named name: String, in html: String) -> [[String: Any]]? {
        javascriptJSON(named: name, in: html, opening: "[", closing: "]") as? [[String: Any]]
    }

    /// 从 HTML 里抠 `name = {...}` / `name = [...]` 形式的内嵌 JSON：
    /// 按括号深度扫描，字符串内的括号不计。

    static func javascriptJSON(named name: String, in html: String, opening: Character, closing: Character) -> Any? {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\s*=\\s*" + NSRegularExpression.escapedPattern(for: String(opening))
        guard let startRange = html.range(of: pattern, options: .regularExpression),
              let openIndex = html[startRange.lowerBound..<startRange.upperBound].lastIndex(of: opening) else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var endIndex: String.Index?
        var index = openIndex
        while index < html.endIndex {
            let char = html[index]
            if inString {
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
            } else if char == "\"" {
                inString = true
            } else if char == opening {
                depth += 1
            } else if char == closing {
                depth -= 1
                if depth == 0 {
                    endIndex = html.index(after: index)
                    break
                }
            }
            index = html.index(after: index)
        }
        guard let endIndex else { return nil }
        let jsonText = String(html[openIndex..<endIndex])
        guard let data = jsonText.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func regexMatches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let nsrange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: nsrange).map { match in
            (0..<match.numberOfRanges).map { index in
                guard let range = Range(match.range(at: index), in: text) else { return "" }
                return String(text[range])
            }
        }
    }

    // MARK: - 关注的歌手

    /// 账号侧请求用的凭证：优先注入的歌单/播放凭证，否则用当前登录态。

    static func mapAlbumTrack(_ raw: [String: Any], albumID: String) -> ProviderSong? {
        guard let base = raw["base"] as? [String: Any], string(base["album_id"]) == albumID,
              let audio = raw["audio_info"] as? [String: Any] else { return nil }
        let album = raw["album_info"] as? [String: Any] ?? [:]
        var flat = raw
        flat["hash"] = audio["hash_128"] ?? audio["hash"]
        flat["320hash"] = audio["hash_320"]
        flat["sqhash"] = audio["hash_flac"]
        flat["hrhash"] = audio["hash_high"]
        flat["songname"] = base["audio_name"]
        flat["singername"] = base["author_name"]
        flat["album_audio_id"] = base["album_audio_id"]
        flat["album_id"] = albumID
        flat["album_name"] = album["album_name"]
        flat["pic"] = album["cover"]
        flat["duration"] = audio["duration"]
        return mapTrack(flat)
    }

    // MARK: - 评论

    static func parseComments(json: [String: Any], page: Int, songName: String) -> KugouCommentPage {
        let rows = Self.deepArrays(
            json,
            names: ["commentlist", "comments", "list", "comment", "hot_comment", "hot_comments"]
        )
        var seen = Set<Int>()
        let comments = rows.compactMap { raw -> ProviderSongComment? in
            let rawID = Self.string(raw["commentid"] ?? raw["comment_id"] ?? raw["id"] ?? raw["cid"])
            let content = Self.clean(Self.string(
                raw["content"] ?? raw["comment_content"] ?? raw["commentContent"] ?? raw["text"]
            ))
            guard !content.isEmpty else { return nil }
            let nickname = Self.clean(Self.string(
                raw["nick"] ?? raw["nickname"] ?? raw["username"] ?? raw["user_name"] ?? raw["author"]
            ))
            let avatar = Self.string(
                raw["avatarurl"] ?? raw["avatar_url"] ?? raw["avatar"] ?? raw["user_pic"] ?? raw["headurl"]
            )
            let timestamp = Self.double(
                raw["addtime"] ?? raw["add_time"] ?? raw["time"] ?? raw["timestamp"] ?? raw["created_at"]
            )
            let seconds = timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp
            let id = rawID.isEmpty ? abs(content.hashValue) : abs(rawID.hashValue)
            guard seen.insert(id).inserted else { return nil }
            return ProviderSongComment(
                id: id,
                content: content,
                nickname: nickname.isEmpty ? "酷狗用户" : nickname,
                avatarURL: avatar.isEmpty ? nil : URL(string: avatar),
                time: seconds > 0 ? Date(timeIntervalSince1970: seconds) : Date(),
                likedCount: Self.int(raw["praisenum"] ?? raw["like_count"] ?? raw["liked_count"] ?? raw["likes"]),
                isHot: page == 1
            )
        }
        let total = Self.deepInt(json, names: ["total", "commenttotal", "comment_total", "count"])
        return KugouCommentPage(comments: comments, total: total)
    }

    // MARK: - 最近播放 / 听歌排行 / 云盘

    static func mapAccountSong(_ raw: [String: Any]) -> ProviderSong? {
        var normalized = raw
        if raw["listen_count"] != nil, raw["songname"] == nil {
            let name = string(raw["name"]), artist = string(raw["singername"])
            let prefix = artist + " - "
            if !artist.isEmpty, name.hasPrefix(prefix) { normalized["songname"] = String(name.dropFirst(prefix.count)) }
        }
        if let album = raw["albuminfo"] as? [String: Any] { normalized["album_name"] = album["name"]; normalized["album_id"] = album["id"] }
        guard let song = mapTrack(normalized) else { return nil }
        let duration = (raw["duration"] ?? raw["timelen"]).map { double($0) / 1000 } ?? song.duration
        return ProviderSong(id: song.id, name: song.name, artists: song.artists, album: song.album, coverURL: song.coverURL,
            duration: duration, source: .kugou, kugouHash: song.kugouHash, kugouAlbumAudioId: song.kugouAlbumAudioId,
            kugouMixSongID: song.kugouMixSongID, kugouAlbumId: song.kugouAlbumId, kugouQualityHashes: song.kugouQualityHashes, fee: song.fee)
    }

    static func mapCloudSong(_ raw: [String: Any], ownerID: String) -> ProviderSong? {
        var row = raw
        let album = raw["album_info"] as? [String: Any] ?? [:]
        row["album_name"] = album["album_name"]; row["album_id"] = album["album_id"]
        row["sizable_cover"] = album["sizable_cover"]
        row["hash"] = raw["hash"] ?? raw["hash_std"]
        let name = string(raw["name"] ?? raw["audio_name"])
        let ext = (name as NSString).pathExtension.lowercased()
        row["name"] = ["mp3", "flac", "ape", "wav", "aac", "m4a", "ogg", "wma", "opus"].contains(ext) ? (name as NSString).deletingPathExtension : name
        if let authors = raw["authors"] as? [[String: Any]], !authors.isEmpty {
            row["singername"] = authors.map { string($0["author_name"]) }.filter { !$0.isEmpty }.joined(separator: " / ")
        }
        guard let song = mapAccountSong(row) else { return nil }
        return ProviderSong(id: song.id, name: song.name, artists: song.artists, album: song.album, coverURL: song.coverURL,
            duration: song.duration, source: .kugou, kugouHash: song.kugouHash, kugouAlbumAudioId: song.kugouAlbumAudioId,
            kugouAlbumId: song.kugouAlbumId, kugouCloud: .init(ownerID: ownerID, fileID: string(raw["kv_id"]),
                audioID: string(raw["audio_id"]), name: name, byteCount: Int64(string(raw["size"])) ?? 0))
    }

    // MARK: - 关注歌手

    /// `cryptoAesEncrypt`: key = MD5(random 16 lowercase), IV = key's last 16 chars, hex output.

    static func followEnvelope(_ object: [String: Any], tempKey: String) -> (params: String, key: String)? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        let key = tempKey.kgMD5Hex
        guard let encrypted = crypt(data, op: CCOperation(kCCEncrypt), key: Data(key.utf8),
                                    iv: Data(key.suffix(16).utf8), keySize: kCCKeySizeAES256) else { return nil }
        return (encrypted.kgHexString, tempKey)
    }

    // Uses the account's 3116 identity, matching the RSA key the payload is encrypted with.
}
