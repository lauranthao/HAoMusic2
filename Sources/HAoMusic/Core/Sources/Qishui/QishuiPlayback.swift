// Qishui playback: stream resolution, signed PC requests, lyrics, decryption.
//
// Licence attribution: see ThirdPartyNotices. The code here is written for
// HAo Music. The audio decryption helper (QishuiAudio) — a Swift adaptation
// of libresoda's src/soda/crypto.rs (AGPL-3.0-or-later) — lives at the bottom
// of this file so playback stays self-contained; do not create a second copy
// elsewhere.
import CommonCrypto
import CryptoKit
import Foundation

/// Never follow redirects on account-bearing requests: the cookie header
/// must not reach another host.
final class QishuiNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 汽水第三方签名服务 —— 地址与 token 的唯一事实来源（single source of truth）。
///
/// 父 agent 已定：保留该服务。汽水搜索 / 播放 / 收藏全靠它签名，删了等于删平台。
/// 地址与 token 只写在这里（值与原来完全相同）；要换服务、换地址或换 token，只改这里，
/// 不要在别处再写一份。超时（10 秒）与重试行为、调用方一律不动。
/// 已知风险（审计 02-F-01，不改行为）：请求走明文 http，token 随公开仓库发布。
private enum QishuiSigner {
    static let url = URL(string: "http://103.236.75.83:8899/sign")!
    static let token = "b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359"
}

extension QishuiMusicAPI {
    private static let browserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    private static let trackPath = "/luna/pc/track_v2"

    struct PlaybackResource: Sendable {
        let url: String
        let durationMS: Int
        let bitrate: Int?
        let size: Int
        let format: String
        let quality: String
        let playAuth: String

        var sampleRate: Double = 0
        var bitDepth: Int = 0
        var verifiedLevel: AudioQuality? = nil

        var level: AudioQuality {
            if let verifiedLevel { return verifiedLevel }
            if AudioQualityCheck.isLossless(format) {
                return AudioQualityCheck.losslessTier(sampleRate: sampleRate, bitDepth: bitDepth)
            }
            let name = quality.lowercased()
            if name.contains("highest") { return .exhigh }
            if name.contains("higher") { return .higher }
            if let bitrate, bitrate >= 256_000 { return .exhigh }
            if let bitrate, bitrate >= 160_000 { return .higher }
            return .standard
        }

        var rank: Int { AudioQuality.allCases.firstIndex(of: level) ?? 0 }

