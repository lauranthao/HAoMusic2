import Foundation

/// Unlocks a track through a user-imported LX Music custom source, when the
/// track cannot play on its own platform.
///
/// For each enabled script, in list order: the track's own platform first
/// (its song ID is known), then the searchable platforms, looking the song
/// up by name and artist. Each platform is tried from the wanted tier
/// down to `128k` before moving on; the first playable address wins. A
/// script that errors on every platform reports the first platform's
/// error; only a script that cleanly misses everywhere returns `nil`,
/// and only zero scripts (or all clean misses) lets this provider return
/// `nil` — any script error is thrown as one aggregated failure.
struct CustomAudioSourceProvider: AudioSourceProvider {
    var id: AudioSourceID { .custom }
    var displayName: String { AudioSourceID.custom.displayName }

    private static let probeTimeout: TimeInterval = 6

    /// One script's own budget inside the 25-second source budget: a slow
    /// script at the head of the list must not starve the scripts after
    /// it. The outer 25-second cap in `UnblockService.attempt` still
    /// bounds the total.
    private static let perScriptTimeout: TimeInterval = 8

    /// What went wrong, per script: the first platform tried is the track's own
    /// (or the closest to it), so its answer says the most.
    struct Failure: LocalizedError {
        var reasons: [(script: String, reason: String)]
        var errorDescription: String? {
            reasons.prefix(3).map { "「\($0.script)」\($0.reason)" }.joined(separator: "；")
        }
    }

    /// The LX quality token for the app's quality setting. The
    /// setting lives on the main actor; the provider runs off it,
    /// so the read hops there (same as UnblockService's login check).
    private static func wantedToken() async -> String {
        let quality = await MainActor.run { SettingsManager.shared.audioQuality }
        return wantedToken(for: quality)
    }

    /// The LX quality token for one explicit tier, instead of the
    /// playback quality. Downloads pass their requested tier here.
    private static func wantedToken(for quality: AudioQuality) -> String {
        switch quality {
        case .standard: return "128k"
        case .higher, .exhigh: return "320k"
        case .lossless: return "flac"
        case .hires: return "flac24bit"
        }
    }

    func resolve(track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(track: track, wanted: await Self.wantedToken()) { platform in
            try await Self.musicInfo(for: track, platform: platform)
        }
    }

    /// A resolve asking for one explicit tier (see `resolve(track:)`):
    /// the tier threads through to the per-script token ladder instead
    /// of the playback quality. Playback callers keep using the plain
    /// resolve, so their behaviour is unchanged.
    func resolve(track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource? {
        try await resolve(track: track, wanted: Self.wantedToken(for: quality)) { platform in
            try await Self.musicInfo(for: track, platform: platform)
        }
    }

    /// A cached match skips the search: the song ID is already known, so
    /// only that platform is tried. The cached ids are wrapped in the same
    /// full musicInfo (name/singer/album/interval/source plus
    /// the platform id), so name-based scripts still see the track.
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(match: match, track: track, wanted: await Self.wantedToken())
    }

