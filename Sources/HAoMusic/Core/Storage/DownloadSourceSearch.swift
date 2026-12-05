import Foundation

/// The one download-consent notice (Phase 7, §10.32): the picker-time
/// first-run alert and the custom-sources settings page footer share
/// this single string — one wording, two surfaces, never two copies
/// that can drift apart. The text is the footer the settings page
/// already showed; the picker alert shows the same words.
enum DownloadConsent {
    static let notice = "HAo Music 不提供、也不推荐任何音源；脚本来自第三方，导入即代表你自行承担风险。导入的脚本只在本地运行，不会上传。"

    private static let confirmedKey = "settings.downloadConsentConfirmed"

    /// Whether the listener has confirmed the notice once (in the
    /// picker). The settings footer shows the same words regardless.
    static var confirmed: Bool {
        get { UserDefaults.standard.bool(forKey: confirmedKey) }
        set { UserDefaults.standard.set(newValue, forKey: confirmedKey) }
    }
}

/// One pinned custom-source choice: a script, a platform, a tier.
/// Codable so a download job can carry it — a retry re-asks the same
/// script instead of re-racing (Phase 7, N14) — and so the player
/// can remember which pin a track was switched to.
struct CustomSourcePin: Codable, Hashable, Sendable {
    let sourceID: String
    let sourceName: String
    let platform: String
    let token: String

    /// The tier the token asks for. A label, not a measurement: the
    /// tier a stream actually serves comes from the probe, never
    /// from this token.
    var quality: AudioQuality { Self.quality(token: token) }

    static func quality(token: String) -> AudioQuality {
        switch token {
        case "128k": return .standard
        case "320k": return .exhigh
        case "flac": return .lossless
        default: return .hires
        }
    }

    /// The platform the script queried, by its real name. "kw" is
    /// the LX platform code for KuWo: HAo probes it for Bodian tracks
    /// (their KuWo song id is carried on the track — HAo's own
    /// existing behaviour, distinct from a KuWo platform, which chen
    /// deleted and which must not come back). "mg" (Migu) is never
    /// probed and has no name here.
    var platformName: String {
        switch platform {
        case "wy": return "网易云"
        case "tx": return "QQ 音乐"
        case "kg": return "酷狗音乐"
        case "kw": return "酷我音乐"
        default: return platform
        }
    }
}

/// Probes every enabled script for a track and reports what each one
/// actually serves (Phase 7, N14): per script × platform × tier, the
/// first bytes are read and the tier, format, size and bitrate are the
/// probe's measurements — never the tier that was asked for. A row
/// whose tier could not be measured still shows, labelled "未知音质";
/// a row that could not be probed at all shows its reason instead.
enum DownloadSourceSearch {
    /// One row per (script, platform): the best tier that script
    /// serves on that platform, with the probe's measurements — or
    /// the reason it could not serve the song.
    struct Row: Sendable, Identifiable {
        let id: String
        let sourceID: String
        let sourceName: String
        let platform: String
        let pin: CustomSourcePin
        let result: DownloadCandidateResult

        var isFound: Bool {
            if case .found = result { return true }
            return false
        }

        /// One line of measured facts for the row: the tier (or
        /// "未知音质" when the probe could not measure one), the
        /// format, the size, the bitrate and the probe time. Both
        /// source pickers show this same line.
        var detailLine: String {
            guard case .found(let quality, let format, let byteCount, let bitrate, let elapsed) = result else { return "" }
            var parts: [String] = [quality?.displayName ?? String(localized: "未知音质")]
            if let format { parts.append(format.rawValue.uppercased()) }
            if let byteCount {
                parts.append(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
            }
            if let bitrate, bitrate > 0 {
                parts.append(String(format: "%.0f kbps", bitrate / 1000))
            }
            parts.append(String(format: "%.1f 秒", elapsed))
            return parts.joined(separator: " · ")
        }
    }

    enum DownloadCandidateResult: Sendable {
        /// The tier the probe actually measured (`nil` when it could
        /// not tell — shown as "未知音质"), the format the header
        /// proved, the total size, the estimated bitrate, and the
        /// time the probe took.
        case found(quality: AudioQuality?, format: OfflineAudioFormat?, byteCount: Int64?, bitrate: Double?, elapsed: TimeInterval)
        /// Why this script × platform could not serve the song.
        case failed(reason: String)
    }