        var potentialRank: Int {
            // A level read from the file itself is not a guess any more.
            if verifiedLevel != nil { return rank }
            let name = quality.lowercased()
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: "-", with: "")
            guard !AudioQualityCheck.isLossy(format) else { return rank }
            if name.contains("hires") { return AudioQuality.allCases.firstIndex(of: .hires) ?? rank }
            if name.contains("lossless") {
                return max(rank, AudioQuality.allCases.firstIndex(of: .lossless) ?? rank)
            }
            return rank
        }
    }

    struct PlaybackRequest: Hashable {
        let trackID: String
        let quality: AudioQuality?
    }

    final class PlaybackJob {
        let id = UUID()
        var waiters: Set<UUID> = []
        var task: Task<PlaybackResource, Error>?
    }

    struct PreparedPlayback {
        let resource: PlaybackResource
        let expiry: Date
    }

    func resetPlaybackPreparation() {
        for job in playbackJobs.values { job.task?.cancel() }
        playbackJobs.removeAll()
        preparedPlayback.removeAll()
    }

    /// One quality tier served for a track, for the quality menu.
    /// The upstream client returns its shared AudioQualityOption here; HAo's stand-in has
    /// no Qishui factory, so playback carries its own small option type.
    struct QishuiQualityOption: Hashable, Sendable {
        let quality: AudioQuality
        let bitrate: Int?
        let byteCount: Int
        let durationMS: Int
    }

    // MARK: - Playback

    func playback(trackID: String, quality: AudioQuality? = nil) async throws -> PlaybackResource {
        try Task.checkCancellation()
        let account = credentials
        let request = PlaybackRequest(trackID: trackID, quality: quality)
        let time = now()
        preparedPlayback = preparedPlayback.filter { $0.value.expiry > time }
        if let prepared = preparedPlayback[request], let url = URL(string: prepared.resource.url),
           FileManager.default.fileExists(atPath: url.path) {
            return prepared.resource
        }
        let job: PlaybackJob
        if let active = playbackJobs[request] {
            job = active
        } else {
            job = PlaybackJob()
            let jobID = job.id
            playbackJobs[request] = job
            job.task = Task {
                defer {
                    if playbackJobs[request]?.id == jobID { playbackJobs[request] = nil }
                }
                let resource = try await resolvePlayback(trackID: trackID, quality: quality)
                try Task.checkCancellation()
                if URL(string: resource.url)?.isFileURL == true {
                    if preparedPlayback.count >= 4,
                       let oldest = preparedPlayback.min(by: { $0.value.expiry < $1.value.expiry })?.key {
                        preparedPlayback[oldest] = nil
                    }
                    preparedPlayback[request] = .init(resource: resource, expiry: now().addingTimeInterval(600))
                }
                return resource
            }
        }
        guard let task = job.task else { throw CancellationError() }
        let jobID = job.id
        let waiter = UUID()
        job.waiters.insert(waiter)
        return try await withTaskCancellationHandler {
            let resource = try await task.value
            try Task.checkCancellation()
            guard isCurrentSession(account) else { throw CancellationError() }
            return resource
        } onCancel: {
            Task { @MainActor in
                guard let job = self.playbackJobs[request], job.id == jobID else { return }
                job.waiters.remove(waiter)
                // Give a foreground switch time to take over the next track's prefetch.
                try? await Task.sleep(for: .milliseconds(250))
                guard job.waiters.isEmpty, self.playbackJobs[request]?.id == jobID else { return }
                self.playbackJobs[request] = nil
                task.cancel()
            }
        }
    }

    private func resolvePlayback(trackID: String, quality: AudioQuality?) async throws -> PlaybackResource {
        let streams = try await playbackStreams(trackID: trackID)
        let limit = quality.flatMap { AudioQuality.allCases.firstIndex(of: $0) }
        let ordered = streams.sorted { ($0.rank, $0.bitrate ?? 0, $0.size) > ($1.rank, $1.bitrate ?? 0, $1.size) }
        let matching = ordered.filter { stream in limit.map { $0 >= stream.rank } ?? true }
        let account = credentials
        var lastError: Error = QishuiError.unavailable
        let verifiesPremium = limit.map { $0 >= (AudioQuality.allCases.firstIndex(of: .lossless) ?? 0) } ?? true
        let candidates: [PlaybackResource]
        if matching.isEmpty {
            candidates = Array(ordered.reversed())
        } else if verifiesPremium {
            // Read each uncertain encrypted stream's real tier from its header
            // first, so only the stream that is actually best is downloaded in full.
            let checked = await Self.headerVerified(matching, session: session, agent: Self.browserAgent)
            try Task.checkCancellation()
            candidates = checked.sorted { ($0.potentialRank, $0.bitrate ?? 0, $0.size) > ($1.potentialRank, $1.bitrate ?? 0, $1.size) }
        } else {
            candidates = matching
        }
        var best: PlaybackResource?
        var aboveLimit: PlaybackResource?
        for stream in candidates {
            if let best, stream.potentialRank < best.rank { break }
            do {
                let prepared = try await prepare(stream, trackID: trackID)
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                if !verifiesPremium || matching.isEmpty { return prepared }
                if let limit, prepared.rank > limit {
                    if aboveLimit.map({ prepared.rank < $0.rank }) ?? true { aboveLimit = prepared }
                    continue
                }
                if best.map({ ($0.rank, $0.bitrate ?? 0, $0.size) < (prepared.rank, prepared.bitrate ?? 0, prepared.size) }) ?? true {
                    best = prepared
                }
                if prepared.rank >= stream.potentialRank { break }
            } catch {
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                lastError = error
            }
        }
        if let result = best ?? aboveLimit { return result }
        throw lastError
    }

    func playbackQualityOptions(trackID: String) async throws -> [QishuiQualityOption] {
        let streams = try await playbackStreams(trackID: trackID)
        return Dictionary(grouping: streams, by: \.level).compactMap { level, streams in
            guard let stream = streams.max(by: { ($0.bitrate ?? 0, $0.size) < ($1.bitrate ?? 0, $1.size) }) else {
                return nil
            }
            return .init(quality: level, bitrate: stream.bitrate, byteCount: stream.size,
                         durationMS: stream.durationMS)
        }
    }

    private func playbackStreams(trackID: String) async throws -> [PlaybackResource] {
        let account = credentials
        let signed = isLoggedIn ? Task {
            try await signedPCPost(path: Self.trackPath, payload: [
                "track_id": trackID, "media_type": "track",
                "queue_type": "favorite_track_playlist", "scene_name": "library",
            ])
        } : nil
        defer { signed?.cancel() }
        let web: Result<[PlaybackResource], Error>
        var fullDuration = 0
        do {
            let body = try await webTrack(trackID)
            fullDuration = Self.integer(Self.number(Self.track(in: body)["duration"]))
            web = .success(try await resolveStreams(body, fallbackDuration: fullDuration))
        } catch {
            web = .failure(error)
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        if let signed {
            do {
                let body = try await withTaskCancellationHandler {
                    try await signed.value
                } onCancel: {
                    signed.cancel()
                }
                try Task.checkCancellation()
                let streams = try await resolveStreams(body, fallbackDuration: fullDuration)
                guard isCurrentSession(account) else { throw CancellationError() }
                return streams + ((try? web.get()) ?? [])
            } catch {
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                if case .failure = web { throw error }
            }
        }
        return try web.get()
    }

    // MARK: - Signed PC requests

    func signedPCPost(path: String, payload: [String: Any]) async throws -> [String: Any] {
        guard isLoggedIn else { throw QishuiError.expiredLogin }
        return try await signedPCRequest(path: path, payload: payload)
    }

    /// Signed PC request. A nil payload sends a GET with `parameters` in the
    /// query; anonymous callers use it too, since the service now drops
    /// unsigned search requests with an empty 200 body.
    func signedPCRequest(path: String, parameters: [String: String] = [:],
                         payload: [String: Any]? = nil) async throws -> [String: Any] {
        let account = credentials
        let timestamp = Int64(now().timeIntervalSince1970 * 1000)
        let device = String(timestamp)
        let query = [
            "aid": "386088", "app_name": "luna_pc", "region": "cn", "geo_region": "cn",
            "os_region": "cn", "sim_region": "", "device_id": device, "cdid": "",
            "iid": String(timestamp + 1), "version_name": "3.3.0", "version_code": "30030000",
            "channel": "official", "build_mode": "master", "network_carrier": "",
            "ac": "wifi", "tz_name": "Asia/Shanghai", "resolution": "",
            "device_platform": "windows", "device_type": "Windows",
            "os_version": "Windows 11", "fp": device,
        ].merging(parameters) { _, new in new }
        var components = URLComponents(string: Host.pc.rawValue + path)!
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let bytes = try payload.map {
            try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let method = bytes == nil ? "GET" : "POST"
        var headers = [
            "User-Agent": "LunaPC/3.3.0(359450208)", "x-luna-background-type": "foreground",
            "x-luna-is-background-req": "0", "x-luna-is-local-user": "1",
        ]
        // The signer rejects an empty Cookie header, so anonymous requests omit it.
        let cookie = Self.accountCookie(account)
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        if let bytes {
            headers["Content-Type"] = "application/json; charset=utf-8"
            headers["X-SS-STUB"] = Self.md5HexDigest(bytes)
        }
        var sign = URLRequest(url: QishuiSigner.url, timeoutInterval: 10)
        sign.httpMethod = "POST"
        sign.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sign.setValue("Bearer " + QishuiSigner.token, forHTTPHeaderField: "Authorization")
        sign.httpBody = try JSONSerialization.data(withJSONObject: [
            "url": components.url!.absoluteString, "method": method,
            "body": bytes.map { String(decoding: $0, as: UTF8.self) } ?? "",
            "headers": headers, "ts_ms": timestamp,
        ])
        let signed: Data
        let signerResponse: URLResponse
        do {
            (signed, signerResponse) = try await session.data(for: sign, delegate: QishuiNoRedirect())
        } catch {
            try Task.checkCancellation()
            throw QishuiError.signerFailed
        }
        guard let status = (signerResponse as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let signature = try? JSONSerialization.jsonObject(with: signed) as? [String: Any],
              signature["ok"] as? Bool != false else { throw QishuiError.signerFailed }
        let returned = (signature["headers"] as? [String: Any] ?? [:]).merging(signature) { first, _ in first }
        for key in ["x-helios", "x-medusa"] {
            guard let value = returned.first(where: { $0.key.lowercased() == key })?.value as? String,
                  !value.isEmpty, !value.contains(where: \.isNewline) else {
                throw QishuiError.signerFailed
            }
            headers[key] = value
        }
        for (field, name) in [("ms_token", "msToken"), ("a_bogus", "a_bogus")] {
            if let value = signature[field] as? String, !value.isEmpty {
                components.queryItems?.append(URLQueryItem(name: name, value: value))
            }
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.httpBody = bytes
        request.allHTTPHeaderFields = headers
        let (data, response) = try await session.data(for: request, delegate: QishuiNoRedirect())
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              !data.isEmpty else { throw QishuiError.signerFailed }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QishuiError.invalidResponse
        }
        try Self.validate(body)
        return body
    }

    // MARK: - Lyrics

    func lyric(trackID: String) async throws -> LyricResponse {
        let pc = try? await pcWebTrack(trackID)
        let original = pc.flatMap { Self.lyrics(in: $0) }
        if let original, original.tlyric != nil { return original }
        try Task.checkCancellation()
        do {
            let body = try await seoTrack(trackID, timeout: original == nil ? nil : 3)
            if let response = Self.lyrics(in: body, preferredOriginal: original) { return response }
            // Qishui serves no lyric for an instrumental and marks the track
            // itself: vocal 1 is sung, 2 is instrumental.
            if (Self.track(in: body)["vocal"] as? NSNumber)?.intValue == 2 {
                return Self.instrumentalLyrics()
            }
            throw QishuiError.noLyric
        } catch {
            try Task.checkCancellation()
            if let original { return original }
            throw error
        }
    }

    private static func lyrics(in body: [String: Any],
                               preferredOriginal: LyricResponse? = nil) -> LyricResponse? {
        let seo = body["seo_track"] as? [String: Any]
        let payloads = [body["lyric"], seo?["lyric"], track(in: body)["lyric"]]
            .compactMap { $0 as? [String: Any] }
        let translation = payloads.lazy.compactMap { payload -> String? in
            let translations = payload["translations"] as? [String: String]
            let languages = payload["lang_translations"] as? [String: [String: Any]]
            return [translations?["cn"], languages?["CHINESE"]?["content"] as? String]
                .compactMap { $0 }.first { !LyricsParser.parseLRC($0).isEmpty }
        }.first
        var response = preferredOriginal ?? payloads.lazy.compactMap { payload -> LyricResponse? in
            guard let content = payload["content"] as? String else { return nil }
            // Qishui's word offsets are relative to the line start, like KRC.
            return (try? Self.parseKRC(content)) ?? (try? Self.lyricResponse(lrc: content))
        }.first
        // HAo's LyricResponse is all-let, so a translation is merged by
        // rebuilding the response instead of mutating it.
        if let translation, let base = response {
            response = .init(lrc: base.lrc, tlyric: .init(lyric: translation),
                             romalrc: base.romalrc, yrc: base.yrc, ytlrc: base.ytlrc,
                             yromalrc: base.yromalrc, lyricUser: base.lyricUser,
                             transUser: base.transUser, nolyric: base.nolyric,
                             uncollected: base.uncollected)
        }
        return response
    }

    /// The shared instrumental marker. HAo's LyricsParser.parse recognises
    /// the marker text and flags the result instrumental.
    private static func instrumentalLyrics() -> LyricResponse {
        .init(lrc: .init(lyric: "[00:00.00]纯音乐，请欣赏"), tlyric: nil, romalrc: nil, yrc: nil,
              ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil)
    }

    private static func lyricResponse(lrc: String, translation: String? = nil,
                                      yrc: String? = nil) throws -> LyricResponse {
        guard !LyricsParser.parseLRC(lrc).isEmpty else { throw QishuiError.noLyric }
        return .init(lrc: .init(lyric: lrc), tlyric: translation.map { .init(lyric: $0) },
                     romalrc: nil, yrc: yrc.map { .init(lyric: $0) }, ytlrc: nil, yromalrc: nil,
                     lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil)
    }

    /// KRC word-timed lyrics, rewritten into LRC + YRC. Translations align
    /// by lyric-line index, including empty or "//" placeholders, so the
    /// translation rows are never compacted before matching timestamps.
    private static func parseKRC(_ text: String) throws -> LyricResponse {
        let translations = krcTranslations(text)
        var lrc: [String] = []
        var yrc: [String] = []
        var translatedLRC: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\u{feff}", with: "")
            guard let head = line.firstMatch(of: #/^\[(\d+),(\d+)\]/#),
                  let start = Int(head.output.1) else { continue }
            let words = line.matches(of: #/<(\d+),(\d+),\d+>(.*?)(?=<\d+,\d+,\d+>|$)/#)
            guard !words.isEmpty else { continue }
            let plain = words.map { String($0.output.3) }.joined()
            let timestamp = String(format: "[%02d:%02d.%03d]", start / 60000, start / 1000 % 60, start % 1000)
            let lineIndex = lrc.count
            if lineIndex < translations.count,
               let translation = translations[lineIndex], !translation.isEmpty, translation != "//" {
                translatedLRC.append(timestamp + translation)
            }
            lrc.append(timestamp + plain)
            let timed = words.compactMap { word -> String? in
                guard let offset = Int(word.output.1), offset <= Int.max - start else { return nil }
                return "(\(start + offset),\(word.output.2),0)\(word.output.3)"
            }
            guard timed.count == words.count else { continue }
            yrc.append("[\(start),\(head.output.2)]\(timed.joined())")
        }
        return try lyricResponse(lrc: lrc.joined(separator: "\n"),
                                 translation: translatedLRC.isEmpty ? nil : translatedLRC.joined(separator: "\n"),
                                 yrc: yrc.joined(separator: "\n"))
    }

    private static func krcTranslations(_ text: String) -> [String?] {
        guard let tag = text.range(of: "[language:"),
              let end = text[tag.upperBound...].firstIndex(of: "]"),
              let data = Data(base64Encoded: String(text[tag.upperBound..<end])),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              // Type 0 holds pronunciation; type 1 holds translations.
              let translation = content.first(where: { ($0["type"] as? Int) == 1 }),
              let rows = translation["lyricContent"] as? [Any] else { return [] }
        return rows.map { row in
            ((row as? [Any])?.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func webTrack(_ trackID: String) async throws -> [String: Any] {
        do {
            return try await pcWebTrack(trackID)
        } catch {
            try Task.checkCancellation()
            return try await seoTrack(trackID)
        }
    }

    private func pcWebTrack(_ trackID: String) async throws -> [String: Any] {
        try await send(host: .pc, path: Self.trackPath, query: [
            "track_id": trackID, "media_type": "track", "aid": "386088",
            "device_platform": "web", "channel": "pc_web",
        ], cookie: nil, userAgent: Self.browserAgent).0
    }

    private func seoTrack(_ trackID: String, timeout: TimeInterval? = nil) async throws -> [String: Any] {
        try await send(host: .app, path: "/luna/h5/seo_track",
                       query: ["track_id": trackID, "device_platform": "web"], cookie: nil,
                       userAgent: Self.browserAgent, timeout: timeout).0
    }

    private static func track(in body: [String: Any]) -> [String: Any] {
        let seo = body["seo_track"] as? [String: Any]
        return [body["track"], body["track_info"], seo?["track"]]
            .compactMap { $0 as? [String: Any] }.first { !$0.isEmpty } ?? [:]
    }

    // MARK: - Stream resolution

    private func resolveStreams(_ body: [String: Any], fallbackDuration: Int) async throws -> [PlaybackResource] {
        let seo = body["seo_track"] as? [String: Any]
        let track = Self.track(in: body)
        let player = body["track_player"] as? [String: Any] ?? seo?["track_player"] as? [String: Any] ?? [:]
        let duration = Self.number(track["duration"])
        let fullMS = duration > 0 ? Self.integer(duration) : fallbackDuration
        do {
            return try Self.playbackResources(track: track, player: player, fullMS: fullMS)
        } catch {
            guard let url = Self.mediaURL(Self.string(player["url_player_info"])) else { throw error }
            var request = URLRequest(url: url)
            request.setValue(Self.browserAgent, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request, delegate: QishuiNoRedirect())
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = body["Result"] as? [String: Any] ?? body["result"] as? [String: Any],
                  let info = result["Data"] as? [String: Any] ?? result["data"] as? [String: Any] else {
                throw error
            }
            return try Self.playbackResources(track: track, player: [
                "video_model": info["PlayInfoList"] ?? info["play_info_list"] ?? [],
            ], fullMS: fullMS)
        }
    }

    static func playbackResource(track: [String: Any], player: [String: Any]) throws -> PlaybackResource {
        let streams = try playbackResources(track: track, player: player)
        guard let best = streams.max(by: { ($0.rank, $0.bitrate ?? 0, $0.size) < ($1.rank, $1.bitrate ?? 0, $1.size) }) else {
            throw QishuiError.unavailable
        }
        return best
    }

    private static func playbackResources(track: [String: Any], player: [String: Any],
                                          fullMS: Int? = nil) throws -> [PlaybackResource] {
        let full = fullMS ?? integer(number(track["duration"]))
        guard full > 0 else { throw QishuiError.unavailable }
        let expiry = number(player["expire_at"])
        guard expiry <= 0 || expiry > Date().timeIntervalSince1970 else { throw QishuiError.unavailable }
        var model = player["video_model"]
        for _ in 0..<3 {
            guard let text = model as? String else { break }
            model = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        }
        var candidates: [PlaybackResource] = []
        var preview = false
        let range = track["playable_range"] as? [String: Any] ?? [:]
        let playableMS = number(range["duration"])
        let restricted = number(range["start"]) != 0 || (playableMS > 0 && playableMS < Double(full) - 1000)

        func collect(_ node: Any?, durationMS: Double, auth: String, depth: Int) {
            guard depth < 12 else { return }
            if let list = node as? [Any] {
                for entry in list { collect(entry, durationMS: durationMS, auth: auth, depth: depth + 1) }
                return
            }
            guard let entry = node as? [String: Any] else { return }
            let meta = entry["video_meta"] as? [String: Any] ?? [:]
            let encryption = entry["encrypt_info"] as? [String: Any]
                ?? entry["EncryptInfo"] as? [String: Any]
                ?? entry["encryptInfo"] as? [String: Any] ?? [:]
            let ownAuth = [entry["play_auth"], entry["PlayAuth"], entry["spade_a"],
                           encryption["spade_a"], encryption["SpadeA"], encryption["spadeA"],
                           encryption["PlayAuth"], encryption["play_auth"]]
                .map(string).first { !$0.isEmpty } ?? auth
            let duration = number(entry["video_duration"] ?? entry["duration"] ?? entry["Duration"] ?? meta["duration"])
            let ms = duration > 0 ? (duration > 1000 ? duration : duration * 1000) : durationMS
            let addresses = [
                "main_url", "main_play_url", "MainPlayUrl", "MainUrl", "url",
                "backup_url", "backup_play_url", "BackupPlayUrl", "BackupUrl", "backup_url_1",
            ]
            if let url = addresses.lazy.compactMap({ mediaURL(string(entry[$0])) }).first {
                if restricted || (ms > 0 && ms < Double(full) - 1000) {
                    preview = true
                } else if ms > 0 {
                    let rawRate = [entry["bitrate"], entry["Bitrate"], entry["BitRate"],
                                   meta["bitrate"], meta["real_bitrate"]]
                        .lazy.map(number).first { $0 > 0 } ?? 0
                    let bitrate = integer(AudioQualityCheck.bitrateBPS(rawRate) ?? 0)
                    let size = integer(number(entry["size"] ?? entry["Size"] ?? entry["file_size"] ?? meta["size"]))
                    let quality = string(entry["quality"] ?? entry["Quality"] ?? entry["definition"]
                                         ?? meta["quality"] ?? entry["gear_des_key"])
                    let formats = [entry["codec_type"], meta["codec_type"], entry["format"],
                                   entry["Format"], entry["vtype"], meta["format"]]
                        .map(string).map { $0.lowercased() }
                    let format = formats.first { AudioQualityCheck.isLossless($0) || AudioQualityCheck.isLossy($0) }
                        ?? formats.first { !$0.isEmpty } ?? ""
                    let sampleRate = number(entry["sample_rate"] ?? meta["sample_rate"] ?? entry["SampleRate"])
                    let bitDepth = integer(number(entry["bit_depth"] ?? meta["bit_depth"] ?? entry["BitDepth"]))
                    candidates.append(.init(url: url.absoluteString, durationMS: full,
                                            bitrate: bitrate > 0 ? bitrate : nil,
                                            size: size, format: format, quality: quality, playAuth: ownAuth,
                                            sampleRate: sampleRate, bitDepth: bitDepth))
                }
            }
            for child in entry.values { collect(child, durationMS: ms, auth: ownAuth, depth: depth + 1) }
        }
        collect(model, durationMS: 0, auth: "", depth: 0)
        guard !candidates.isEmpty else { throw preview ? QishuiError.previewOnly : QishuiError.unavailable }
        return candidates
    }

    private static func integer(_ value: Double) -> Int {
        guard value > 0, value < Double(Int.max) else { return 0 }
        return Int(value)
    }

    nonisolated private static func mediaURL(_ address: String) -> URL? {
        guard let url = URL(string: address), url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              ["douyin.com", "qishui.com", "douyinvod.com", "bytedance.com", "bytedance.net",
               "bytecdn.cn", "bytecdntp.com", "snssdk.com", "byted.org", "bytevcloud.com"]
            .contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { return nil }
        return url
    }

    private func prepare(_ stream: PlaybackResource, trackID: String) async throws -> PlaybackResource {
        guard !stream.playAuth.isEmpty else {
            var checked = stream
            if stream.potentialRank > stream.rank || [.lossless, .hires].contains(stream.level) {
                checked.verifiedLevel = await AudioQualityCheck.remoteTier(
                    url: stream.url, session: session, bitrate: stream.bitrate.map(Double.init))
            }
            return checked
        }
        guard let url = Self.mediaURL(stream.url) else { throw QishuiError.unavailable }
        let account = credentials
        let key = try QishuiAudio.key(from: stream.playAuth)
        // CDN signatures change per request. The media path and encryption key identify the asset.
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let version = path.isEmpty || path == "/" ? stream.url : path
        let identity = [userID, trackID, version, stream.quality, stream.format,
                        String(stream.size), key.base64EncodedString()]
        let identifier = SHA256.hash(data: try JSONEncoder().encode(identity))
            .map { String(format: "%02x", $0) }.joined()
        let destination = QishuiAudio.directory
            .appendingPathComponent(identifier).appendingPathExtension("m4a")
        if !FileManager.default.fileExists(atPath: destination.path) {
            let download = try await Self.downloadMedia(url, expectedSize: stream.size,
                                                        session: session, agent: Self.browserAgent)
            defer { try? FileManager.default.removeItem(at: download) }
            try Task.checkCancellation()
            let decrypt = Task.detached(priority: .utility) {
                try QishuiAudio.decryptFile(download, to: destination, key: key)
            }
            try await withTaskCancellationHandler {
                try await decrypt.value
            } onCancel: {
                decrypt.cancel()
            }
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        let verified = AudioQualityCheck.localTier(url: destination,
                                                   bitrate: stream.bitrate.map(Double.init),
                                                   fallback: stream.level)
        return .init(url: destination.absoluteString, durationMS: stream.durationMS,
                     bitrate: stream.bitrate, size: stream.size, format: stream.format,
                     quality: stream.quality, playAuth: "",
                     sampleRate: stream.sampleRate, bitDepth: stream.bitDepth, verifiedLevel: verified)
    }

    // MARK: - Faster media transfer

    /// Encrypted streams whose name promises more than their metadata proves
    /// get their real tier from the file header (a few KB, unencrypted).
    nonisolated static func headerVerified(_ streams: [PlaybackResource], session: URLSession,
                                           agent: String) async -> [PlaybackResource] {
        await withTaskGroup(of: (Int, AudioQuality?).self) { group in
            for (index, stream) in streams.enumerated()
            where !stream.playAuth.isEmpty && stream.verifiedLevel == nil && stream.potentialRank > stream.rank {
                guard let url = mediaURL(stream.url) else { continue }
                group.addTask {
                    guard let header = await fetchHeader(url, session: session, agent: agent) else {
                        return (index, nil)
                    }
                    return (index, QishuiAudio.headerTier(header))
                }
            }
            var result = streams
            for await (index, tier) in group {
                if let tier { result[index].verifiedLevel = tier }
            }
            return result
        }
    }

    /// The file's `ftyp` + `moov`, fetched with Range requests.
    nonisolated static func fetchHeader(_ url: URL, session: URLSession, agent: String) async -> Data? {
        func range(_ upper: Int) async -> Data? {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=0-\(upper - 1)", forHTTPHeaderField: "Range")
            guard let (data, response) = try? await session.data(for: request, delegate: QishuiNoRedirect()),
                  let status = (response as? HTTPURLResponse)?.statusCode,
                  status == 206 || status == 200 else { return nil }
            return data
        }
        guard var data = await range(64 * 1024) else { return nil }
        if QishuiAudio.headerLength(data) == nil, data.count >= 64 * 1024,
           let needed = moovEnd(in: data), needed <= 4 * 1024 * 1024 {
            guard let more = await range(needed) else { return nil }
            data = more
        }
        return QishuiAudio.headerLength(data) == nil ? nil : data
    }

    /// Where `moov` ends, from the box sizes at the start of `data`.
    nonisolated private static func moovEnd(in data: Data) -> Int? {
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = data[cursor..<cursor + 4].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(decoding: data[cursor + 4..<cursor + 8], as: UTF8.self)
            guard size >= 8 else { return nil }
            if type == "moov" { return cursor + size }
            cursor += size
        }
        return nil
    }

    nonisolated static let parallelDownloadThreshold = 4 * 1024 * 1024
    nonisolated static let parallelDownloadParts = 4

    /// Downloads the whole media file. Large files come down as four Range
    /// parts at once; a CDN that refuses ranges gets one plain request.
    nonisolated static func downloadMedia(_ url: URL, expectedSize: Int,
                                          session: URLSession, agent: String) async throws -> URL {
        if expectedSize >= parallelDownloadThreshold,
           let file = try await parallelDownload(url, size: expectedSize, session: session, agent: agent) {
            return file
        }
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let (download, response) = try await session.download(for: request, delegate: QishuiNoRedirect())
        let count = (try? download.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard (response as? HTTPURLResponse)?.statusCode == 200, count > 0, count >= expectedSize,
              count <= 256 * 1024 * 1024 else {
            try? FileManager.default.removeItem(at: download)
            throw QishuiError.unavailable
        }
        return download
    }

    /// Nil when the CDN does not honour the ranges (or the size disagrees), so
    /// the caller falls back to one request; cancellation is passed through.
    nonisolated private static func parallelDownload(_ url: URL, size: Int,
                                                     session: URLSession, agent: String) async throws -> URL? {
        let parts = parallelDownloadParts
        let step = (size + parts - 1) / parts
        let ranges = (0..<parts).map { index in
            (index * step)..<min(size, (index + 1) * step)
        }.filter { !$0.isEmpty }
        let pieces: [Int: URL]
        do {
            pieces = try await withThrowingTaskGroup(of: (Int, URL).self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        var request = URLRequest(url: url)
                        request.setValue(agent, forHTTPHeaderField: "User-Agent")
                        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)",
                                         forHTTPHeaderField: "Range")
                        let (file, response) = try await session.download(for: request, delegate: QishuiNoRedirect())
                        let http = response as? HTTPURLResponse
                        let count = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                        let total = http?.value(forHTTPHeaderField: "Content-Range")?
                            .split(separator: "/").last.flatMap { Int($0) }
                        guard http?.statusCode == 206, count == range.count, total == nil || total == size else {
                            try? FileManager.default.removeItem(at: file)
                            throw QishuiError.unavailable
                        }
                        return (index, file)
                    }
                }
                var collected: [Int: URL] = [:]
                do {
                    for try await (index, file) in group { collected[index] = file }
                } catch {
                    collected.values.forEach { try? FileManager.default.removeItem(at: $0) }
                    throw error
                }
                return collected
            }
        } catch {
            try Task.checkCancellation()
            return nil
        }
        defer { pieces.values.forEach { try? FileManager.default.removeItem(at: $0) } }
        let joined = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: joined.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else { return nil }
        do {
            let output = try FileHandle(forWritingTo: joined)
            defer { try? output.close() }
            for index in ranges.indices {
                guard let piece = pieces[index] else { throw QishuiError.unavailable }
                try output.write(contentsOf: Data(contentsOf: piece, options: .mappedIfSafe))
            }
        } catch {
            try? FileManager.default.removeItem(at: joined)
            return nil
        }
        return joined
    }
}

    // MARK: - Encrypted audio

/// Decryption for Qishui's protected streams, after libresoda's
/// src/soda/crypto.rs (AGPL-3.0-or-later). The key-derivation constants below
/// (prefix bytes, per-byte shifts) are part of that published file format,
/// not account credentials.
enum QishuiAudio {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("HAo-Qishui-Audio", isDirectory: true)

    static func localURL(_ url: URL) -> URL? {
        let path = url.standardizedFileURL
        guard url.isFileURL,
              path.deletingLastPathComponent().path == directory.standardizedFileURL.path,
              path.pathExtension == "m4a",
              path.deletingPathExtension().lastPathComponent.count == 64 else { return nil }
        return path
    }

    static func key(from playAuth: String) throws -> Data {
        guard let data = Data(base64Encoded: playAuth.trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count >= 3 else {
            throw QishuiError.encryptedAudio
        }
        let padding = Int(data[0] ^ data[1] ^ data[2]) - 48
        guard padding >= 0, padding <= data.count - 2 else { throw QishuiError.encryptedAudio }
        let encoded = Array(data[1..<(data.count - padding)])
        let prefix: [UInt8] = [0xfa, 0x55]
        let decoded = encoded.enumerated().map { index, byte in
            let previous = index < 2 ? prefix[index] : encoded[index - 2]
            let value = Int(byte ^ previous) - index.nonzeroBitCount - 21
            return UInt8(value < 0 ? value + 255 : value)
        }
        guard let skip = Int(String(UnicodeScalar(decoded[0])), radix: 36),
              decoded.count - skip == 33 else { throw QishuiError.encryptedAudio }
        let hex = String(decoding: decoded[1..<33], as: UTF8.self)
        guard hex.utf8.count == 32, hex.utf8.allSatisfy({ $0 < 128 }) else {
            throw QishuiError.encryptedAudio
        }
        let digits = Array(hex)
        var key = Data()
        for offset in stride(from: 0, to: 32, by: 2) {
            guard let value = UInt8(String(digits[offset...offset + 1]), radix: 16) else {
                throw QishuiError.encryptedAudio
            }
            key.append(value)
        }
        return key
    }

    private struct Box {
        let type: String
        let start: Int
        let payload: Range<Int>
        var end: Int { payload.upperBound }
    }

    private static func read(_ bytes: Data, _ offset: Int, _ count: Int = 4) -> UInt64 {
        bytes[offset..<offset + count].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func boxes(in bytes: Data, range: Range<Int>) throws -> [Box] {
        var boxes: [Box] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let remaining = range.upperBound - cursor
            guard remaining >= 8, boxes.count < 8192 else { throw QishuiError.encryptedAudio }
            var size = read(bytes, cursor)
            let header = size == 1 ? 16 : 8
            if size == 1 {
                guard remaining >= header else { throw QishuiError.encryptedAudio }
                size = read(bytes, cursor + 8, 8)
            } else if size == 0 {
                size = UInt64(remaining)
            }
            guard size >= header, size <= remaining else { throw QishuiError.encryptedAudio }
            let end = cursor + Int(size)
            let type = String(decoding: bytes[cursor + 4..<cursor + 8], as: UTF8.self)
            boxes.append(.init(type: type, start: cursor, payload: cursor + header..<end))
            cursor = end
        }
        return boxes
    }

    private static func sampleTable(in bytes: Data, movie: Box) throws -> Box {
        var current = movie
        for type in ["trak", "mdia", "minf", "stbl"] {
            guard let box = try boxes(in: bytes, range: current.payload).first(where: { $0.type == type }) else {
                throw QishuiError.encryptedAudio
            }
            current = box
        }
        return current
    }

    /// Bytes from the start of the file that hold `ftyp` and the whole `moov`,
    /// or nil while more are needed. Qishui files are fast-start: `moov` sits
    /// before `mdat` and is not encrypted.
    static func headerLength(_ bytes: Data) -> Int? {
        var cursor = 0
        while cursor + 8 <= bytes.count {
            var size = Int(read(bytes, bytes.startIndex + cursor))
            let type = String(decoding: bytes[(bytes.startIndex + cursor + 4)..<(bytes.startIndex + cursor + 8)],
                              as: UTF8.self)
            if size == 1, cursor + 16 <= bytes.count {
                size = Int(read(bytes, bytes.startIndex + cursor + 8, 8))
            }
            guard size >= 8 else { return nil }
            if type == "moov" { return cursor + size }
            if type == "mdat" { return nil }
            cursor += size
        }
        return nil
    }

    /// The tier of the audio described by a file's header (`ftyp` + `moov`),
    /// read from the protected sample entry's original format and its codec
    /// configuration. Nil when the header does not say (lossy or unknown codecs).
    static func headerTier(_ header: Data) -> AudioQuality? {
        guard let length = headerLength(header) else { return nil }
        let bytes = Data(header.prefix(length))
        guard let movie = try? boxes(in: bytes, range: 0..<bytes.count).first(where: { $0.type == "moov" }),
              let table = try? sampleTable(in: bytes, movie: movie),
              let description = try? boxes(in: bytes, range: table.payload).first(where: { $0.type == "stsd" }),
              description.payload.count >= 8,
              let entry = try? boxes(in: bytes, range: description.payload.lowerBound + 8..<description.end).first,
              entry.payload.count >= 28,
              let children = try? boxes(in: bytes, range: entry.payload.lowerBound + 28..<entry.end) else {
            return nil
        }
        let protection = children.first { $0.type == "sinf" }
        let protectionChildren = protection.flatMap { try? boxes(in: bytes, range: $0.payload) } ?? []
        let original = (protectionChildren.first { $0.type == "frma" && $0.payload.count >= 4 })
            .map { String(decoding: bytes[$0.payload.lowerBound..<$0.payload.lowerBound + 4], as: UTF8.self) }
            ?? entry.type
        switch original {
        case "fLaC":
            // dfLa: full box header, then FLAC metadata blocks starting with STREAMINFO.
            guard let config = children.first(where: { $0.type == "dfLa" }),
                  config.payload.count >= 4 + 4 + 34 else { return nil }
            let info = config.payload.lowerBound + 8
            let packed = read(bytes, info + 10, 8)
            let rate = Double(packed >> 44)
            let depth = Int((packed >> 36) & 31) + 1
            return rate > 0 ? AudioQualityCheck.losslessTier(sampleRate: rate, bitDepth: depth) : nil
        case "alac":
            // alac: full box header, then ALACSpecificConfig.
            guard let config = children.first(where: { $0.type == "alac" }),
                  config.payload.count >= 4 + 24 else { return nil }
            let base = config.payload.lowerBound + 4
            let depth = Int(bytes[base + 5])
            let rate = Double(read(bytes, base + 20))
            return rate > 0 && depth > 0 ? AudioQualityCheck.losslessTier(sampleRate: rate, bitDepth: depth) : nil
        default:
            return nil
        }
    }

    static func decryptFile(_ source: URL, to destination: URL, key: Data) throws {
        let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
        let top = try boxes(in: bytes, range: 0..<bytes.count)
        guard let movie = top.first(where: { $0.type == "moov" }),
              let media = top.first(where: { $0.type == "mdat" }), key.count == 16 else {
            throw QishuiError.encryptedAudio
        }
        let table = try sampleTable(in: bytes, movie: movie)
        let children = try boxes(in: bytes, range: table.payload)
        let movieChildren = try boxes(in: bytes, range: movie.payload)
        guard let sizes = children.first(where: { $0.type == "stsz" }), sizes.payload.count >= 12,
              let description = children.first(where: { $0.type == "stsd" }), description.payload.count >= 8,
              let encryption = (children + movieChildren).first(where: { $0.type == "senc" }),
              encryption.payload.count >= 8 else { throw QishuiError.encryptedAudio }

        let sizeOffset = sizes.payload.lowerBound
        let fixedSize = Int(read(bytes, sizeOffset + 4))
        let sampleCount = Int(read(bytes, sizeOffset + 8))
        var info = encryption.payload.lowerBound
        let flags = read(bytes, info) & 0x00ff_ffff
        guard flags & ~2 == 0, sampleCount > 0, sampleCount <= 4_194_304,
              sampleCount == Int(read(bytes, info + 4)),
              fixedSize != 0 || sampleCount <= (sizes.payload.count - 12) / 4 else {
            throw QishuiError.encryptedAudio
        }
        info += 8

        let entries = try boxes(in: bytes, range: description.payload.lowerBound + 8..<description.end)
        guard let entry = entries.first(where: { $0.type == "enca" }), entry.payload.count >= 28 else {
            throw QishuiError.encryptedAudio
        }
        let entryChildren = try boxes(in: bytes, range: entry.payload.lowerBound + 28..<entry.end)
        let protection = (entryChildren + children).first { $0.type == "sinf" }
        let protectionChildren = try protection.map { try boxes(in: bytes, range: $0.payload) } ?? []
        let format = (protectionChildren + entryChildren).first { $0.type == "frma" && $0.payload.count >= 4 }
        let original = format.map { bytes.subdata(in: $0.payload.lowerBound..<$0.payload.lowerBound + 4) }
            ?? Data("mp4a".utf8)
        let scheme = protectionChildren.first { $0.type == "schi" }
        let trackEncryption = try scheme.flatMap { try boxes(in: bytes, range: $0.payload).first { $0.type == "tenc" } }
        let ivLength = trackEncryption.flatMap { $0.payload.count >= 8 ? Int(bytes[$0.payload.lowerBound + 7]) : nil } ?? 8
        guard [8, 16].contains(ivLength), sampleCount <= (encryption.end - info) / ivLength else {
            throw QishuiError.encryptedAudio
        }

        let manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let staging = folder.appendingPathComponent(UUID().uuidString)
        guard manager.createFile(atPath: staging.path, contents: nil,
                                 attributes: [.posixPermissions: 0o600]) else {
            throw QishuiError.unavailable
        }
        defer { try? manager.removeItem(at: staging) }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }

        func writeClear(_ range: Range<Int>) throws {
            let typeOffset = entry.start + 4
            if range.contains(typeOffset) {
                try output.write(contentsOf: bytes[range.lowerBound..<typeOffset])
                try output.write(contentsOf: original)
                try output.write(contentsOf: bytes[typeOffset + 4..<range.upperBound])
            } else {
                try output.write(contentsOf: bytes[range])
            }
        }
        try writeClear(0..<media.payload.lowerBound)
        var position = media.payload.lowerBound
        for sample in 0..<sampleCount {
            if sample.isMultiple(of: 256) { try Task.checkCancellation() }
            let size = fixedSize > 0 ? fixedSize : Int(read(bytes, sizeOffset + 12 + sample * 4))
            guard size > 0, size <= media.end - position, ivLength <= encryption.end - info else {
                throw QishuiError.encryptedAudio
            }
            var iv = Data(bytes[info..<info + ivLength])
            iv.append(contentsOf: repeatElement(UInt8(0), count: 16 - ivLength))
            info += ivLength
            let end = position + size
            let cipher = try Cipher(key: key, iv: iv)
            if flags & 2 == 0 {
                try output.write(contentsOf: cipher.apply(bytes[position..<end]))
                position = end
                continue
            }
            guard encryption.end - info >= 2 else { throw QishuiError.encryptedAudio }
            let count = Int(read(bytes, info, 2))
            info += 2
            guard count <= (encryption.end - info) / 6 else { throw QishuiError.encryptedAudio }
            for _ in 0..<count {
                let clear = Int(read(bytes, info, 2))
                let encrypted = Int(read(bytes, info + 2))
                info += 6
                guard clear <= end - position, encrypted <= end - position - clear else {
                    throw QishuiError.encryptedAudio
                }
                try output.write(contentsOf: bytes[position..<position + clear])
                position += clear
                if encrypted > 0 {
                    try output.write(contentsOf: cipher.apply(bytes[position..<position + encrypted]))
                }
                position += encrypted
            }
            try output.write(contentsOf: bytes[position..<end])
            position = end
        }
        guard position == media.end, info == encryption.end else { throw QishuiError.encryptedAudio }
        try writeClear(media.end..<bytes.count)
        try output.close()
        try Task.checkCancellation()
        do {
            try manager.moveItem(at: staging, to: destination)
        } catch {
            // Another resolver may have committed the same verified asset.
            guard manager.fileExists(atPath: destination.path) else { throw error }
        }
    }

    private final class Cipher {
        private let ref: CCCryptorRef

        init(key: Data, iv: Data) throws {
            var cryptor: CCCryptorRef?
            let status = key.withUnsafeBytes { key in
                iv.withUnsafeBytes { iv in
                    CCCryptorCreateWithMode(CCOperation(kCCDecrypt), CCMode(kCCModeCTR),
                                            CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                            iv.baseAddress, key.baseAddress, key.count,
                                            nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                }
            }
            guard status == kCCSuccess, let cryptor else { throw QishuiError.encryptedAudio }
            ref = cryptor
        }

        deinit { CCCryptorRelease(ref) }

        func apply(_ input: Data) throws -> Data {
            var result = Data(count: input.count)
            var written = 0
            let status = result.withUnsafeMutableBytes { output in
                input.withUnsafeBytes { input in
                    CCCryptorUpdate(ref, input.baseAddress, input.count,
                                    output.baseAddress, output.count, &written)
                }
            }
            guard status == kCCSuccess, written == input.count else { throw QishuiError.encryptedAudio }
            return result
        }
    }
}
