// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 播放地址与歌词（vkey、地址探测、码率、歌词）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    func songURL(songmid: String, mediaMid: String? = nil, br: String) async throws -> String? {
        let qqAuth = currentAuth
        let resolvedMediaMid = await resolveMediaMid(songmid: songmid, provided: mediaMid, qqAuth: qqAuth)
        return try await vkeyResource(songmid: songmid, mediaMid: resolvedMediaMid, br: br, qqAuth: qqAuth).resource?.url
    }

    func songURL(
        songmid: String,
        mediaMid: String? = nil,
        quality: ProviderAudioQuality = .current
    ) async throws -> String? {
        try await songURLResult(songmid: songmid, mediaMid: mediaMid, quality: quality)?.url
    }

    /// 由高到低的降档顺序；同一 BR 只出现一次。

    static func fallbackBRs(preferred: String) -> [String] {
        var seen = Set<String>()
        return [preferred, "F000", "M800", "M500", "C400"].filter { seen.insert($0).inserted }
    }

    /// 返回 QQ 实际命中的 BR，供播放器在 AVPlayer 真正失败时继续向下切换。

    func songURLResult(
        songmid: String,
        mediaMid: String? = nil,
        quality: ProviderAudioQuality = .current
    ) async throws -> SongURLResult? {
        try await playback(songmid: songmid, mediaMid: mediaMid, quality: quality).result
    }

    /// 和 `songURLResult` 一样，但没拿到地址时同时给出 QQ 拒绝的具体原因。

    func playback(
        songmid: String,
        mediaMid: String? = nil,
        quality: ProviderAudioQuality = .current
    ) async throws -> (result: SongURLResult?, refusal: QQPlaybackError?) {
        let first = try await playbackOnce(songmid: songmid, mediaMid: mediaMid, quality: quality)
        guard first.result == nil, first.loginIgnored else { return (first.result, first.refusal) }
        // 没回显账号只是线索：先用只读接口确认登录状态再下结论，别把没权限误报成登录失效。
        var reason = first.refusal
        if first.refusal == .loginUnrecognized {
            // Only the transport is captured, never the API object itself:
            // the check runs as a @Sendable closure, and the API class is
            // not Sendable.
            let transport = collections
            switch await loginValidity.value(for: currentAuth.collectionCredential, check: { credential in
                await Self.sessionValidity(transport: transport, credential: credential)
            }) {
            case .valid: return (nil, .needsMembership)
            case .invalid: reason = .loginExpired
            default: return (nil, first.refusal)
            }
        }
        // 凭证失效后 QQ 会把请求当未登录处理、会员歌曲全被拒：续期一次再试。
        guard await renewPlaybackLogin() else { return (nil, reason) }
        let second = try await playbackOnce(songmid: songmid, mediaMid: mediaMid, quality: quality)
        return (second.result, second.refusal)
    }

    /// 只续期当前账号：别的客户端拿的是同一份凭证的副本，续期会让正在用的登录失效。

    func renewPlaybackLogin() async -> Bool {
        guard authentication == nil else { return false }
        return await QQMusicAuth.shared.refreshCredentialForPlayback(api: self)
    }

    func playbackOnce(
        songmid: String,
        mediaMid: String?,
        quality: ProviderAudioQuality
    ) async throws -> (result: SongURLResult?, refusal: QQPlaybackError?, loginIgnored: Bool) {
        let qqAuth = currentAuth
        // 详情给出 media_mid 和各档文件大小。缺 media_mid 时也别先等详情：
        // 详情一来一回就挡在第一档 vkey 前面（实测约一个往返），而第一档
        // vkey 不用等它——songmid 本身就能当 media_mid 用（详情为空时的
        // 老回落就是这么做的）。详情改成与第一档 vkey 并行跑：第一档按
        // songmid 请求，第二档起再按详情的 media_mid，并仍用详情跳过后面
        // 明确没有文件的档位。代价只有一个：第一档的跳过检查没了——详情
        // 会证明没有文件的档，现在要花一次 vkey 调用才知道；vkey 对无文
        // 件档的拒绝答复很快，和详情一来一回差不多，常见情形（首选档有
        // 文件）净省一个往返。已有 media_mid 时和原来一样并行。
        let providedMid = mediaMid?.isEmpty == false ? mediaMid : nil
        var detail: QQSongPlaybackDetail?
        var pendingDetail: Task<QQSongPlaybackDetail?, Never>?
        pendingDetail = Task { await self.songDetail(songmid: songmid, qqAuth: qqAuth) }
        var resolvedMediaMid = providedMid ?? songmid
        var attemptedBRs: [String] = []
        var best: SongURLResult?
        var refusal: QQPlaybackError?
        var loginIgnored = false
        var lastError: Error?
        var failures = 0
        for br in Self.fallbackBRs(preferred: Self.qqBR(for: quality)) {
            if !attemptedBRs.isEmpty, let task = pendingDetail {
                detail = await task.value
                pendingDetail = nil
                // 详情可能带回与 songmid 不同的 media_mid；后面的档位用真的。
                resolvedMediaMid = providedMid ?? detail?.mediaMid ?? songmid
            }
            if detail?.definitelyLacks(br: br) == true { continue }
            attemptedBRs.append(br)
            let answer: VkeyAnswer
            do {
                answer = try await vkeyResource(songmid: songmid, mediaMid: resolvedMediaMid, br: br, qqAuth: qqAuth)
            } catch is CancellationError {
                pendingDetail?.cancel()
                throw CancellationError()
            } catch {
                // 一档超时不代表其他档也失败；连续两次失败才说明网络本身不通。
                lastError = error
                failures += 1
                if failures >= 2 { break }
                continue
            }
            guard let resource = answer.resource else {
                refusal = QQPlaybackError.moreTelling(refusal, answer.refusal)
                loginIgnored = loginIgnored || answer.loginIgnored
                continue
            }
            try Task.checkCancellation()
            let result = SongURLResult(url: resource.url, br: br, attemptedBRs: attemptedBRs,
                                       title: resource.title, verifiedQuality: resource.verifiedQuality)
            let rank = result.quality.flatMap { AudioQuality.allCases.firstIndex(of: $0) } ?? -1
            let bestRank = best?.quality.flatMap { AudioQuality.allCases.firstIndex(of: $0) } ?? -1
            if best == nil || rank > bestRank { best = result }
            switch br {
            case "RS01" where result.quality != .hires: continue
            case "F000" where result.quality != .lossless && result.quality != .hires: continue
            default:
                pendingDetail?.cancel()
                return (best, nil, false)
            }
        }
        pendingDetail?.cancel()
        if best == nil, refusal == nil, let lastError { throw lastError }
        return (best, best == nil ? refusal : nil, loginIgnored)
    }

    /// 兼容旧调用方：使用当前官方播放音质。

    func songURL(songmid: String, mediaMid: String? = nil) async throws -> String? {
        try await songURL(songmid: songmid, mediaMid: mediaMid, quality: .current)
    }

    /// QQ detail supplies byte counts and integral duration, not numeric bitrate.

    func averageBitrates(songmid: String) async throws -> [String: Double] {
        guard let detail = await songDetail(songmid: songmid, qqAuth: currentAuth),
              let duration = detail.duration, duration > 0 else { return [:] }
        return Self.averageBitrates(file: detail.fileSizes.mapValues { NSNumber(value: $0) }, duration: duration)
    }

    static func averageBitrates(file: [String: Any], duration: Double) -> [String: Double] {
        guard duration.isFinite, duration > 0 else { return [:] }
        var result: [String: Double] = [:]
        for (prefix, field) in [("M500", "size_128mp3"), ("M800", "size_320mp3"), ("F000", "size_flac"), ("RS01", "size_hires")] {
            if let bytes = file[field] as? NSNumber, bytes.doubleValue > 0 {
                result[prefix] = AudioQualityOption.estimatedBitrate(byteCount: bytes.doubleValue, durationSeconds: duration)
            }
        }
        return result
    }

    /// 单曲详情（media_mid、时长、各档文件大小），30 分钟内复用；播放、音质菜单、码率估算共用一次请求。

    func songDetail(songmid: String, qqAuth: QQMusicAuth) async -> QQSongPlaybackDetail? {
        let uin = qqAuth.isLoggedIn ? qqAuth.uin : "0"
        let cookie = qqAuth.isLoggedIn ? qqAuth.cookieHeader : ""
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": uin],
            "songinfo": [
                "module": "music.pf_song_detail_svr",
                "method": "get_song_detail_yqq",
                "param": ["song_mid": songmid],
            ],
        ]
        let detail = try? await detailCache.value(for: "\(uin)|\(songmid)", ttl: { $0 == nil ? nil : 30 * 60 }) { [self] in
            guard let json = try? await musicu(payload, cookie: cookie),
                  let block = json["songinfo"] as? [String: Any],
                  let data = block["data"] as? [String: Any],
                  let track = data["track_info"] as? [String: Any] else { return nil }
            return QQSongPlaybackDetail(trackInfo: track)
        }
        return detail ?? nil
    }

    /// 搜索接口经常不返回 file.media_mid；独家 VIP 歌曲的 media_mid 又常与 songmid 不同，必须补拉详情。

    func resolveMediaMid(songmid: String, provided: String?, qqAuth: QQMusicAuth) async -> String {
        if let provided, !provided.isEmpty { return provided }
        return await songDetail(songmid: songmid, qqAuth: qqAuth)?.mediaMid ?? songmid
    }

    /// 同一账号、同一首、同一档的 vkey 结果短时复用，并发调用共享同一次请求。

    func vkeyResource(songmid: String, mediaMid: String, br: String, qqAuth: QQMusicAuth) async throws -> VkeyAnswer {
        let uin = qqAuth.isLoggedIn ? qqAuth.uin : "0"
        let loginKey = qqAuth.isLoggedIn ? qqAuth.loginKey : ""
        let key = "\(uin)|\(loginKey.hashValue)|\(songmid)|\(mediaMid)|\(br)"
        let answer = try await vkeyCache.value(for: key, ttl: { answer in
            guard let resource = answer.resource else {
                // 只有 QQ 明确拒绝才短时记住；网络没连上、响应异常时下次重新请求。
                return answer.refusal?.isDefinite == true ? Self.emptyVkeyLifetime : nil
            }
            return resource.verified ? Self.verifiedVkeyLifetime : nil
        }) { [self] in
            try await vkeyResult(songmid: songmid, mediaMid: mediaMid, br: br, uin: uin,
                                 loginKey: loginKey, guid: Self.deviceGuid, qqAuth: qqAuth)
        }
        try Task.checkCancellation()
        return answer
    }

    /// 只清失败那首歌的 vkey 条目（缓存 key 是
    /// `uin|loginKeyHash|songmid|mediaMid|br`，第三段就是 songmid），
    /// 其他歌的缓存不动。节点偏好是全歌共享的，一首歌失败不能证明
    /// 节点有问题，所以这里不忘掉它。

    func discardPlaybackAddresses(songmid: String) {
        Task {
            await vkeyCache.remove { key in
                let parts = key.split(separator: "|", omittingEmptySubsequences: false)
                return parts.count == 5 && String(parts[2]) == songmid
            }
        }
    }

    /// 单次 vkey 请求（GET musicu.fcg，data 参数格式与 wp_MusicApi 完全一致）

    func vkeyResult(songmid: String, mediaMid: String?, br: String, uin: String, loginKey: String, guid: String, qqAuth: QQMusicAuth) async throws -> VkeyAnswer {
        // 音质与扩展名：M500/M800 为 mp3，F000（无损）为 flac
        let ext: String
        if br.hasPrefix("F") || br == "RS01" {
            ext = "flac"
        } else if br.hasPrefix("C") {
            ext = "m4a"
        } else {
            ext = "mp3"
        }
        let preferredMid = (mediaMid?.isEmpty == false ? mediaMid : nil) ?? songmid
        // QQ 官方 Web 格式为 prefix + songmid + media_mid；其余格式用于兼容不同年代接口。
        var filenames = [
            "\(br)\(songmid)\(preferredMid).\(ext)",
            "\(br)\(preferredMid).\(ext)",
            "\(br)\(songmid)\(songmid).\(ext)",
            "\(br)\(songmid).\(ext)",
        ]
        var seenFilenames = Set<String>()
        filenames = filenames.filter { seenFilenames.insert($0).inserted }
        let param: [String: Any] = [
            "filename": filenames,
            "guid": guid,
            "songmid": Array(repeating: songmid, count: filenames.count),
            "songtype": Array(repeating: 0, count: filenames.count),
            "uin": uin,
            "loginflag": qqAuth.isLoggedIn ? 1 : 0,
            "platform": "20",
        ]
        var comm: [String: Any] = [
            "uin": Int(uin) ?? 0,
            "format": "json",
            "ct": loginKey.isEmpty ? 24 : 19,
            "cv": 0,
            "g_tk": qqAuth.gtk,
        ]
        if !loginKey.isEmpty { comm["authst"] = loginKey }
        let payload: [String: Any] = [
            "comm": comm,
            "req": [
                "module": "CDN.SrfCdnDispatchServer",
                "method": "GetCdnDispatch",
                "param": ["guid": guid, "calltype": 0, "userip": ""],
            ],
            "req_0": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": param,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let dataString = String(data: data, encoding: .utf8),
              var comps = URLComponents(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return .init(refusal: .invalidResponse) }
        comps.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "data", value: dataString),
        ]
        guard let url = comps.url else { return .init(refusal: .invalidResponse) }
        var request = URLRequest(url: url)
        // vkey 是播放前的关键一步：与 musicu 其他接口一样用短超时，挂起时尽快交给降档或重试。
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue(qqAuth.isLoggedIn ? qqAuth.cookieHeader : "uin=0; qqmusic_fromtag=66", forHTTPHeaderField: "Cookie")
        let (responseData, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { return .init(refusal: .http(status)) }
        let loggedIn = qqAuth.isLoggedIn
        guard let json = parseJSON(responseData) else { return .init(refusal: .invalidResponse) }
        let req = json["req_0"] as? [String: Any]
        for code in [Self.integerValue(json["code"]), Self.integerValue(req?["code"])] where code != 0 {
            let expired = QQMusicSessionError.isExpiredCode(code)
            return .init(refusal: expired && loggedIn ? .loginExpired : .refused(code), loginIgnored: expired && loggedIn)
        }
        guard let reqData = req?["data"] as? [String: Any],
              let infos = reqData["midurlinfo"] as? [[String: Any]] else { return .init(refusal: .invalidResponse) }
        let playableInfos = infos.filter { ($0["purl"] as? String)?.isEmpty == false }
        guard !playableInfos.isEmpty else {
            let code = infos.lazy.map { Self.integerValue($0["result"]) }.first { $0 != 0 } ?? 0
            // 登录有效时 data.uin 会回显账号；带了凭证却为空，说明凭证没有被接受。
            let echoed = reqData["uin"].map { ($0 as? String) ?? String(Self.integerValue($0)) }
            let ignored = loggedIn && !loginKey.isEmpty && (echoed == "" || echoed == "0")
            return .init(refusal: .from(code: code, loggedIn: loggedIn, loginIgnored: ignored), loginIgnored: ignored)
        }
        let sips = reqData["sip"] as? [String] ?? []
        let checksQuality = ["RS01", "F000"].contains(br)
        func verifiedResource(_ candidate: ProbeCandidate, _ probe: AudioProbe) async -> VkeyResource {
            var tier: AudioQuality?
            if checksQuality {
                tier = AudioQualityCheck.tier(header: probe.header, mimeType: probe.mimeType)
                // 探测没带回足够的文件头时再单独读一次，保持原来的无损/Hi-Res 校验。
                if tier == nil, probe.header.count < 42 {
                    tier = await AudioQualityCheck.remoteTier(url: candidate.address, session: session)
                }
            }
            if let base = candidate.base { streamHost.remember(base) }
            return VkeyResource(url: candidate.address, title: candidate.title, verified: true, verifiedQuality: tier)
        }
        // 所有文件名 × 所有节点一起探测，任意一个确认可播就用它。
        var candidates: [ProbeCandidate] = []
        let cdnBases = slowHosts.excluding(Self.qqCDNBases(from: sips))
        for info in playableInfos {
            guard let purl = info["purl"] as? String, !purl.isEmpty else { continue }
            let title = (info["quality_name"] ?? info["qualityName"] ?? reqData["quality_name"] ?? reqData["qualityName"]) as? String
            if purl.hasPrefix("http") {
                if let url = URL(string: purl) { candidates.append(.init(base: nil, address: purl, url: url, title: title)) }
                continue
            }
            let suffix = purl.hasPrefix("/") ? String(purl.dropFirst()) : purl
            for base in cdnBases {
                let address = base + suffix
                if let url = URL(string: address) { candidates.append(.init(base: base, address: address, url: url, title: title)) }
            }
        }
        guard !candidates.isEmpty else { return .init(refusal: .invalidResponse) }
        // 30 分钟内验证过的节点先单独试，命中就只花这几次探测。
        var remaining = candidates
        var outcomes: [ProbeOutcome] = []
        if let remembered = streamHost.current, candidates.contains(where: { $0.base == remembered }) {
            let first = candidates.filter { $0.base == remembered }
            remaining = candidates.filter { $0.base != remembered }
            let race = await raceProbes(first)
            if let winner = race.winner { return .init(resource: await verifiedResource(winner.candidate, winner.probe)) }
            streamHost.forget(remembered)
            outcomes += race.outcomes
        }
        let race = await raceProbes(remaining)
        if let winner = race.winner { return .init(resource: await verifiedResource(winner.candidate, winner.probe)) }
        outcomes += race.outcomes
        // vkey 会给出假链接：某个文件名被多个节点明确拒绝（或所有答复都是拒绝）才算不存在。
        // 只有一个节点拒绝、其余还没答复时不能下结论，弱网下会把可播的歌误判为不可播。
        let refused = Self.refusedFiles(outcomes, candidates: candidates)
        guard let fallback = candidates.first(where: { !refused.contains($0.file) }) else {
            return .init(refusal: .fileMissing)
        }
        // 收紧：只有全部探测都是超时（没有任何节点明确拒绝、且每个有答复的
        // 探测都是超时）时，才把未经验证的地址交给播放器继续验证，并记
        // 一条诊断。部分拒绝+部分超时、TLS 失败、Range 不支持等未定论
        // 不再放行：本档记一次未定论，由降档链继续试下一档。
        let allTimedOut = !outcomes.isEmpty && outcomes.allSatisfy { $0.kind == .indeterminate && $0.timedOut }
        guard allTimedOut else {
            return .init(refusal: .invalidResponse)
        }
        Self.log.notice("QQ vkey: all probes timed out for br=\(br, privacy: .public); handing unverified address to player")
        return .init(resource: VkeyResource(url: fallback.address, title: fallback.title, verified: false, verifiedQuality: nil))
    }

    static func refusedFiles(_ outcomes: [ProbeOutcome], candidates: [ProbeCandidate]) -> Set<String> {
        var refusals: [String: Int] = [:]
        for outcome in outcomes where outcome.kind == .forbidden { refusals[outcome.candidate.file, default: 0] += 1 }
        let hosts = Dictionary(grouping: candidates, by: \.file).mapValues(\.count)
        return Set(refusals.filter { $0.value >= min(2, hosts[$0.key] ?? 1) }.keys)
    }

    func raceProbes(_ candidates: [ProbeCandidate]) async
        -> (winner: (candidate: ProbeCandidate, probe: AudioProbe)?, outcomes: [ProbeOutcome]) {
        guard !candidates.isEmpty else { return (nil, []) }
        enum Event: Sendable { case probe(Int, AudioProbe), deadline }
        let grace = UInt64(Self.probeGraceAfterRefusal * 1_000_000_000)
        return await withTaskGroup(of: Event.self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { .probe(index, await self.probeAudioURL(candidate.url)) }
            }
            var outcomes: [ProbeOutcome] = []
            var answered = Set<Int>()
            var deadlineArmed = false
            for await event in group {
                switch event {
                case .deadline:
                    group.cancelAll()
                    let stalled = candidates.indices.filter { !answered.contains($0) }.compactMap { candidates[$0].base }
                    slowHosts.mark(stalled)
                    return (nil, outcomes)
                case .probe(let index, let probe):
                    answered.insert(index)
                    if probe.kind == .playable {
                        group.cancelAll()
                        return ((candidates[index], probe), outcomes)
                    }
                    outcomes.append(ProbeOutcome(candidate: candidates[index], kind: probe.kind, timedOut: probe.timedOut))
                    if answered.count == candidates.count {
                        group.cancelAll()
                        return (nil, outcomes)
                    }
                    if probe.kind == .forbidden, !deadlineArmed,
                       Self.refusedFiles(outcomes, candidates: candidates) == Set(candidates.map(\.file)) {
                        deadlineArmed = true
                        group.addTask {
                            try? await Task.sleep(nanoseconds: grace)
                            return .deadline
                        }
                    }
                }
            }
            return (nil, outcomes)
        }
    }

    /// 在交给 AVPlayer 前验证 CDN，避免 purl 非空但实际 404 的假成功地址。
    /// 读到的文件头同时用于判断 FLAC 实际音质，省掉一次单独的音质请求。

    func probeAudioURL(_ url: URL) async -> AudioProbe {
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        // 播放器本身不带 Cookie，探测也不带，保证探测到的就是播放时的结果。
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // 超时、TLS/CDN 节点暂时不支持 Range 等情况不能证明会员地址失效，
            // 交给 AVPlayer 继续尝试，避免把有效地址错误降级到最低音质。
            // 但只有“超时”才记 timedOut：vkeyResult 只在全部探测都超时
            // 时才放行未验证地址。
            return AudioProbe(kind: .indeterminate, timedOut: error.code == .timedOut)
        } catch {
            return AudioProbe(kind: .indeterminate)
        }
        guard let http = response as? HTTPURLResponse else {
            return AudioProbe(kind: .indeterminate)
        }
        if [403, 404, 410, 451].contains(http.statusCode) {
            return AudioProbe(kind: .forbidden)
        }
        guard http.statusCode == 200 || http.statusCode == 206, !data.isEmpty else {
            return AudioProbe(kind: .indeterminate)
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/html") || contentType.contains("application/json") {
            return AudioProbe(kind: .forbidden)
        }
        return AudioProbe(kind: .playable, header: data.prefix(2048), mimeType: http.mimeType)
    }

    /// 固定设备 GUID（持久化）：vkey 与 guid 强相关，随机 guid 会导致播放地址失效

    static var deviceGuid: String {
        let key = "beans.qqmusic.guid.v1"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let guid = String(format: "%09d", Int.random(in: 100000000...999999999))
        UserDefaults.standard.set(guid, forKey: key)
        return guid
    }

    static func qqBR(for quality: ProviderAudioQuality) -> String {
        switch quality {
        case .standard: return "M500"
        case .higher, .exhigh: return "M800"
        case .lossless: return "F000"
        case .hires: return "RS01"
        }
    }

    /// QQ 返回的 SIP 可能只包含当前分配到的节点。保留官方节点的同时补充
    /// 常见备用 CDN，避免会员地址只落到一个临时失效节点。

    static func qqCDNBases(from sips: [String]) -> [String] {
        let fallbacks = [
            "https://isure.stream.qqmusic.qq.com/",
            "https://dl.stream.qqmusic.qq.com/",
            "https://ws.stream.qqmusic.qq.com/",
            "https://streamoc.music.tc.qq.com/",
        ]
        var result: [String] = []
        var seen = Set<String>()
        for raw in sips + fallbacks {
            var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { continue }
            if !base.hasPrefix("http://") && !base.hasPrefix("https://") {
                base = "https://" + base
            }
            // 域名节点统一走 HTTPS；按 IP 下发的节点证书对不上，只能用 HTTP。
            if base.hasPrefix("http://"), let host = URL(string: base)?.host,
               !host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) {
                base = "https://" + base.dropFirst("http://".count)
            }
            if !base.hasSuffix("/") {
                base += "/"
            }
            let key = base.lowercased()
            if seen.insert(key).inserted {
                result.append(base)
            }
        }
        return result
    }

    /// QQ 音乐歌词（LRC 文本）

    func lyric(songmid: String) async throws -> (original: String?, translation: String?) {
        guard let mid = songmid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return (nil, nil) }
        let url = "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=\(mid)&format=json&nobase64=1&g_tk=5381"
        let json = try await get(url, referer: "https://y.qq.com/portal/player.html")
        let original = json["lyric"] as? String
        let translation = Self.readableTranslation(json["trans"])
        if let translation { return (original, translation) }
        let data = try? await operation("music.musichallSong.PlayLyricInfo", "GetPlayLyricInfo",
            ["songMID": songmid, "songName": "", "singerName": "", "albumName": "", "interval": 0, "crypt": 0,
             "ct": 19, "cv": 2111, "lrc_t": 0, "qrc": 0, "qrc_t": 0, "roma": 0, "roma_t": 0,
             "trans": 1, "trans_t": 0, "type": 0])
        try Task.checkCancellation()
        return (original, Self.readableTranslation(data?["trans"]))
    }

    static func readableTranslation(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        let decoded = Data(base64Encoded: text).flatMap { String(data: $0, encoding: .utf8) } ?? text
        guard decoded.range(of: #"\[\d{1,3}:\d{2}"#, options: .regularExpression) != nil else { return nil }
        return decoded
    }

    // MARK: - 评论区 / 排行榜 / 推荐 / 歌单

    /// QQ 音乐评论分页（fcg_global_comment_h5；topid 必须用数字 songid 并带 cid/reqtype，用 songmid 会返回空）
    /// pagenum 从 0 开始；热评只在第一页返回，翻页只取普通评论

    func song(from item: [String: Any]) -> ProviderSong? {
        let mid = item["songmid"] as? String ?? (item["mid"] as? String ?? "")
        let sid = item["songid"] as? Int ?? (item["id"] as? Int ?? 0)
        guard !mid.isEmpty || sid > 0 else { return nil }
        let singers = (item["singer"] as? [[String: Any]]) ?? (item["songer"] as? [[String: Any]]) ?? []
        let artists = singers.compactMap { $0["name"] as? String }.joined(separator: " / ")
        let albumDict = item["album"] as? [String: Any] ?? [:]
        let albumName = albumDict["name"] as? String ?? (item["albumname"] as? String ?? "")
        let albumMid = albumDict["mid"] as? String ?? (item["albummid"] as? String ?? "")
        let interval = item["interval"] as? Int ?? 0
        let pay = item["pay"] as? [String: Any]
        let fee = (item["fee"] as? Int) ?? (pay?["pay_play"] as? Int) ?? (pay?["payplay"] as? Int) ?? 0
        let file = item["file"] as? [String: Any]
        let mediaMid = file?["media_mid"] as? String
            ?? item["strMediaMid"] as? String
            ?? item["media_mid"] as? String
        return ProviderSong(
            id: sid,
            name: item["songname"] as? String ?? (item["name"] as? String ?? ""),
            artists: artists,
            album: albumName,
            coverURL: Self.photoURL(albumMid.isEmpty ? nil : albumMid),
            duration: TimeInterval(interval),
            source: .qq,
            qqMid: mid.isEmpty ? nil : mid,
            qqMediaMid: mediaMid,
            qqAlbumMID: albumMid.isEmpty ? nil : albumMid,
            qqArtistReferences: singers.compactMap { row in
                guard let mid = (row["mid"] ?? row["singermid"]) as? String, !mid.isEmpty,
                      let name = row["name"] as? String else { return nil }
                return .init(id: mid, name: name, coverURL: Self.singerPhotoURL(mid), source: .qq)
            },
            fee: fee
        )
    }

    // MARK: - 工具

    static func elapsed(_ start: Date) -> String {
        String(format: "%.3fs", Date().timeIntervalSince(start))
    }

    func nestedArray(_ json: [String: Any], path: [String]) -> [[String: Any]] {
        var current: Any = json
        for key in path {
            if let dict = current as? [String: Any] {
                current = dict[key] ?? [:]
            } else {
                return []
            }
        }
        return (current as? [[String: Any]]) ?? []
    }
}
