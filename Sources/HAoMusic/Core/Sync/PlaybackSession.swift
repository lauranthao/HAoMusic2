import Foundation

/// A queue cursor identifies an occurrence, including duplicate songs. A separate
/// current track covers play-next entries and personal FM, outside the main queue.
struct PlaybackSession: Codable, Equatable {
    let accountID: Int?
    let queue: [Track]
    let orderedQueue: [Track]
    let currentIndex: Int
    let currentTrack: Track
    let playNext: [Track]
    let source: PlaySource
    let repeatMode: String
    let shuffled: Bool
    let automaticOrder: Bool
    let isFM: Bool
    let progress: TimeInterval

    /// The stable account identity used by playback sync. `PlatformMusicAPI.identifier`
    /// always returns a negative hash for non-NetEase accounts, while NetEase
    /// userIds are positive; folding both to a positive value keeps one
    /// comparable identity per (provider, userID) without touching the
    /// catalog ids that `identifier` also produces.
    static func canonicalAccountID(_ raw: Int?) -> Int? {
        guard let raw, raw != 0 else { return nil }
        if raw == Int.min { return Int.max }
        return raw < 0 ? -raw : raw
    }

    func validate() throws {
        // Same accountID standard as PlaybackCheckpoint.validate: nil (guest)
        // or any non-zero id. A negative id is a legacy non-NetEase hash, not
        // a corrupt record.
        guard RepeatMode(rawValue: repeatMode) != nil,
              accountID.map({ $0 != 0 }) ?? true else { throw SyncError.invalidRecord }
        try PlaybackQueueSnapshot(self).validate()
        try Self.validatePosition(currentIndex, progress: progress, count: orderedQueue.count)
    }

    static func validatePosition(_ index: Int, progress: TimeInterval, count: Int) throws {
        guard progress.isFinite, progress >= 0, index == -1 || (0..<count).contains(index)
        else { throw SyncError.invalidRecord }
    }

    func validateAccess(accountID: Int?) throws {
        try validate()
        guard let mine = Self.canonicalAccountID(self.accountID),
              let other = Self.canonicalAccountID(accountID),
              mine == other else { throw SyncError.accountMismatch }
    }
}

extension PlaybackSession {
    /// One song table serves all queue occurrences. Full Track equality keeps
    /// distinct metadata for the same song ID instead of silently replacing it.
    private struct Snapshot: Codable {
        let tracks: [Track]
        let queue: [Int]
        let orderedQueue: [Int]
        let currentTrack: Int
        let playNext: [Int]
        let accountID: Int?
        let currentIndex: Int
        let source: PlaySource
        let repeatMode: String
        let shuffled: Bool
        let automaticOrder: Bool
        let isFM: Bool
        let progress: TimeInterval
    }

    init(from decoder: Decoder) throws {
        let snapshot = try Snapshot(from: decoder)
        self.init(accountID: snapshot.accountID,
                  queue: try snapshot.queue.map { try snapshot.tracks.referencedTrack(at: $0) },
                  orderedQueue: try snapshot.orderedQueue.map { try snapshot.tracks.referencedTrack(at: $0) },
                  currentIndex: snapshot.currentIndex,
                  currentTrack: try snapshot.tracks.referencedTrack(at: snapshot.currentTrack),
                  playNext: try snapshot.playNext.map { try snapshot.tracks.referencedTrack(at: $0) },
                  source: snapshot.source, repeatMode: snapshot.repeatMode,
                  shuffled: snapshot.shuffled, automaticOrder: snapshot.automaticOrder,
                  isFM: snapshot.isFM, progress: snapshot.progress)
        try validate()
    }

    func encode(to encoder: Encoder) throws {
        try validate()
        var table = PlaybackTrackTable()
        let queue = queue.map { table.reference(for: $0) }
        let orderedQueue = orderedQueue.map { table.reference(for: $0) }
        let currentTrack = table.reference(for: currentTrack)
        let playNext = playNext.map { table.reference(for: $0) }
        try Snapshot(tracks: table.tracks, queue: queue, orderedQueue: orderedQueue,
                     currentTrack: currentTrack, playNext: playNext, accountID: accountID,
                     currentIndex: currentIndex, source: source, repeatMode: repeatMode,
                     shuffled: shuffled, automaticOrder: automaticOrder, isFM: isFM,
                     progress: progress).encode(to: encoder)
    }
}
