import Foundation

enum AudioSourceID: String, CaseIterable, Hashable {
    /// User-imported LX Music scripts. The only source kind left: the app
    /// ships no built-in source, and a script is enabled by importing it,
    /// not by a toggle.
    case custom

    var displayName: String {
        switch self {
        case .custom: return String(localized: "自定义音源")
        }
    }
}

/// A search result a provider can turn into a stream URL without searching
/// again (UnblockMatchCache, 10-minute lifetime). A direct URL is
/// cached as-is; platform matches are re-resolved by the custom provider.
enum UnblockMatch: Hashable, Sendable {
    case kugou(hash: String, albumID: String)
    case qq(mid: String, mediaMid: String?)
    /// A NetEase song id found by searching — cached for the custom
    /// provider so a repeat tap skips the search.
    case netease(id: Int)
    case direct(url: URL)
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    let displayName: String
    let url: URL
    /// The tier the probe actually measured on the served stream (`nil`
    /// when the probe could not tell). The player uses this to mark a
    /// downgrade instead of the tier that was asked for.
    /// `var`, not `let`: a `let` with a default is not a memberwise-init
    /// parameter, and both call sites pass this in (primary #99).
    var servedQuality: AudioQuality? = nil
}

protocol AudioSourceProvider {
    var id: AudioSourceID { get }
    var displayName: String { get }

    func resolve(track: Track) async throws -> ResolvedAudioSource?

    /// The same resolve, but asking for a specific tier instead of the
    /// playback quality. Downloads use this so a download can ask for
    /// lossless while playback stays on standard. The default ignores
    /// the tier and runs the plain resolve, so providers that do not
    /// distinguish tiers keep working unchanged.
    func resolve(track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource?

    /// Turns a cached match back into a stream URL without searching again.
    /// The default falls back to a full resolve; providers that support the
    /// match cache override this.
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource?

    /// The cached-match resolve at a specific tier (see `resolve(track:quality:)`).
    func resolve(match: UnblockMatch, track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource?
}

extension AudioSourceProvider {
    func resolve(track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource? {
        try await resolve(track: track)
    }

    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(track: track)
    }

    func resolve(match: UnblockMatch, track: Track, quality: AudioQuality) async throws -> ResolvedAudioSource? {
        try await resolve(match: match, track: track)
    }
}

enum AudioSourceProviderError: LocalizedError {
    case invalidResponse
    case invalidURL
    case missingBitrate
    case missingStreamURL

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid audio-source response"
        case .invalidURL: return "Invalid audio-source URL"
        case .missingBitrate: return "Audio-source response has no bitrate"
        case .missingStreamURL: return "Audio-source response has no stream URL"
        }
    }
}

enum AudioSourceTrackMatcher {
    static func keyword(for track: Track) -> String {
        "\(track.name) \(track.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespaces)
    }

    /// The match must be the same recording, not just the same title:
    /// title (normalised) + first artist, and the length within 5 seconds
    /// when both sides know it. When either side has no length, only a
    /// title + artist + album triple match counts — a length-less hit on
    /// title and artist alone is too easy to get wrong, and the probe
    /// cannot tell one recording from another.
    static func matches(
        track: Track,
        title: String,
        artist: String,
        album: String,
        durationMS: Int
    ) -> Bool {
        guard normalized(title) == normalized(track.name),
              !hasVersionConflict(original: track.name, candidate: title)
        else { return false }

        let expectedArtist = normalized(track.artists.first?.name ?? "")
        guard !expectedArtist.isEmpty else { return false }
        guard artistNames(in: artist).contains(expectedArtist) else { return false }

        if track.durationMS > 0, durationMS > 0 {
            return abs(durationMS - track.durationMS) <= 5_000
        }
        let expectedAlbum = normalized(track.album.name)
        guard !expectedAlbum.isEmpty else { return false }
        return normalized(album) == expectedAlbum
    }

    /// Of several search hits, the matching one whose length is closest to
    /// the track wins, instead of the first hit in the script's search
    /// order; a length-unknown match (triple-consistent only) ranks after
    /// every timed hit. Returns nil when nothing matches.
    static func bestMatch<Candidate>(
        track: Track,
        candidates: [Candidate],
        title: (Candidate) -> String,
        artist: (Candidate) -> String,
        album: (Candidate) -> String,
        durationMS: (Candidate) -> Int
    ) -> Candidate? {
        candidates
            .filter { matches(track: track, title: title($0), artist: artist($0), album: album($0), durationMS: durationMS($0)) }
            .min { durationGap(track: track, durationMS: durationMS($0)) < durationGap(track: track, durationMS: durationMS($1)) }
    }

    /// Length gap in milliseconds for ranking; unknown length ranks last.
    private static func durationGap(track: Track, durationMS: Int) -> Int {
        guard track.durationMS > 0, durationMS > 0 else { return .max }
        return abs(durationMS - track.durationMS)
    }

    private static let versionMarkers = [
        "live", "remix", "伴奏", "dj", "cover", "翻唱", "instrumental", "karaoke",
        "remaster", "重制", "explicit", "clean", "原版", "demo"
    ]

    private static func hasVersionConflict(original: String, candidate: String) -> Bool {
        let originalMarkers = Set(versionMarkers.filter { normalized(original).contains($0) })
        let candidateMarkers = Set(versionMarkers.filter { normalized(candidate).contains($0) })
        return originalMarkers != candidateMarkers
    }

    private static func artistNames(in value: String) -> [String] {
        value.split(whereSeparator: { "/&、,，;；".contains($0) })
            .map { normalized(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map { String($0) }
            .joined()
    }
}