    /// The cached-match resolve at one explicit tier (see
    /// `resolve(track:quality:)`).
    func resolve(match: UnblockMatch, track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource? {
        try await resolve(match: match, track: track, wanted: Self.wantedToken(for: quality))
    }

    private func resolve(match: UnblockMatch, track: Track, wanted: String) async throws -> ResolvedAudioSource? {
        switch match {
        case .netease(let id):
            return try await resolve(track: track, wanted: wanted) { platform in
                guard platform == "wy" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                info["songmid"] = String(id)
                return info
            }
        case .qq(let mid, let mediaMid):
            return try await resolve(track: track, wanted: wanted) { platform in
                guard platform == "tx" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                info["songmid"] = mid
                info["strMediaMid"] = mediaMid ?? mid
                // The cached match does not carry the numeric QQ song id;
                // only a QQ track itself knows it (ProviderSong.id is the
                // QQ songid). Anything else reports 0.
                info["songId"] = track.qqMid == mid ? (track.platformSong?.id ?? 0) : 0
                if let mediaMid { info["media_mid"] = mediaMid }
                return info
            }
        case .kugou(let hash, let albumID):
            return try await resolve(track: track, wanted: wanted) { platform in
                guard platform == "kg" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                let upperHash = hash.uppercased()
                let audioID = albumID.isEmpty ? nil : albumID
                info["hash"] = upperHash
                info["songmid"] = audioID ?? upperHash
                info["albumAudioId"] = audioID ?? ""
                info["album_id"] = audioID ?? ""
                return info
            }
        default:
            return try await resolve(track: track, wanted: wanted) { platform in
                try await Self.musicInfo(for: track, platform: platform)
            }
        }
    }

    private func resolve(track: Track, wanted: String, musicInfo: @escaping (String) async throws -> [String: Any]?) async throws -> ResolvedAudioSource? {
        let store = await CustomSourceStore.shared
        var failure = Failure(reasons: [])
        // The first definite "no stream" answer, kept only when every
        // script that errored answered that way — then the failure is a
        // typed miss the unlock service can remember by kind, instead of
        // an aggregate "try again later".
        var firstMiss: UnblockMiss?
        var allMiss = true
        for source in await store.enabledSources {
            do {
                let (runtime, capabilities) = try await store.runtime(for: source.id)
                // Each script gets its own small budget: a slow script at
                // the head of the list must not eat the whole 25-second
                // source budget and starve the scripts after it. A script
                // that times out counts as an ordinary error for that
                // script only — it is not remembered, and the next script
                // still gets its turn.
                let resolved = try await UnblockService.withTimeout(Self.perScriptTimeout) {
                    try await Self.resolveOneScript(
                        runtime: runtime, capabilities: capabilities, track: track, musicInfo: musicInfo, wanted: wanted
                    )
                }
                if let resolved { return resolved }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failure.reasons.append((source.name, error.localizedDescription))
                if let miss = error as? UnblockMiss {
                    if firstMiss == nil { firstMiss = miss }
                } else {
                    allMiss = false
                }
            }
        }
        if failure.reasons.isEmpty { return nil }
        if allMiss, let firstMiss { throw firstMiss }
        throw failure
    }

    /// One script: every platform it declares, each from the wanted tier
    /// down to `128k`. Returns `nil` only when every platform cleanly
    /// missed; otherwise throws the first platform's error.
    private static func resolveOneScript(
        runtime: LXScriptRuntime,
        capabilities: LXScriptRuntime.Capabilities,
        track: Track,
        musicInfo: (String) async throws -> [String: Any]?,
        wanted: String
    ) async throws -> ResolvedAudioSource? {
        var firstError: Error?
        for platform in CustomSourceLogic.platforms(own: Self.ownPlatform(of: track), declared: capabilities) {
            let info: [String: Any]
            do {
                guard let found = try await musicInfo(platform) else { continue }
                info = found
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
                continue
            }
            // Many scripts fail, rather than step down, when a song lacks the tier.
            for token in CustomSourceLogic.tokens(wanted: wanted, declared: capabilities[platform] ?? []) {
                try Task.checkCancellation()
                do {
                    let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                    guard let url = LXScriptRuntime.url(address),
                          ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
                    else { throw UnblockMiss.noStream(String(localized: "返回的播放地址无效")) }
                    let served = try await Self.validate(url, track: track)
                    return ResolvedAudioSource(id: .custom, displayName: AudioSourceID.custom.displayName, url: url, servedQuality: served)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if firstError == nil { firstError = error }
                    // A server that does not answer will not answer for a lower tier.
                    if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
                }
            }
        }
        if let firstError { throw firstError }
        return nil
    }

    // MARK: - Latency check

    /// The fixed song every latency check asks for: 《海阔天空》 by
    /// Beyond, 5:26. The NetEase and KuWo ids are known, so those two
    /// platforms are asked directly; QQ and KuGou are searched by name.
    private static let latencyName = "海阔天空"
    private static let latencyArtist = "Beyond"
    private static let latencyAlbum = "海阔天空"
    private static let latencyDurationMS = 326_000
    private static let latencyNeteaseID = 347_230
    private static let latencyKuwoID = "5886682"
    private static let latencyKeyword = "海阔天空 Beyond"

    /// Times one script, in milliseconds: from asking it for a 128k
    /// address for the fixed song until the first audio bytes arrive.
    /// Each declared platform is tried once, in searchable order; the
    /// first platform that answers wins. A platform that fails only
    /// keeps the first platform's error, and a server that times out
    /// ends the run — it will not answer on another platform either.
    func measureLatency(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> Int {
        let platforms = CustomSourceLogic.searchablePlatforms.filter { capabilities[$0] != nil }
        guard !platforms.isEmpty else {
            throw UnblockMiss.noStream(String(localized: "脚本不支持可匹配的平台"))
        }
        var firstError: Error?
        for platform in platforms {
            do {
                // Finding the song is this app's own request, so it is
                // not timed: the clock starts only when asking the
                // script for the address.
                guard let info = try await Self.latencyInfo(platform: platform) else { continue }
                let start = ContinuousClock.now
                let address = try await runtime.musicURL(platform: platform, quality: "128k", musicInfo: info)
                guard let url = LXScriptRuntime.url(address),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
                else { throw UnblockMiss.noStream(String(localized: "返回的播放地址无效")) }
                // The total covers the audio server too: some scripts
                // never make a request of their own, they just build
                // the address, so address time and first-byte time are
                // not shown separately.
                try await Self.firstAudioBytes(url)
                let elapsed = ContinuousClock.now - start
                let milliseconds = Int(elapsed.components.seconds * 1_000
                    + elapsed.components.attoseconds / 1_000_000_000_000_000)
                return max(1, milliseconds)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        if let firstError { throw firstError }
        throw UnblockMiss.noMatch
    }

    /// The fixed song's `musicInfo` for one platform, or `nil` when the
    /// song cannot be found there. NetEase and KuWo use their known ids;
    /// QQ and KuGou search by name, the same search the unlock path uses.
    private static func latencyInfo(platform: String) async throws -> [String: Any]? {
        var info: [String: Any] = [
            "name": latencyName,
            "singer": latencyArtist,
            "albumName": latencyAlbum,
            "interval": Self.interval(latencyDurationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            info["songmid"] = String(latencyNeteaseID)
        case "kw":
            info["songmid"] = latencyKuwoID
        case "tx":
            guard let found = try await Self.searchLatencyQQMatch() else { return nil }
            info["songmid"] = found.mid
            info["strMediaMid"] = found.mediaMid ?? found.mid
            info["songId"] = found.songID
            if let mediaMid = found.mediaMid { info["media_mid"] = mediaMid }
        case "kg":
            guard let found = try await Self.searchLatencyKugouMatch() else { return nil }
            let upperHash = found.hash.uppercased()
            let audioID = found.albumID.isEmpty ? nil : found.albumID
            info["hash"] = upperHash
            info["songmid"] = audioID ?? upperHash
            info["albumAudioId"] = audioID ?? ""
            info["album_id"] = audioID ?? ""
        default:
            return nil
        }
        return info
    }

    /// Whether a search hit is the fixed song: same title and artist,
    /// length within 5 seconds of the recording.
    private static func isLatencyMatch(title: String, artist: String, durationMS: Int) -> Bool {
        title == latencyName
            && artist.lowercased().contains(latencyArtist.lowercased())
            && abs(durationMS - latencyDurationMS) <= 5_000
    }

    private static func searchLatencyQQMatch() async throws -> (mid: String, mediaMid: String?, songID: Int)? {
        let found = try await QQMusicAPI.shared.searchSongs(keyword: latencyKeyword, limit: 10)
        guard let match = found.first(where: {
            guard let mid = $0.qqMid, !mid.isEmpty else { return false }
            return Self.isLatencyMatch(title: $0.name, artist: $0.artists, durationMS: Int($0.duration * 1000))
        }), let mid = match.qqMid, !mid.isEmpty else { return nil }
        await UnblockMatchCache.shared.store(.qq(mid: mid, mediaMid: match.qqMediaMid), for: .custom, trackID: latencyNeteaseID)
        return (mid, match.qqMediaMid, match.id)
    }

    private static func searchLatencyKugouMatch() async throws -> (hash: String, albumID: String)? {
        let found = try await KugouMusicAPI.shared.searchSongs(keyword: latencyKeyword, limit: 10)
        guard let match = found.first(where: {
            guard let hash = $0.kugouHash, !hash.isEmpty else { return false }
            return Self.isLatencyMatch(title: $0.name, artist: $0.artists, durationMS: Int($0.duration * 1000))
        }), let hash = match.kugouHash, !hash.isEmpty else { return nil }
        let albumID = match.kugouAlbumAudioId ?? ""
        await UnblockMatchCache.shared.store(.kugou(hash: hash, albumID: albumID), for: .custom, trackID: latencyNeteaseID)
        return (hash, albumID)
    }

    /// Reads the first bytes of an address and throws when it is not a
    /// full stream: refused, not audio, only a preview, or a server that
    /// stays silent. Reuses the unlock probe, with the same verdicts —
    /// a probe that cannot connect leaves the verdict to this throw
    /// instead of the player's leniency.
    private static func firstAudioBytes(_ url: URL) async throws {
        var probe = await Self.probe(url, ranged: true)
        // Some servers refuse a range but serve the file.
        if case .refused = probe { probe = await Self.probe(url, ranged: false) }
        switch probe {
        case .file(let header, let byteCount):
            let bitrate = Self.estimatedBitrate(byteCount: byteCount, durationSeconds: Double(latencyDurationMS) / 1000)
            // AAC in MP4 sounds full at rates where an MP3 could only be a preview.
            let minimum = Self.isMP4(header) ? CustomSourceLogic.minimumBitrate / 2 : CustomSourceLogic.minimumBitrate
            if let bitrate, bitrate < minimum {
                throw UnblockMiss.noStream(String(localized: "仅提供试听片段"))
            }
        case .refused(let status):
            throw UnblockMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio:
            throw UnblockMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown:
            throw UnblockMiss.noStream(String(localized: "音频服务器没有返回数据"))
        }
    }

    /// The track's own platform: QQ when it carries a QQ mid, KuGou when
    /// it carries a KuGou hash, NetEase when it is a NetEase track (a
    /// positive id). A Bodian track's own platform is KuWo (`"kw"`): its
    /// KuWo song id is carried on the track. Qishui tracks have no own
    /// platform — their id lives in another id space, so no platform
    /// gets the track id directly; every platform is searched by name
    /// instead.
    private static func ownPlatform(of track: Track) -> String? {
        if track.qqMid != nil { return "tx" }
        if track.kugouHash != nil { return "kg" }
        if track.bodianMusicID != nil { return "kw" }
        if track.qishuiTrackID != nil { return nil }
        if track.platformSong?.source == .bodian { return "kw" }
        if track.platformSong?.source == .qishui { return nil }
        if track.id > 0 { return "wy" }
        return nil
    }

    /// The fields every LX script gets, whatever the platform — the
    /// `musicInfo` base. `img`/`albumId` stay empty: the album
    /// id HAo carries belongs to the track's own platform, not the one
    /// being queried.
    private static func baseInfo(for track: Track, platform: String) -> [String: Any] {
        [
            "name": track.name,
            "singer": track.artists.map(\.name).joined(separator: "、"),
            "albumName": track.album.name,
            "interval": Self.interval(track.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
    }

    private static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// The LX `musicInfo` for one platform, or `nil` when HAo cannot find
    /// the song there. The full shape (base fields above plus the platform
    /// id) is what name-based scripts — parsers that search by title and
    /// artist — need; a bare song id alone left them with nothing to search.
    private static func musicInfo(for track: Track, platform: String) async throws -> [String: Any]? {
        var info = Self.baseInfo(for: track, platform: platform)
        switch platform {
        case "wy":
            let id: Int?
            if track.id > 0 {
                id = track.id
            } else {
                // Not a NetEase id (QQ/KuGou/Qishui/Bodian tracks carry a
                // stable negative id): search NetEase by name instead of
                // passing the foreign id as a songmid.
                id = try await Self.searchNetEaseID(track)
            }
            guard let id else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = track.qqMid
            var mediaMid = track.qqMediaMid
            var songID = track.platformSong?.id
            if mid == nil {
                guard let found = try await Self.searchQQMatch(track) else { return nil }
                mid = found.mid
                mediaMid = found.mediaMid
                songID = found.songID
            }
            guard let mid, !mid.isEmpty else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
            if let mediaMid { info["media_mid"] = mediaMid }
        case "kg":
            var hash = track.kugouHash
            var albumAudioID = track.kugouAlbumAudioId
            if hash == nil {
                guard let found = try await Self.searchKugouMatch(track: track) else { return nil }
                hash = found.hash
                albumAudioID = found.albumID
            }
            guard let hash, !hash.isEmpty else { return nil }
            let upperHash = hash.uppercased()
            let audioID = (albumAudioID?.isEmpty == false) ? albumAudioID : nil
            info["hash"] = upperHash
            info["songmid"] = audioID ?? upperHash
            info["albumAudioId"] = audioID ?? ""
            info["album_id"] = audioID ?? ""
        case "kw":
            guard let id = track.bodianMusicID, !id.isEmpty else { return nil }
            info["songmid"] = id
        default:
            return nil
        }
        return info
    }

    /// Searches Kugou for the track's hash/albumAudioID, so a script that
    /// declares the `kg` platform can resolve it. Uses the signed Kugou
    /// API client — the same route as the QQ search above — instead of
    /// the raw mobilecdn endpoint.
    private static func searchKugouMatch(track: Track) async throws -> (hash: String, albumID: String)? {
        let found = try await KugouMusicAPI.shared.searchSongs(
            keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10)
        guard let match = AudioSourceTrackMatcher.bestMatch(track: track,
                candidates: found.filter { $0.kugouHash?.isEmpty == false },
                title: \.name, artist: \.artists, album: \.album, durationMS: { Int($0.duration * 1000) }),
              let hash = match.kugouHash, !hash.isEmpty else { return nil }
        let albumID = match.kugouAlbumAudioId ?? ""
        await UnblockMatchCache.shared.store(.kugou(hash: hash, albumID: albumID), for: .custom, trackID: track.id)
        return (hash, albumID)
    }

    private static func searchNetEaseID(_ track: Track) async throws -> Int? {
        // 只查网易：分发的 search 在非网易下会返回别家结果，不能当网易 id 用。
        let results = try await MusicAPI.searchNetease(
            AudioSourceTrackMatcher.keyword(for: track), type: .songs, limit: 10, offset: 0)
        guard let found = AudioSourceTrackMatcher.bestMatch(track: track,
                candidates: results.songs ?? [],
                title: \.name, artist: { $0.artists.map(\.name).joined(separator: "/") },
                album: { $0.album.name }, durationMS: \.durationMS) else { return nil }
        await UnblockMatchCache.shared.store(.netease(id: found.id), for: .custom, trackID: track.id)
        return found.id
    }

    private static func searchQQMatch(_ track: Track) async throws -> (mid: String, mediaMid: String?, songID: Int)? {
        let found = try await QQMusicAPI.shared.searchSongs(keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10)
        guard let match = AudioSourceTrackMatcher.bestMatch(track: track,
                candidates: found.filter { $0.qqMid?.isEmpty == false },
                title: \.name, artist: \.artists, album: \.album, durationMS: { Int($0.duration * 1000) }),
              let mid = match.qqMid, !mid.isEmpty else { return nil }
        await UnblockMatchCache.shared.store(.qq(mid: mid, mediaMid: match.qqMediaMid), for: .custom, trackID: track.id)
        return (mid, match.qqMediaMid, match.id)
    }

    /// Reads the first bytes of the address to learn its format and size, and
    /// drops previews: a short file over a full-length track reads as a very
    /// low bitrate. Returns the tier the probe actually measured, or `nil`
    /// when the probe could not tell. Only a definite refusal rejects the
    /// address; a probe that cannot connect or times out leaves the verdict
    /// to the player.
    private static func validate(_ url: URL, track: Track) async throws -> AudioQuality? {
        var probe = await Self.probe(url, ranged: true)
        // Some servers refuse a range but serve the file.
        if case .refused = probe { probe = await Self.probe(url, ranged: false) }
        switch probe {
        case .file(let header, let byteCount):
            let seconds = Double(track.durationMS) / 1000
            let bitrate = Self.estimatedBitrate(byteCount: byteCount, durationSeconds: seconds)
            // AAC in MP4 sounds full at rates where an MP3 could only be a preview.
            let minimum = Self.isMP4(header) ? CustomSourceLogic.minimumBitrate / 2 : CustomSourceLogic.minimumBitrate
            if let bitrate, bitrate < minimum {
                throw UnblockMiss.noStream(String(localized: "仅提供试听片段"))
            }
            return AudioQualityCheck.flacTier(header: header)
                ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 })
        case .refused(let status):
            throw UnblockMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio:
            throw UnblockMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown:
            return nil
        }
    }

    private enum ProbeResult {
        case file(header: Data, byteCount: Double?)
        case refused(Int)
        case notAudio
        case unknown
    }

    private static func probe(_ url: URL, ranged: Bool) async -> ProbeResult {
        var request = URLRequest(url: url, timeoutInterval: Self.probeTimeout)
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
            return (400...499).contains(http.statusCode) ? .refused(http.statusCode) : .unknown
        }
        let type = http.mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" { return .notAudio }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return .unknown }
        return .file(header: header, byteCount: Self.contentLength(http).map(Double.init))
    }

    private static func contentLength(_ http: HTTPURLResponse) -> Int64? {
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) { return value }
        if http.statusCode == 200 {
            return http.expectedContentLength > 0 ? http.expectedContentLength : nil
        }
        return nil
    }

    private static func estimatedBitrate(byteCount: Double?, durationSeconds: Double) -> Double? {
        guard let byteCount, durationSeconds > 0 else { return nil }
        return byteCount * 8 / durationSeconds
    }

    private static func isMP4(_ header: Data) -> Bool {
        header.count >= 8 && header.dropFirst(4).prefix(4).elementsEqual(Data("ftyp".utf8))
    }
}