    /// Probes every enabled script × platform for the track, highest
    /// tier first per platform. `firstFoundOnly` stops the search
    /// once any platform yields a usable stream (auto-preference);
    /// the picker probes everything. Rows come back in script list
    /// order, platforms in the unlock order (own platform first).
    static func search(track: Track, quality: AudioQuality, firstFoundOnly: Bool = false) async -> [Row] {
        let store = await CustomSourceStore.shared
        let sources = await store.enabledSources
        guard !sources.isEmpty else { return [] }
        let wanted = CustomAudioSourceProvider.wantedToken(for: quality)
        let own = CustomAudioSourceProvider.ownPlatform(of: track)

        // Phase 1: load every script's declared platforms (capped at
        // 4 at once). A script that will not load contributes no rows
        // — the picker empty state covers it. Only the capabilities
        // cross the group boundary; the runtimes stay in the store.
        let capabilities = await withTaskGroup(of: (Int, LXScriptRuntime.Capabilities?).self) { group in
            var next = 0
            func addNext() {
                guard next < sources.count else { return }
                let index = next
                next += 1
                let source = sources[index]
                group.addTask {
                    guard let loaded = try? await store.runtime(for: source.id) else { return (index, nil) }
                    return (index, loaded.1)
                }
            }
            for _ in 0..<min(4, sources.count) { addNext() }
            var capabilities: [LXScriptRuntime.Capabilities?] = Array(repeating: nil, count: sources.count)
            for await (index, caps) in group {
                capabilities[index] = caps
                addNext()
            }
            return capabilities
        }

        // Phase 2: probe every (script, platform) pair (capped at 8
        // at once). Each pair tries its tiers highest-first until one
        // validates; that tier is the row's result.
        var pairs: [(source: CustomSource, capabilities: LXScriptRuntime.Capabilities, platform: String)] = []
        for (index, source) in sources.enumerated() {
            guard let caps = capabilities[index] else { continue }
            for platform in CustomSourceLogic.platforms(own: own, declared: caps) {
                pairs.append((source, caps, platform))
            }
        }
        guard !pairs.isEmpty else { return [] }
        let rows = await withTaskGroup(of: Row?.self) { group in
            var next = 0
            func addNext() {
                guard next < pairs.count else { return }
                let pair = pairs[next]
                next += 1
                group.addTask {
                    await probePair(source: pair.source, capabilities: pair.capabilities,
                                  platform: pair.platform, track: track, wanted: wanted)
                }
            }
            for _ in 0..<min(8, pairs.count) { addNext() }
            var rows: [Row] = []
            for await row in group {
                if let row { rows.append(row) }
                if firstFoundOnly, rows.contains(where: \.isFound) {
                    group.cancelAll()
                    break
                }
                addNext()
            }
            return rows
        }
        // Script list order, platforms in unlock order — the group
        // returns rows in completion order, so sort them back.
        let scriptOrder = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($0.element.id, $0.offset) })
        let platformOrder = Dictionary(uniqueKeysWithValues: CustomSourceLogic.searchablePlatforms.enumerated().map { ($0.element, $0.offset) })
        return rows.sorted {
            let aScript = scriptOrder[$0.sourceID] ?? .max
            let bScript = scriptOrder[$1.sourceID] ?? .max
            if aScript != bScript { return aScript < bScript }
            let aPlatform = platformOrder[$0.platform] ?? .max
            let bPlatform = platformOrder[$1.platform] ?? .max
            return aPlatform < bPlatform
        }
    }

    /// The best row among the found rows: the highest measured tier,
    /// then the fastest probe, then the largest file. An unmeasured
    /// tier (`nil`) ranks below every measured tier — an unverified
    /// file is never "best" over a verified one.
    static func bestRow(in rows: [Row]) -> Row? {
        rows.filter(\.isFound).max { a, b in
            guard case .found(let aQuality, _, let aBytes, _, let aElapsed) = a.result,
                  case .found(let bQuality, _, let bBytes, _, let bElapsed) = b.result else { return false }
            let aRank = aQuality?.rank ?? -1
            let bRank = bQuality?.rank ?? -1
            if aRank != bRank { return aRank < bRank }
            if aElapsed != bElapsed { return aElapsed > bElapsed }
            return (aBytes ?? 0) < (bBytes ?? 0)
        }
    }

    /// The best pin among the found rows (see `bestRow(in:)`).
    static func bestPin(in rows: [Row]) -> CustomSourcePin? {
        bestRow(in: rows)?.pin
    }

    /// One (script, platform) pair: the tiers highest-first, each
    /// asked for an address and probed. The first tier that validates
    /// is the row; a server that times out ends the pair (it will not
    /// answer for a lower tier either); a clean miss everywhere is
    /// "没有找到同一首歌".
    private static func probePair(source: CustomSource, capabilities: LXScriptRuntime.Capabilities,
                                  platform: String, track: Track, wanted: String) async -> Row? {
        let start = ContinuousClock.now
        let pin = CustomSourcePin(sourceID: source.id, sourceName: source.name,
                                  platform: platform, token: wanted)
        func row(_ result: DownloadCandidateResult) -> Row {
            Row(id: "\(source.id):\(platform)", sourceID: source.id,
                sourceName: source.name, platform: platform, pin: pin, result: result)
        }
        func elapsed() -> TimeInterval {
            let duration = ContinuousClock.now - start
            return TimeInterval(duration.components.seconds)
                + TimeInterval(duration.components.attoseconds) / 1_000_000_000_000_000_000
        }
        let runtime: LXScriptRuntime
        do {
            runtime = try await CustomSourceStore.shared.runtime(for: source.id).0
        } catch is CancellationError {
            return nil
        } catch {
            return row(.failed(reason: error.localizedDescription))
        }
        let info: [String: Any]?
        do {
            info = try await CustomAudioSourceProvider.musicInfo(for: track, platform: platform)
        } catch is CancellationError {
            return nil
        } catch {
            return row(.failed(reason: error.localizedDescription))
        }
        guard let info else {
            return row(.failed(reason: String(localized: "没有找到同一首歌")))
        }
        var firstError: String?
        for token in CustomSourceLogic.tokens(wanted: wanted, declared: capabilities[platform] ?? []) {
            guard !Task.isCancelled else { return nil }
            do {
                let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                guard let url = LXScriptRuntime.url(address),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
                else { throw UnblockMiss.noStream(String(localized: "返回的播放地址无效")) }
                guard let detail = try await CustomAudioSourceProvider.probeCandidate(url, track: track) else {
                    return row(.failed(reason: String(localized: "音频服务器没有返回数据")))
                }
                let foundPin = CustomSourcePin(sourceID: source.id, sourceName: source.name,
                                               platform: platform, token: token)
                return Row(id: "\(source.id):\(platform)", sourceID: source.id,
                           sourceName: source.name, platform: platform, pin: foundPin,
                           result: .found(quality: detail.quality, format: detail.format,
                                          byteCount: detail.byteCount, bitrate: detail.bitrate, elapsed: elapsed()))
            } catch is CancellationError {
                return nil
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        return row(.failed(reason: firstError ?? String(localized: "没有找到同一首歌")))
    }
}
