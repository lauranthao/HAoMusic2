// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗播放地址与歌词（音质档位回落、播放地址解析、歌词）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func songURL(song: ProviderSong, quality: ProviderAudioQuality? = nil) async throws -> String? {
        try await songURLResult(song: song, quality: quality)?.url
    }

    func songURL(hash: String, albumAudioId: String?, albumId: String?) async throws -> String? {
        var refusal: Error?
        return try await resolveSongURL(hashes: [hash], albumAudioId: albumAudioId, albumId: albumId, quality: ProviderAudioQuality.current, refusal: &refusal)?.url
    }

    /// 多档 hash 指向同一文件时视为“假分档”，调用方据此决定要不要补元数据。

    static func hasAliasedQualityHashes(_ hashes: [String: String]?) -> Bool {
        guard let hashes, hashes.count > 1 else { return false }
        return Set(hashes.values.map { $0.uppercased() }).count < hashes.count
    }

    /// 按 `kugouQualityHashes` 里 standard/exhigh/lossless/hires 的 hash
    /// 去重，返回这份元数据实际能提供的音质列表（供调用方比较
    /// 哪份酷狗元数据更完整）。

    static func metadataQualities(_ song: ProviderSong) -> [ProviderAudioQuality] {
        let hashes = song.kugouQualityHashes ?? [:]
        var result: [ProviderAudioQuality] = []
        var seen = Set<String>()
        for quality: ProviderAudioQuality in [.standard, .exhigh, .lossless, .hires] {
            let hash = (hashes[quality.rawValue] ?? (quality == .standard ? song.kugouHash : nil) ?? "").uppercased()
            if !hash.isEmpty, seen.insert(hash).inserted { result.append(quality) }
        }
        return result
    }

    /// 播放地址解析入口。只用歌曲自带的 hash/元数据；hash 过期时不
    /// 自动搜歌补全（搜歌是另腿的范围，补上后可在此接回）。

    func songURLResult(song: ProviderSong, quality: ProviderAudioQuality? = nil) async throws -> SongURLResult? {
        try await playback(song: song, quality: quality).result
    }

    /// 同 `songURLResult`，但没拿到地址时把拒绝原因也带回：
    /// 调用方拿它说明为什么播不了，而不是只说无法播放。
    /// 拿到地址时 refusal 为 nil —— 某档被拒、另一档给了地址不算拒绝。

    func playback(song: ProviderSong, quality: ProviderAudioQuality? = nil) async throws -> (result: SongURLResult?, refusal: Error?) {
        let requestedQuality = quality ?? ProviderAudioQuality.current
        let hashes = Self.qualityHashCandidates(primary: song.kugouHash, qualityHashes: song.kugouQualityHashes, quality: requestedQuality)
        guard !hashes.isEmpty else { return (nil, KugouPlaybackError.missingHash) }
        var refusal: Error?
        let result = try await resolveSongURLWithQualityFallback(hashes: hashes, albumAudioId: song.kugouAlbumAudioId, albumId: song.kugouAlbumId, quality: requestedQuality, refusal: &refusal)
        return (result, result == nil ? refusal : nil)
    }

    /// 从请求音质往下逐档试，拿到不低于当前档的就停；否则留最好的一档。

    func resolveSongURLWithQualityFallback(hashes: [String], albumAudioId: String?, albumId: String?, quality: ProviderAudioQuality, refusal: inout Error?) async throws -> SongURLResult? {
        let ranks = ProviderAudioQuality.allCases
        let requestedRank = ranks.firstIndex(of: quality) ?? 0
        let candidates: [ProviderAudioQuality] = [.hires, .lossless, .exhigh, .standard].filter {
            (ranks.firstIndex(of: $0) ?? 0) <= requestedRank
        }
        var best: SongURLResult?
        for candidate in candidates {
            guard let result = try await resolveSongURL(hashes: hashes, albumAudioId: albumAudioId, albumId: albumId, quality: candidate, refusal: &refusal) else { continue }
            let rank = result.quality.flatMap { ranks.firstIndex(of: $0) } ?? -1
            let previous = best?.quality.flatMap { ranks.firstIndex(of: $0) } ?? -1
            if best == nil || rank > previous { best = result }
            if rank >= (ranks.firstIndex(of: candidate) ?? 0) { return best }
        }
        return best
    }

    /// 三条取地址通道依次试：上游 v5/url → 旧 tracker v2 → 网页播放接口。
    /// 部分账号在移动端 tracker 返回 20006 时，网页接口仍能返回授权地址。
    /// 每条通道的拒绝原因都记进 refusal（第一次为准），取消异常继续上抛。

    func resolveSongURL(hashes: [String], albumAudioId: String?, albumId: String?, quality: ProviderAudioQuality, refusal: inout Error?) async throws -> SongURLResult? {
        let auth = KugouMusicAuth.shared
        // tracker/网页通道的空地址同样按业务码分类时用的登录状态，与
        // upstreamSongURLOnce 里从凭证取的 signedIn 同义。
        let signedIn = !auth.token.isEmpty
        let vipTypes = Self.vipTypeCandidates(auth.vipType)
        let ranks = ProviderAudioQuality.allCases
        let requestedRank = ranks.firstIndex(of: quality) ?? 0
        var best: SongURLResult?
        func consider(_ result: SongURLResult) -> Bool {
            let rank = result.quality.flatMap { ranks.firstIndex(of: $0) } ?? -1
            let previous = best?.quality.flatMap { ranks.firstIndex(of: $0) } ?? -1
            if best == nil || rank > previous { best = result }
            return rank >= requestedRank
        }
        for hash in hashes {
            try Task.checkCancellation()
            do {
                let latest = try await upstreamSongURLOnce(
                    hash: hash,
                    albumAudioId: albumAudioId,
                    albumId: albumId,
                    quality: quality,
                    refusal: &refusal
                )
                if let url = latest.url, !url.isEmpty {
                    if consider(SongURLResult(url: url, quality: latest.quality, title: latest.title)) { return best }
                }
            } catch {
                if error is CancellationError { throw error }
                if refusal == nil { refusal = error }
            }
            for vipType in vipTypes {
                do {
                    let result = try await songURLOnce(hash: hash, albumAudioId: albumAudioId, albumId: albumId, vipType: vipType)
                    if let url = result.url, !url.isEmpty {
                        if consider(SongURLResult(url: url, quality: result.quality)) { return best }
                    } else {
                        Self.classifyEmptyChannel(status: result.status, code: result.code, signedIn: signedIn, refusal: &refusal)
                    }
                } catch {
                    if error is CancellationError { throw error }
                    if refusal == nil { refusal = error }
                }
            }
            do {
                let web = try await songURLWebOnce(hash: hash, albumAudioId: albumAudioId, albumId: albumId)
                if let url = web.url, !url.isEmpty {
                    if consider(SongURLResult(url: url, quality: web.quality)) { return best }
                } else {
                    Self.classifyEmptyChannel(status: web.status, code: web.code, signedIn: signedIn, refusal: &refusal)
                }
            } catch {
                if error is CancellationError { throw error }
                if refusal == nil { refusal = error }
            }
        }
        return best
    }

    /// 从响应里取播放地址：只认 http(s) 且带 host 的。

    static func playbackURL(in response: [String: Any]) -> String {
        let file = response["data"] as? [String: Any] ?? response
        for key in ["play_url", "url", "src", "play_backup_url", "backup_url"] {
            let values = (file[key] as? [String]) ?? [string(file[key])]
            for value in values {
                guard let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { continue }
                return value
            }
        }
        return ""
    }

    /// 无损/高解析档要实测流的前几个字节验档位，不能只信服务端上报。

    func verifiedPlaybackQuality(url: String, reported: ProviderAudioQuality?, bitrate: Double? = nil,
                                         probeUnknown: Bool = false) async -> ProviderAudioQuality? {
        guard reported.map({ [.lossless, .hires].contains($0) }) ?? probeUnknown else { return reported }
        let verified = await AudioQualityCheck.remoteTier(url: url, session: session, bitrate: bitrate)
        return verified.flatMap { ProviderAudioQuality(rawValue: $0.rawValue) } ?? reported
    }

    static func flacQuality(header: Data) -> ProviderAudioQuality? {
        AudioQualityCheck.flacTier(header: header).flatMap { ProviderAudioQuality(rawValue: $0.rawValue) }
    }

    /// 读返回文件的编码，不读请求偏好：tracker 可能给这首歌/账号降档。

    static func playbackQuality(in response: [String: Any]) -> ProviderAudioQuality? {
        let file = response["data"] as? [String: Any] ?? response
        let format = string(file["extName"] ?? file["extname"] ?? file["format"] ?? file["audio_format"] ?? file["type"]).lowercased()
        let rate = double(file["bitRate"] ?? file["bitrate"] ?? file["bit_rate"])
        let bitrate = AudioQualityCheck.bitrateBPS(rate)
        let sampleRate = double(file["sampleRate"] ?? file["sample_rate"] ?? file["samplerate"])
        let bitDepth = int(file["bitDepth"] ?? file["bit_depth"] ?? file["bitdepth"])
        let reported = string(file["quality"] ?? file["audio_quality"]).lowercased()
        if AudioQualityCheck.isLossless(format) {
            let tier = AudioQualityCheck.losslessTier(sampleRate: sampleRate, bitDepth: bitDepth)
            return ProviderAudioQuality(rawValue: tier.rawValue)
        }
        if AudioQualityCheck.isLossy(format) || (bitrate ?? .infinity) <= 320_000 {
            let fallback: AudioQuality?
            switch reported {
            case "128", "standard": fallback = .standard
            case "320", "exhigh": fallback = .exhigh
            default: fallback = nil
            }
            return AudioQualityCheck.lossyTier(bitrate: bitrate, fallback: fallback).flatMap { ProviderAudioQuality(rawValue: $0.rawValue) }
        }
        switch reported {
        case "128", "standard": return .standard
        case "320", "exhigh": return .exhigh
        case "flac", "lossless", "sq": return .lossless
        default: return nil
        }
    }

    /// tracker/网页通道返回空地址时，同样用 `KugouPlaybackError.from` 把
    /// status/code 记进 refusal（第一次为准，first-wins 语义不变）。
    /// HTTP 未达（code -1）或 JSON 解析失败（code -2）不带业务信息，
    /// 不占 refusal 的位置，留给更有解释力的通道。

    static func classifyEmptyChannel(status: Int, code: Int, signedIn: Bool, refusal: inout Error?) {
        guard refusal == nil, code > 0 || status != 0 else { return }
        refusal = KugouPlaybackError.from(["status": status, "error_code": code], signedIn: signedIn)
    }

    /// 上游 v5/url 取地址：不依赖网页播放地址。已登录用 3116 概念版
    /// 身份（token 就是它签发的，标准版请求会回 20018），未登录用 1005。
    /// 有响应但没地址时按响应 JSON 分类，记进 refusal（第一次为准）；
    /// 请求抛错也记进 refusal；取消异常继续上抛。

    func upstreamSongURLOnce(
        hash: String,
        albumAudioId: String?,
        albumId: String?,
        quality requestedQuality: ProviderAudioQuality,
        refusal: inout Error?
    ) async throws -> (url: String?, quality: ProviderAudioQuality?, title: String?) {
        let credentials: [String: String]
        if let playbackCredentials { credentials = playbackCredentials }
        else {
            let auth = KugouMusicAuth.shared
            auth.prepareDevice()
            credentials = auth.exportedCredentials
        }
        let signedIn = credentials["token"]?.isEmpty == false
        let profiles = signedIn ? ["3116", "1005"] : ["1005"]
        var fallback: (url: String?, quality: ProviderAudioQuality?, title: String?)?
        let ranks = ProviderAudioQuality.allCases
        for profile in profiles {
            try Task.checkCancellation()
            let params = Self.playbackParameters(hash: hash, albumAudioId: albumAudioId, albumId: albumId,
                quality: requestedQuality, credentials: credentials, timestamp: Int(Date().timeIntervalSince1970), clientAppID: profile)
            let response: RawResponse
            do {
                response = try await request(
                    "/v5/url", baseURL: gateway, method: "GET", params: params, body: nil,
                    headers: ["x-router": "trackercdn.kugou.com", "User-Agent": androidUA,
                              "mid": params["mid"] ?? "-", "dfid": params["dfid"] ?? "-",
                              "clienttime": params["clienttime"] ?? "", "kg-rc": "1", "kg-thash": "5d816a0"]
                )
            } catch {
                if error is CancellationError { throw error }
                if refusal == nil { refusal = error }
                continue
            }
            let raw = Self.playbackURL(in: response.json)
            guard !raw.isEmpty else {
                if refusal == nil { refusal = KugouPlaybackError.from(response.json, signedIn: signedIn) }
                continue
            }
            let file = response.json["data"] as? [String: Any] ?? response.json
            let rawRate = Self.double(file["bitRate"] ?? file["bitrate"] ?? file["bit_rate"])
            let direct = AudioQualityCheck.bitrateBPS(rawRate)
            let reported = Self.playbackQuality(in: response.json)
            let served = await verifiedPlaybackQuality(url: raw, reported: reported, bitrate: direct,
                                                       probeUnknown: [.lossless, .hires].contains(requestedQuality))
            // HAo 的 AudioQualityOption 没有 unifiedTitle，标题暂不回填。
            let candidate = (url: Optional(raw), quality: served, title: nil as String?)
            let rank = served.flatMap { ranks.firstIndex(of: $0) } ?? -1
            if rank >= (ranks.firstIndex(of: requestedQuality) ?? 0) { return candidate }
            let previousRank = fallback?.quality.flatMap { ranks.firstIndex(of: $0) } ?? -1
            if fallback == nil || rank > previousRank { fallback = candidate }
        }
        return fallback ?? (nil, nil, nil)
    }

    /// v5/url 的请求参数。概念版与标准版用不同的 key 盐与签名盐。

    static func playbackParameters(hash: String, albumAudioId: String?, albumId: String?, quality: ProviderAudioQuality,
                                   credentials: [String: String], timestamp: Int, clientAppID: String? = nil) -> [String: String] {
        let userID = (credentials["userid"] ?? credentials["user_id"] ?? "").filter(\.isNumber)
        let token = credentials["token"] ?? ""
        let mid = credentials["KUGOU_API_MID"] ?? credentials["mid"] ?? "-"
        let fileHash = hash.lowercased()
        // QR 登录用概念版客户端，token 必须保持这个客户端身份；
        // 标准版请求对付费录音会回 20018。
        let concept = clientAppID.map { $0 == "3116" } ?? (!userID.isEmpty && !token.isEmpty)
        let playbackAppID = concept ? "3116" : "1005"
        // v5/url 每文件 key 盐（概念版 / 标准版各一）。
        let keySalt = concept ? "185672dd44712f60bb1736df5a377e82" : "57ae12eb6890223e355ccfcb74edf70d"
        let wireQuality: String
        switch quality {
        case .standard:
            wireQuality = "128"
        case .higher, .exhigh:
            wireQuality = "320"
        case .lossless:
            wireQuality = "flac"
        case .hires:
            wireQuality = "high"
        }

        var params: [String: String] = [
            "mid": mid, "dfid": credentials["dfid"] ?? credentials["DFID"] ?? "-",
            "uuid": "-", "clienttime": String(timestamp),
        ]
        if !userID.isEmpty && !token.isEmpty {
            params["userid"] = userID
            params["token"] = token
        }
        params["appid"] = playbackAppID
        params["album_id"] = albumId ?? "0"
        params["area_code"] = "1"
        params["hash"] = fileHash
        params["ssa_flag"] = "is_fromtrack"
        params["version"] = "11430"
        params["quality"] = wireQuality
        params["IsFreePart"] = "0"
        params["behavior"] = "play"
        params["pid"] = concept ? "411" : "2"
        params["pidversion"] = "3001"
        params["cmd"] = "26"
        params["page_id"] = concept ? "967177915" : "151369488"
        params["ppage_id"] = concept ? "356753938,823673182,967485191" : "463467626,350369493,788954147"
        params["cdnBackup"] = "1"
        params["module"] = ""
        params["clientver"] = "11430"
        params["key"] = "\(fileHash)\(keySalt)\(playbackAppID)\(mid)\(userID.isEmpty ? "0" : userID)".kgMD5Hex
        params["album_audio_id"] = albumAudioId.flatMap { Int64($0) }.map(String.init) ?? "0"

        // v5 既要每文件 key，也要 Android 请求签名（不是 notSignature 那套）。
        let salt = concept ? "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA" : "OIlwieks28dk2k092lksi2UIkp"
        let signingText = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        params["signature"] = "\(salt)\(signingText)\(salt)".kgMD5Hex
        return params
    }

    /// 网页播放通道。

    func songURLWebOnce(hash: String, albumAudioId: String?, albumId: String?) async throws -> (url: String?, status: Int, code: Int, quality: ProviderAudioQuality?) {
        let auth = KugouMusicAuth.shared
        var components = URLComponents(string: "https://wwwapi.kugou.com/yy/index.php")!
        var params: [String: String] = [
            "r": "play/getdata",
            "hash": hash.uppercased(),
            "appid": "1014",
            "platid": "4",
            "mid": auth.mid,
            "dfid": auth.dfid,
            "userid": auth.userId.isEmpty ? "0" : auth.userId,
            "token": auth.token,
        ]
        if let albumId, !albumId.isEmpty { params["album_id"] = albumId }
        if let albumAudioId, !albumAudioId.isEmpty { params["album_audio_id"] = albumAudioId }
        components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { return (nil, 0, -1, nil) }
        var request = URLRequest(url: url)
        request.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        request.setValue(auth.cookieHeader, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return (nil, 0, -1, nil) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = Self.deepInt(json, names: ["status", "result"])
        let code = Self.deepInt(json, names: ["error_code", "errcode", "code"])
        let raw = Self.playbackURL(in: json)
        let quality = raw.isEmpty ? nil : await verifiedPlaybackQuality(url: raw, reported: Self.playbackQuality(in: json))
        return (raw.isEmpty ? nil : raw, status, code, quality)
    }

    /// 旧 tracker v2 播放地址（会员档按 vipType 各试一次）。

    func songURLOnce(hash: String, albumAudioId: String?, albumId: String?, vipType: Int) async throws -> (url: String?, status: Int, code: Int, quality: ProviderAudioQuality?) {
        let auth = KugouMusicAuth.shared
        let h = hash.uppercased()
        var comps = URLComponents(string: "https://trackercdn.kugou.com/i/v2/")!
        var params: [String: String] = [
            "cmd": "26",
            "hash": h,
            "behavior": "play",
            "appid": appid,
            "pid": "2",
            "mid": auth.mid,
            "userid": auth.userId.isEmpty ? "0" : auth.userId,
            "version": clientver,
            "vipType": "\(vipType)",
            "token": auth.token.isEmpty ? "0" : auth.token,
            "key": "\(h)\(playSalt)\(appid)\(auth.mid)\(auth.userId.isEmpty ? "0" : auth.userId)".kgMD5Hex,
        ]
        if let albumAudioId, !albumAudioId.isEmpty { params["album_audio_id"] = albumAudioId }
        if let albumId, !albumId.isEmpty { params["album_id"] = albumId }
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { return (nil, 0, -1, nil) }
        var request = URLRequest(url: url)
        request.setValue(androidUA, forHTTPHeaderField: "User-Agent")
        request.setValue(auth.cookieHeader, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return (nil, 0, -1, nil) }
        var text = String(data: data, encoding: .utf8) ?? ""
        text = text.replacingOccurrences(of: "<!--KG_TAG_RES_START-->", with: "").replacingOccurrences(of: "<!--KG_TAG_RES_END-->", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return (nil, 0, -2, nil) }
        let status = Self.deepInt(json, names: ["status"])
        let code = Self.deepInt(json, names: ["error_code", "errcode", "code"])
        let raw = Self.playbackURL(in: json)
        let quality = raw.isEmpty ? nil : await verifiedPlaybackQuality(url: raw, reported: Self.playbackQuality(in: json))
        return (raw.isEmpty ? nil : raw, status, code, quality)
    }

    /// 按请求音质排候选 hash：先本档，再低档兜底，最后把 primary 补上。

    static func qualityHashCandidates(primary: String?, qualityHashes: [String: String]?, quality requestedQuality: ProviderAudioQuality? = nil) -> [String] {
        let requested = requestedQuality ?? ProviderAudioQuality.current
        let order: [String]
        switch requested {
        case .hires:
            order = ["hires", "lossless", "exhigh", "standard"]
        case .lossless:
            order = ["lossless", "exhigh", "standard"]
        case .exhigh, .higher:
            order = ["exhigh", "standard"]
        case .standard:
            order = ["standard"]
        }
        var seen = Set<String>()
        var result: [String] = []
        func append(_ value: String?) {
            let hash = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !hash.isEmpty, !seen.contains(hash) else { return }
            seen.insert(hash)
            result.append(hash)
        }
        for key in order { append(qualityHashes?[key]) }
        append(primary)
        ["hires", "lossless", "exhigh", "standard"].forEach { append(qualityHashes?[$0]) }
        return result
    }

    static func vipTypeCandidates(_ vipType: Int) -> [Int] {
        let values = vipType > 0 ? [vipType, 0] : [0]
        var seen = Set<Int>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - 歌词

    /// 歌词：按档位 hash 逐个试，拿不到再按歌名 + 歌手搜。

    func lyric(song: ProviderSong) async -> String {
        let hashes = Self.qualityHashCandidates(primary: song.kugouHash, qualityHashes: song.kugouQualityHashes, quality: .standard)
        for hash in hashes {
            let result = await lyric(hash: hash, duration: song.duration, albumAudioID: song.kugouAlbumAudioId)
            if !result.isEmpty { return result }
        }
        return await lyric(hash: "", duration: song.duration, albumAudioID: song.kugouAlbumAudioId,
                           keyword: "\(song.name) \(song.artists)")
    }

    func lyric(hash: String, duration: TimeInterval, albumAudioID: String? = nil, keyword: String = "") async -> String {
        guard !hash.isEmpty || !keyword.isEmpty || albumAudioID?.isEmpty == false else { return "" }
        for path in ["/v1/search", "/search"] {
            var search = URLComponents(string: "https://lyrics.kugou.com\(path)")!
            search.queryItems = [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "man", value: "no"),
                URLQueryItem(name: "client", value: "android"),
                URLQueryItem(name: "appid", value: upstreamAppID),
                URLQueryItem(name: "clientver", value: upstreamClientVersion),
                URLQueryItem(name: "hash", value: hash.uppercased()),
                URLQueryItem(name: "album_audio_id", value: albumAudioID ?? "0"),
                URLQueryItem(name: "keyword", value: keyword),
                URLQueryItem(name: "duration", value: "\(Int(duration * 1000))"),
                URLQueryItem(name: "lrctxt", value: "1"),
            ]
            guard let searchURL = search.url,
                  let json = try? await getJSON(searchURL, ua: androidUA) else { continue }
            let candidates = (json["candidates"] as? [[String: Any]]) ??
                ((json["data"] as? [String: Any])?["candidates"] as? [[String: Any]]) ?? []
            for candidate in candidates.prefix(5) {
                guard let id = candidate["id"], let key = candidate["accesskey"] else { continue }
                var download = URLComponents(string: "https://lyrics.kugou.com/download")!
                download.queryItems = [
                    URLQueryItem(name: "ver", value: "1"),
                    URLQueryItem(name: "client", value: "android"),
                    URLQueryItem(name: "id", value: "\(id)"),
                    URLQueryItem(name: "accesskey", value: "\(key)"),
                    URLQueryItem(name: "fmt", value: "lrc"),
                    URLQueryItem(name: "charset", value: "utf8"),
                ]
                guard let downloadURL = download.url,
                      let result = try? await getJSON(downloadURL, ua: androidUA),
                      let content = result["content"] as? String,
                      let data = Data(base64Encoded: content, options: .ignoreUnknownCharacters),
                      let text = String(data: data, encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                return text
            }
        }
        return ""
    }

    // MARK: - 请求封装
}
