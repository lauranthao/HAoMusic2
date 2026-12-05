import Foundation

/// One shared probe for the three places that ask "what is this URL,
/// really" (the three-prober boundary, Phase 7, N14/N15):
///   - picker-time probing (`DownloadSourceSearch`),
///   - download-time probing (`MusicAPI.probeAudioURL` keeps its own
///     HEAD/size probe for the transfer reservation; the tier label on
///     a download still comes from the source's measured quality),
///   - playback-time probing (`CustomAudioSourceProvider.validate`).
/// The playback prober used to live on the provider; it moves here so
/// the picker and the player read the same first bytes and reach the
/// same verdict, instead of each keeping its own copy.
///
/// The probe reads only the first 42 bytes (ranged GET, 6s) plus the
/// Content-Length/Range total, and derives the format from the header
/// bytes and the served tier from the header + estimated bitrate. It
/// never trusts a tier that was asked for: a result whose tier could
/// not be measured reports `servedQuality == nil`, and callers must
/// label that "未知音质", never the tier that was requested.
enum AudioProbe {
    /// One script's own budget inside the 25-second source budget
    /// (`UnblockService.sourceTimeout`): shared by the unlock race
    /// and the picker, so a slow script cannot eat either round.
    static let probeTimeout: TimeInterval = 6

    enum Verdict: Sendable {
        case file(header: Data, byteCount: Double?)
        case refused(Int)
        case notAudio
        case unknown
    }

    /// Reads the first bytes of an address: refused, not audio, or
    /// the 42-byte header with the total size when known. A probe
    /// that cannot connect or times out reports `.unknown` and leaves
    /// the verdict to the caller — the player is lenient about it,
    /// the picker is not.
    static func probe(_ url: URL, ranged: Bool = true) async -> Verdict {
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

    /// The format the header bytes prove: `fLaC` is FLAC, `ftyp` at
    /// offset 4 is MP4/M4A, an ID3 tag or MP3 sync bytes are MP3.
    /// Anything else is unproven (`nil`), never guessed from the URL.
    static func format(header: Data) -> OfflineAudioFormat? {
        if header.starts(with: Data("fLaC".utf8)) { return .flac }
        if isMP4(header) { return .m4a }
        if header.starts(with: Data("ID3".utf8)) { return .mp3 }
        if header.count >= 2, header[0] == 0xFF, (header[1] & 0xE0) == 0xE0 { return .mp3 }
        return nil
    }

    /// The tier the probe actually measured on the served stream, or
    /// `nil` when the probe could not tell: FLAC tier from the header,
    /// lossy tier from the estimated bitrate (5% under, as the unlock
    /// path has always read it).
    static func servedQuality(header: Data, bitrate: Double?) -> AudioQuality? {
        AudioQualityCheck.flacTier(header: header)
            ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 })
    }

    static func contentLength(_ http: HTTPURLResponse) -> Int64? {
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) { return value }
        if http.statusCode == 200 {
            return http.expectedContentLength > 0 ? http.expectedContentLength : nil
        }
        return nil
    }

    static func estimatedBitrate(byteCount: Double?, durationSeconds: Double) -> Double? {
        guard let byteCount, durationSeconds > 0 else { return nil }
        return byteCount * 8 / durationSeconds
    }

    static func isMP4(_ header: Data) -> Bool {
        header.count >= 8 && header.dropFirst(4).prefix(4).elementsEqual(Data("ftyp".utf8))
    }
}
