import Foundation

@testable import HAoMusic

/// Shared builders for the HAoMusic 2.0 phase-6 W2 tests.
///
/// Kept in one file on purpose: the four test files compile into the same
/// HAoMusicTests target, so a helper defined twice would be a redeclaration
/// error. Nothing here copies production logic — these are only constructors
/// and temp-directory bookkeeping for tests.
enum HAoTestSupport {
    /// A plain local track. No platform handles, so no ProviderSong is needed.
    static func track(id: Int, name: String = "Song") -> Track {
        Track(localID: id, name: name, artist: "Artist \(id)", album: "Album", durationMS: 180_000)
    }

    /// A playback session. `orderedQueue` defaults to `queue`; the current
    /// track defaults to `orderedQueue[currentIndex]` when that index is
    /// valid, otherwise to the first queued track (or a fallback track for
    /// an empty queue, e.g. the FM / currentIndex == -1 case).
    static func session(accountID: Int? = 123, queue: [Track], orderedQueue: [Track]? = nil,
                        currentIndex: Int = 0, currentTrack: Track? = nil, playNext: [Track] = [],
                        source: PlaySource = .none, repeatMode: String = "off",
                        shuffled: Bool = false, automaticOrder: Bool = false, isFM: Bool = false,
                        progress: TimeInterval = 0) -> PlaybackSession {
        let ordered = orderedQueue ?? queue
        let current: Track
        if let currentTrack {
            current = currentTrack
        } else if !ordered.isEmpty, (0..<ordered.count).contains(currentIndex) {
            current = ordered[currentIndex]
        } else {
            current = queue.first ?? track(id: 0, name: "Fallback")
        }
        return PlaybackSession(accountID: accountID, queue: queue, orderedQueue: ordered,
                               currentIndex: currentIndex, currentTrack: current, playNext: playNext,
                               source: source, repeatMode: repeatMode, shuffled: shuffled,
                               automaticOrder: automaticOrder, isFM: isFM, progress: progress)
    }

    /// A download job for one local track. Its `id` is a fresh random UUID.
    static func downloadJob(trackID: Int, scope: String = "netease:123") -> DownloadJob {
        DownloadJob(scope: scope, track: track(id: trackID), quality: "flac",
                    owner: "single:\(trackID)", allowsMetered: false)
    }

    /// A fresh temp directory for one test. Callers remove it in `defer`.
    static func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("HAoMusicTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Thrown by test helpers when production returns a result the test did not
/// expect (e.g. a cache commit that did not retain). The XCTFail just before
/// it carries the human-readable detail.
enum TestFailure: Error {
    case unexpectedCommitResult
}
