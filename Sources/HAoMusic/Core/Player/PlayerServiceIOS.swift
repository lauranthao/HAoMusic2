#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// B3: one pre-resolved official URL for the next track — the address the
/// playback resolve chain would find, captured while the current song is
/// ending so the advance installs it instead of resolving again.
struct PreresolvedURL {
    let trackID: Int
    let url: URL
    /// The quality the official chain actually served (NetEase tier), or
    /// nil when the address came from QQ / a platform `songURLs` call,
    /// which report no tier.
    let servedQuality: String?
    /// The source name the official branch would have published
    /// (`unblockSource`), so the pre-resolved install reads the same.
    let sourceName: String?
    /// Whether the address goes through the caching loader (`loadResolvedURL`,
    /// NetEase origin) or installs directly (`installResolvedAsset`, QQ /
    /// platform origin) — the two paths have different caching policies,
    /// and the pre-resolved install must keep the one its origin uses.
    let cacheable: Bool
    let durationMS: Int?
    let createdAt: Date
}

/// Where the current queue came from — used for playback reporting and UI affordances.
enum PlaySource: Codable, Equatable {
    case playlist(Int)
    case album(Int)
    case artist(Int)
    case daily
    case cloud
    case none

    var sourceID: Int {
        switch self {
        case .playlist(let id), .album(let id), .artist(let id): return id
        default: return 0
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for playback-reporting purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The playback engine: queue, shuffle/repeat, personal FM, URL resolution,
/// lyrics, playback reporting. Modeled on YesPlayMusic's Player class, backed by AVPlayer.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

/// Which lyric line is current.
///
/// Every lyric view used to derive this itself, which meant observing the clock
/// and re-rendering on every tick just to discover the line hadn't changed —
/// and for the now-playing page, whose body is the whole immersive layout, that
/// was five full re-evaluations a second. Computing it once here and publishing
/// only on a change turns that into one re-render per lyric line.
@MainActor
final class LyricsCursor: ObservableObject {
    @Published var activeIndex: Int?
}

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    // MARK: - Observable state

    @Published var queue: [Track] = []
    @Published var shuffledQueue: [Track] = []
    @Published var playNextList: [Track] = []
    @Published var currentIndex = -1
    @Published var currentTrack: Track?
    var playbackAccountID: Int?
    @Published var source: PlaySource = .none
    @Published var isPlaying = false
    @Published var isBuffering = false
    /// B2: true while the current track's URL is still being resolved.
    /// `isPlaying` is set before any audio exists, so the transport and
    /// mini player show a spinner while this is set instead of a pause
    /// glyph over silence. Cleared when the resolve task returns; a
    /// superseding `startPlaying` sets it again for its own generation.
    @Published var isResolving = false
    @Published var duration: TimeInterval = 0
    @Published var servedQuality: String?
    @Published var unblockSource: String?
    @Published var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    /// Playback time of the last lyric-cursor evaluation; see
    /// `updateLyricsCursor`.
    var lastLyricsCursorTime: TimeInterval = 0
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published var shuffleEnabled = false
    @Published var volume: Float = 1 {
        didSet {
            engine.volume = volume
            UserDefaults.standard.set(volume, forKey: "player.volume")
        }
    }

    @Published var isFMMode = false

    /// 05-F11: the latest FM fetch / advance failure, for the CarPlay
    /// Roaming tab to render as its error state (its empty view / retry
    /// row read this — the tab cannot see a phone toast). Set by
    /// `fmAdvance` / `handleUnplayable` in FM mode, cleared by the next
    /// FM advance attempt. Only meaningful while `isFMMode` is true.
    @Published var fmErrorMessage: String?
    @Published var fmUpcoming: [Track] = []
    /// The Qishui scene feed being walked by FM; nil when FM is NetEase
    /// 私人漫游 or not running. Cleared by any explicit play() / startFM().
    var qishuiFeedState: QishuiFeedState?
    /// The platform the current FM session draws from (Phase 4 FM
    /// roaming). Nil = the current account's platform. Published so
    /// the FM page's provider badge updates with it. Set by
    /// startFM(provider:); cleared by any explicit play() or an
    /// account change, so FM never silently keeps roaming on a
    /// platform the listener has left.
    @Published var fmProvider: MusicProvider?
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published var recentContexts: [PlayContext] = []
    @Published var lyrics: ParsedLyrics?
    @Published var activePanel: RightPanel?
    @Published var showNowPlaying = false

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    // MARK: - Engine

    let engine = AVPlayer()
    /// Startup copy of the mix-with-others switch; the live session is only
    /// reconfigured when the switch moves away from this value.
    var sessionMixesWithOthers = SettingsManager.shared.mixWithOtherApps
    var mixSettingObservation: AnyCancellable?
    var lastPlaybackCheckpoint = ContinuousClock.now

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        let t = engine.currentTime().seconds
        return t.isFinite ? t : progress
    }
    var timeObserver: Any?
    var endObserver: NSObjectProtocol?
    var audioResourceLoader: CachingAudioResourceLoader?
    var pendingAudioResourceLoader: CachingAudioResourceLoader?
    var audioCacheLease: UUID?
    var statusObservation: NSKeyValueObservation?
    var itemStatusObservation: NSKeyValueObservation?
    var resolveGeneration = 0
    /// B11: the one waiter for an installed item's outcome, if any. The
    /// KVO callback on `item.status` (or the 12 s timeout) resumes it, so
    /// `waitForItemOutcome` no longer polls. At most one waiter exists:
    /// a superseding `startPlaying` resumes any pending one with
    /// `.superseded` before the new resolve begins.
    var pendingOutcomeContinuation: CheckedContinuation<ResolvedURLLoadResult, Never>?
    var pendingOutcomeGeneration: Int?
    /// B3: the next track's official URL, resolved while the current song
    /// is ending so the advance does not wait on the network. Keyed by
    /// track id and time-boxed (60 s); a stale entry is never installed.
    /// Only the official chain is pre-resolved — never the unlock chain,
    /// whose toasts and failure-memory writes belong to real playback.
    var preresolvedURL: PreresolvedURL?
    var preresolveTask: Task<Void, Never>?
    /// A seek made while no item is installed yet (resolving): the time
    /// observer would otherwise pull `progress` back to 0, and the load
    /// would start from the captured `resumeAt` (01-F09). The install
    /// consumes this once; a new `startPlaying` voids it.
    var pendingSeekPosition: TimeInterval?
    var consecutiveFailures = 0
    /// Stall watchdog (Phase 4 — the Phase 0 QQ gap: an installed item
    /// buffering forever had no switch trigger). The time observer
    /// feeds it the position every 0.2 s; when the position has not
    /// advanced for 10 s while a track is playing with an item
    /// installed, it fires openAnotherSource once for that track.
    /// Resolving (no item yet) has its own 12 s outcome timeout, and
    /// a paused or scrubbing track is not a stall.
    var stallLastPosition: TimeInterval = 0
    var stallSince: ContinuousClock.Instant?
    var stallTrackID: Int?
    var stallFallbackTrackID: Int?
    static let resolveLog = Logger(subsystem: "sb.moe.kumone", category: "playback")
    var attemptedUnblockSources: Set<AudioSourceID> = []
    var currentUnblockSourceID: AudioSourceID?
    /// The custom source the playing song was pinned to by a manual
    /// source choice (Phase 7, N15). A track change clears it; a retry
    /// re-asks the same pin. Nil = no pin (automatic).
    var pinnedSource: PinnedPlaybackSource?
    /// True while a manual source switch is resolving its new stream.
    /// The picker shows "正在切换音源…" while this is set.
    @Published var isSwitchingAudioQuality = false
    /// Failures the current track already hit, merged into the toast when
    /// the track finally cannot play: the official reason plus one line
    /// per source that was tried and failed.
    var playbackFailure: PlaybackFailure?
    /// The resolve generation whose third-party stream is being opened
    /// right now: while it is set, the engine's failure callback must not
    /// fire the ordinary failure path — the open loop owns the retry.
    var openingUnblockGeneration: Int?
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    var advancingAfterFailure = false
    /// Play reporting for the track now playing, one reporter per pipeline:
    /// NetEase clientlog, KuGou start/end + history, Qishui/Bodian history.
    /// The reporters guard provider and login themselves; `historySession`
    /// is the NetEase play in progress, if any.
    let historyReporter = PlaybackHistoryReporter()
    let kugouReporter = KugouPlaybackReporter()
    let cloudHistoryReporter = CloudHistoryReporter()
    /// Local 最近播放 (Phase 1): records a track into
    /// `LocalPlaybackHistory` once it has been audibly playing for
    /// 0.25 seconds, from the same sampling hook as the reporters
    /// above — no login, no network, trials excluded like the cloud
    /// reporter.
    let localHistoryRecorder = LocalHistoryRecorder()
    var historySession: PlaybackHistoryReporter.Session?

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    var offlinePlaybackLease: OfflinePlaybackLease?
    var offlineScan: Task<Void, Never>?
    var offlineScanID = UUID()
    var networkState = DownloadNetworkState.unknown
    var networkObservation: AnyCancellable?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    var pendingAutoAdvance = false
    var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    let queuePrefetcher = QueuePrefetcher()
    var prefetchObservations: Set<AnyCancellable> = []
    var prefetchUpdateScheduled = false

    enum ResolvedURLLoadResult {
        case loaded
        case superseded
        /// The item was installed but its stream never opened.
        case failed
    }

    // MARK: - Stored state declared in the split-out sections
    //
    // These stored properties stay in this file with the rest of the
    // stored state (0.3.0 Phase 10 B-leg split); only the methods that
    // use them moved to the PlayerServiceIOS+<Area>.swift files.

    static let recentContextsLimit = 6

    /// 03-F19: while an account switch is clearing local state, sync
    /// publishing must see no session at all. `SyncService` reads this
    /// property through its `playbackContext` closure, so returning nil
    /// here is the explicit stop: no publish that reads the context from
    /// here on can pick up the old account's queue. Set first in
    /// `resetForMusicAccountChange`, cleared only after the cleared state
    /// is flushed to disk (see there). Never set on the normal cut-song /
    /// pause paths, so ordinary publishing is unaffected.
    var playbackSyncSuppressed = false

    /// R4 test seam: counts `persistState()` invocations so tests can
    /// assert a scrub seek persists nothing and an explicit seek persists
    /// once. Production never reads it. The 0.2 s observer can only add
    /// to it after a 20 s checkpoint gap, never between two synchronous
    /// reads on the main actor.
    var persistStateCallCount = 0

    static var stateFileURL: URL {
        HAoDirectories.applicationSupport().appendingPathComponent("player-state.json")
    }

    private init() {
        engine.actionAtItemEnd = .pause
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.pause()
        }
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
        engine.volume = volume
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off

        #if os(iOS)
        do {
            try setSessionCategory(mixing: sessionMixesWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            Self.resolveLog.error("Failed to activate audio session: \(String(describing: error), privacy: .public)")
        }

        // The mix switch takes effect immediately, without restarting playback.
        mixSettingObservation = SettingsManager.shared.$mixWithOtherApps
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.applyMixSetting() }
            }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                      reason == .oldDeviceUnavailable, self.isPlaying else { return }
                self.pause()
            }
        }
        // The media server can die and restart under us (long background
        // sessions, repeated plug/unplug): the player then goes silently
        // dead while still claiming to play (05-F12). Rebuild the
        // session on either notice, and resume from the breakpoint once
        // the server is back.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildAudioSession()
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
        #endif

        timeObserver = engine.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                self.samplePlaybackReporting()

                // Lyrics need this cadence to stay in sync; the cursor itself
                // only publishes when the line actually changes.
                self.updateLyricsCursor(at: seconds)

                // The scrubber does not. Publishing the position every tick
                // re-renders it — and SwiftUI rebuilds the display list for the
                // whole tree each time — to move the thumb a fraction of a
                // pixel. Half a second is still smoother than the eye needs.
                // With no item installed the clock reads 0: never let that
                // overwrite a position the listener just sought to while
                // the next song was still resolving (01-F09).
                if self.engine.currentItem != nil, abs(seconds - self.progress) > 0.45 {
                    self.progress = seconds
                    NowPlayingManager.shared.updateElapsed(seconds, rate: self.isPlaying ? 1 : 0)
                }
                // B3: the song is ending — resolve the next track's official
                // URL now, so the advance installs it instead of waiting on
                // the network. The helper no-ops outside the last 10 s.
                self.maybePreresolveNext()
                // Stall watchdog (Phase 4): an installed item that stops
                // advancing gets one fallback attempt per track.
                self.checkPlaybackStall(at: seconds)
                if self.isPlaying, self.lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) {
                    self.persistState()
                }
            }
        }

        statusObservation = engine.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                self?.isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            }
        }

        NowPlayingManager.shared.attach(to: self, avPlayer: engine)
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
        }
        observePrefetchInputs()
        // The cache keeps its default limit until something writes to it, and
        // trims to that on every release; a cache-only session must not lose
        // songs on the way.
        if SettingsManager.shared.enableAudioCache {
            Task { try? await AudioCache.shared.enforce(maximumSizeMB: await SettingsManager.shared.effectiveAudioCacheSizeMB()) }
        }
        // Auto source preference (Phase 7, N15): once per track, offer
        // a strictly better custom source when the serving tier is
        // below Hi-Res. Attached last: it only observes, never drives
        // the restore.
        AutoSourcePreference.shared.startObserving(player: self)
        restoreState()
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    var wasPlayingBeforeInterruption = false
}
#endif
