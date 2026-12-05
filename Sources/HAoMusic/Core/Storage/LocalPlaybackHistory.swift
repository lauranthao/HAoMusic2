import Foundation
import os.log

/// Local 最近播放 history (Coda 0.1.5 N8, rewritten for HAo).
///
/// What this device played, on every platform, with no login and no
/// network — so the home and 我的 shelves can show 最近播放 while
/// signed out, and QQ gets a 最近播放 at all (QQ has no server
/// endpoint for it). The cloud list stays per-platform and is reached
/// through the source toggle (`RecentsSource`).
///
/// A track is recorded once it has been audibly playing for 0.25
/// seconds (`LocalHistoryRecorder`, fed from the same sampling hook
/// as the KuGou / cloud reporters — one sampling path, not a second
/// recorder). `PlayCountStore` is untouched: it counts play *starts*
/// (every `startPlaying`, including trials), while this store records
/// audible *listens* — a different event with a different meaning.
///
/// Dedup is by (provider, id), not by bare numeric id: another
/// platform's song may share a numeric id, and a bare-id dedup
/// would evict it. The full `Track` snapshot is stored, so a record
/// renders without a catalog lookup and survives a relaunch.
///
/// Storage is one JSON file next to the play-count store
/// (`ApplicationSupport/playback-history.json`, atomic write +
/// file protection, mirroring `PlayCountStore`). Schema v1:
/// `{version: 1, records: [{provider, song, playedAt}]}`. A corrupt
/// file or an unknown future version loads as empty instead of
/// crashing; `LocalMusicStore.recent.json` (local imports) is a
/// separate file and is not touched.
@MainActor
final class LocalPlaybackHistory: ObservableObject {
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "local-history")
    static let shared = LocalPlaybackHistory()

    /// Coda's cap, kept: the shelf and the full page never show more
    /// than this, and the file never grows past it.
    static let maxRecords = 500

    static nonisolated func defaultFileURL() -> URL {
        HAoPaths.applicationSupport.appendingPathComponent("playback-history.json")
    }

    /// One audible play. `id` is the (provider, id) dedup key.
    struct Record: Codable, Hashable, Identifiable {
        /// The platform this play came from (`MusicProvider` rawValue).
        var provider: String
        var song: Track
        var playedAt: Date
        var id: String { "\(provider):\(song.id)" }
    }

    /// Versioned envelope so a future schema can migrate field-by-field.
    private struct Envelope: Codable {
        var version: Int = 1
        var records: [Record] = []
    }

    private static let currentVersion = 1

    /// Newest first.
    @Published private(set) var records: [Record] = []
    private let fileURL: URL

    init(fileURL: URL = defaultFileURL()) {
        self.fileURL = fileURL
        load()
    }

    /// The platform a track belongs to, for the dedup key. NetEase
    /// tracks carry no platform song, so they read as netease; a local
    /// import would read the same, but the recorder never sees one
    /// (`beginPlaybackReporting` returns early for local tracks).
    static func providerKey(for track: Track) -> String {
        track.platformSong?.source.rawValue ?? MusicProvider.netease.rawValue
    }

    /// The platform's display name for a stored provider key.
    static func providerName(for key: String) -> String {
        MusicProvider(rawValue: key)?.name ?? key
    }

    /// Records one audible play: the track goes to the head, any older
    /// record of the same (provider, id) is dropped, and the list is
    /// capped at `maxRecords`.
    func record(_ track: Track) {
        let key = Self.providerKey(for: track)
        records.removeAll { $0.provider == key && $0.song.id == track.id }
        records.insert(Record(provider: key, song: track, playedAt: Date()), at: 0)
        if records.count > Self.maxRecords { records = Array(records.prefix(Self.maxRecords)) }
        persist()
    }

    /// Clears the local history. Only this device's records go away —
    /// the message on the confirm alert says so.
    func clear() {
        records = []
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version <= Self.currentVersion else {
            records = []
            return
        }
        // First occurrence wins, order kept: a hand-edited file with a
        // duplicated (provider, id) never shows the same song twice.
        var seen = Set<String>()
        records = Array(envelope.records.filter { seen.insert($0.id).inserted }.prefix(Self.maxRecords))
    }

    private func persist() {
        do {
            try DownloadFileProtection.prepareDirectory(fileURL.deletingLastPathComponent())
            let envelope = Envelope(version: Self.currentVersion, records: records)
            try JSONEncoder().encode(envelope).write(to: fileURL, options: .atomic)
            try DownloadFileProtection.protect(fileURL)
        } catch {
            Self.log.error("LocalPlaybackHistory: failed to save: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Listening accumulator

/// Records a track into `LocalPlaybackHistory` once it has been
/// audibly playing for 0.25 seconds. Fed from the periodic time
/// observer through `samplePlaybackReporting`, next to the KuGou and
/// cloud reporters — the same sampling hook, not a second mechanism.
///
/// Only time the media clock actually advances counts: paused or
/// buffering time re-anchors the clock instead of counting, and a
/// seek jumps the media clock without the same wall-clock passing,
/// so the jump is ignored (Coda's `PlaybackListeningAccumulator`
/// guards, rewritten here). A VIP trial snippet never begins: it is
/// a preview, not a play, and the cloud reporter skips it the same
/// way, so the two histories agree on what counts as played.
@MainActor
final class LocalHistoryRecorder {
    /// Audible time that counts as a play.
    private static let audibleThreshold: TimeInterval = 0.25
    private let history: LocalPlaybackHistory
    /// Wall-clock source, injectable so tests can advance time without
    /// waiting for it.
    private let now: () -> Date
    private var track: Track?
    private var audibleSeconds: TimeInterval = 0
    private var lastPosition: TimeInterval?
    private var lastSampleAt: Date?
    private var recorded = false

    init(history: LocalPlaybackHistory = .shared, now: @escaping () -> Date = Date.init) {
        self.history = history
        self.now = now
    }

    /// A new track started sounding. Resets the accumulator; the
    /// previous track's partial time is dropped, not carried over.
    func begin(_ track: Track) {
        self.track = track
        audibleSeconds = 0
        lastPosition = nil
        lastSampleAt = nil
        recorded = false
    }

    /// One tick from the time observer. Records once, the first time
    /// the accumulated audible time reaches the threshold.
    func sample(position: TimeInterval, advancing: Bool) {
        guard let track, !recorded else { return }
        // A paused or buffering player still re-anchors, so the gap
        // never counts as heard.
        defer {
            lastPosition = position
            lastSampleAt = now()
        }
        guard advancing else { return }
        guard let lastPosition, let lastSampleAt else { return }
        let mediaDelta = position - lastPosition
        let elapsed = now().timeIntervalSince(lastSampleAt)
        // A seek jumps the media clock without the same wall-clock
        // passing (or backwards); never count the jump as heard.
        guard mediaDelta >= 0, mediaDelta <= elapsed * 1.25 + 0.5 else { return }
        audibleSeconds += min(mediaDelta, elapsed)
        if audibleSeconds >= Self.audibleThreshold {
            recorded = true
            history.record(track)
        }
    }

    /// The track ended, stopped or was replaced. Partial time is
    /// dropped; a track that never reached the threshold is not
    /// recorded.
    func finish() {
        track = nil
        audibleSeconds = 0
        lastPosition = nil
        lastSampleAt = nil
        recorded = false
    }
}

// MARK: - Recents source

/// Which 最近播放 list the shelves and the full page show. Local
/// (this device, every platform) is the default; cloud is the
/// current platform's own server records. The choice is shared, so
/// the home shelf, the 我的 shelf and the full page always agree.
@MainActor
final class RecentsSource: ObservableObject {
    static let shared = RecentsSource()

    enum Kind: String, Hashable {
        case local, cloud
    }

    private static let defaultsKey = "recents.source"

    @Published var kind: Kind {
        didSet { defaults.set(kind.rawValue, forKey: Self.defaultsKey) }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        kind = Kind(rawValue: defaults.string(forKey: Self.defaultsKey) ?? "") ?? .local
    }

    /// QQ has no recent-plays endpoint, so its cloud list is always
    /// empty — QQ shows local records whatever the stored choice is.
    /// The stored choice is kept, so switching back to another
    /// platform restores it.
    func effectiveKind(for provider: MusicProvider) -> Kind {
        provider == .qq ? .local : kind
    }

    /// The toggle is meaningless where there is no cloud list.
    func showsToggle(for provider: MusicProvider) -> Bool {
        provider != .qq
    }
}
