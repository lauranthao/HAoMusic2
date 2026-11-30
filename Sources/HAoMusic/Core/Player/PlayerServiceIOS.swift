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

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track?
    private var playbackAccountID: Int?
    @Published private(set) var source: PlaySource = .none
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var servedQuality: String?
    @Published private(set) var unblockSource: String?
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    /// Playback time of the last lyric-cursor evaluation; see
    /// `updateLyricsCursor`.
    private var lastLyricsCursorTime: TimeInterval = 0
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false
    @Published var volume: Float = 1 {
        didSet {
            engine.volume = volume
            UserDefaults.standard.set(volume, forKey: "player.volume")
        }
    }

    @Published private(set) var isFMMode = false

    /// 05-F11: the latest FM fetch / advance failure, for the CarPlay
    /// Roaming tab to render as its error state (its empty view / retry
    /// row read this — the tab cannot see a phone toast). Set by
    /// `fmAdvance` / `handleUnplayable` in FM mode, cleared by the next
    /// FM advance attempt. Only meaningful while `isFMMode` is true.
    @Published private(set) var fmErrorMessage: String?
    @Published private(set) var fmUpcoming: [Track] = []
    /// The Qishui scene feed being walked by FM; nil when FM is NetEase
    /// 私人漫游 or not running. Cleared by any explicit play() / startFM().
    private var qishuiFeedState: QishuiFeedState?
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics?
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

    private let engine = AVPlayer()
    /// Startup copy of the mix-with-others switch; the live session is only
    /// reconfigured when the switch moves away from this value.
    private var sessionMixesWithOthers = SettingsManager.shared.mixWithOtherApps
    private var mixSettingObservation: AnyCancellable?
    private var lastPlaybackCheckpoint = ContinuousClock.now

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        let t = engine.currentTime().seconds
        return t.isFinite ? t : progress
    }
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var audioResourceLoader: CachingAudioResourceLoader?
    private var pendingAudioResourceLoader: CachingAudioResourceLoader?
    private var audioCacheLease: UUID?
    private var statusObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var resolveGeneration = 0
    /// A seek made while no item is installed yet (resolving): the time
    /// observer would otherwise pull `progress` back to 0, and the load
    /// would start from the captured `resumeAt` (01-F09). The install
    /// consumes this once; a new `startPlaying` voids it.
    private var pendingSeekPosition: TimeInterval?
    private var consecutiveFailures = 0
    private static let resolveLog = Logger(subsystem: "sb.moe.kumone", category: "playback")
    private var attemptedUnblockSources: Set<AudioSourceID> = []
    private var currentUnblockSourceID: AudioSourceID?
    /// Failures the current track already hit, merged into the toast when
    /// the track finally cannot play: the official reason plus one line
    /// per source that was tried and failed.
    private var playbackFailure: PlaybackFailure?
    /// The resolve generation whose third-party stream is being opened
    /// right now: while it is set, the engine's failure callback must not
    /// fire the ordinary failure path — the open loop owns the retry.
    private var openingUnblockGeneration: Int?
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    /// Play reporting for the track now playing, one reporter per pipeline:
    /// NetEase clientlog, KuGou start/end + history, Qishui/Bodian history.
    /// The reporters guard provider and login themselves; `historySession`
    /// is the NetEase play in progress, if any.
    private let historyReporter = PlaybackHistoryReporter()
    private let kugouReporter = KugouPlaybackReporter()
    private let cloudHistoryReporter = CloudHistoryReporter()
    private var historySession: PlaybackHistoryReporter.Session?

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    private var offlineActivatedScope: String?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false

    private enum ResolvedURLLoadResult {
        case loaded
        case superseded
        /// The item was installed but its stream never opened.
        case failed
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
            print("Failed to activate audio session: \(error)")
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
        offlineActivatedScope = AccountStore.shared.offlineScope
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
        restoreState()
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false

    /// The one place the audio session category is set. Mixing needs the
    /// default policy: `.longFormAudio` and `.mixWithOthers` cannot coexist,
    /// so switching to mixing drops the policy back to `.default`; switching
    /// off restores the long-form session this app started with.
    private func setSessionCategory(mixing: Bool) throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default,
            policy: mixing ? .default : .longFormAudio,
            options: mixing ? .mixWithOthers : [])
    }

    /// Applies a change of the mix switch to the live session. Changing the
    /// policy can re-route the output, so a playing engine is stopped first
    /// and restarted afterwards; a failed switch writes the toggle back to
    /// the value the session still has, so the UI snaps back by itself.
    private func applyMixSetting() {
        let mixing = SettingsManager.shared.mixWithOtherApps
        guard mixing != sessionMixesWithOthers else { return }
        let wasPlaying = isPlaying
        if wasPlaying { engine.pause() }
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            SettingsManager.shared.mixWithOtherApps = sessionMixesWithOthers
            ToastCenter.shared.show("无法切换播放方式，请稍后重试")
            if wasPlaying { engine.play() }
            return
        }
        if wasPlaying {
            engine.play()
            isPlaying = true
            NowPlayingManager.shared.updateElapsed(progress, rate: 1)
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // The system already silenced us; sync our state and UI.
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                persistState()
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume) else {
                // Not resuming: clear the flag here, or a later interruption
                // that *does* carry .shouldResume would revive a song the
                // listener already paused by hand (05-F09).
                wasPlayingBeforeInterruption = false
                return
            }
            wasPlayingBeforeInterruption = false
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.play()
            isPlaying = true
            NowPlayingManager.shared.updateElapsed(progress, rate: 1)
        @unknown default:
            break
        }
    }
    #endif

    #if os(iOS)
    /// Rebuilds the audio session after the media server died (05-F12).
    /// Best effort only: while the server is still lost the calls fail,
    /// and the reset notice below retries them once it is back.
    private func rebuildAudioSession() {
        try? setSessionCategory(mixing: sessionMixesWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    /// Media services reset: the old player item is dead, so resume from
    /// the breakpoint the same way an interruption resumes — re-resolve
    /// and play from `progress`. Paused with a dead item, drop the item
    /// so the next play press re-resolves instead of no-op playing it.
    private func handleMediaServicesReset() {
        rebuildAudioSession()
        guard let track = currentTrack else { return }
        if isPlaying {
            startPlaying(track, resumeAt: progress, manual: false)
        } else if engine.currentItem != nil {
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if let context { recordRecent(context) }
        isFMMode = false
        qishuiFeedState = nil
        fmUpcoming = []
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        startPlaying(activeQueue[currentIndex], manual: true)
    }

    func playTrack(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track, manual: true)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
        }
        persistState()
    }

    func togglePlayPause() {
        guard let track = currentTrack else { return }
        if isPlaying {
            pause()
            return
        } else if engine.currentItem == nil {
            // Restored session: re-resolve the source. A track already at
            // its end (queue tail drained, or restored at the end) restarts
            // from the top instead of seeking to its last instant and
            // ending again at once.
            let resumeAt = progress >= duration - 0.5 ? 0 : progress
            startPlaying(track, resumeAt: resumeAt, manual: true)
            return
        } else {
            engine.play()
            isPlaying = true
            beginPlaybackReporting()
        }
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }

    func pause() {
        engine.pause()
        isPlaying = false
        AudioSpectrum.shared.reset()
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
        persistState()
    }

    func next() {
        advanceToNext(userInitiated: true)
    }

    func previous() {
        if isFMMode { return }
        if progress > 4 || activeQueue.isEmpty {
            seek(to: 0)
            return
        }
        var idx = currentIndex - 1
        if idx < 0 {
            guard repeatMode == .all else {
                seek(to: 0)
                return
            }
            idx = activeQueue.count - 1
        }
        currentIndex = idx
        startPlaying(activeQueue[idx], manual: true)
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// The lead makes a line light up just before it is sung.
    ///
    /// The periodic observer's time jitters by a few tens of milliseconds,
    /// and a line boundary crossed on jitter alone used to flip the
    /// highlight back and forth. A one-line step backwards is therefore held
    /// unless the clock itself jumped backwards with it — a real seek — or
    /// the jump spans more than one line. This is a hold, not a re-anchored
    /// clock: there is no slew here, and a backwards seek smaller than the
    /// threshold only shows the earlier line once playback crosses back
    /// into it.
    private func updateLyricsCursor(at seconds: TimeInterval) {
        let index = lyrics?.activeIndex(at: seconds + 0.2)
        defer { lastLyricsCursorTime = seconds }
        if let index, let current = lyricsCursor.activeIndex, index == current - 1,
           seconds > lastLyricsCursorTime - 0.5 {
            return
        }
        if index != lyricsCursor.activeIndex {
            lyricsCursor.activeIndex = index
        }
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        cloudHistoryReporter.discontinuity()
        kugouReporter.willSeek(position: livePlaybackTime)
        progress = seconds
        updateLyricsCursor(at: seconds)
        // No item yet (still resolving): the engine seek below is a no-op,
        // so remember the target for the install to pick up (01-F09).
        // A live item takes the seek itself and voids any stale target.
        pendingSeekPosition = engine.currentItem == nil ? seconds : nil
        engine.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            guard let completion else { return }
            Task { @MainActor in completion() }
        }
        NowPlayingManager.shared.updateElapsed(seconds, rate: isPlaying ? 1 : 0)
        persistState()
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        shuffleEnabled.toggle()
        persistState()
        guard let current = currentTrack else { return }
        if shuffleEnabled {
            reshuffle(keeping: current)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        repeatMode = repeatMode.next
        persistState()
    }

    /// Single-button mode cycle for the iOS minimal transport row:
    /// sequential → loop all → loop one → shuffle → sequential.
    func cyclePlaybackMode() {
        guard !isFMMode else { return }
        if shuffleEnabled {
            toggleShuffle()
            repeatMode = .off
        } else {
            switch repeatMode {
            case .off:
                repeatMode = .all
            case .all:
                repeatMode = .one
            case .one:
                repeatMode = .off
                toggleShuffle()
            }
        }
        persistState()
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track, manual: true)
            return
        }
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track, manual: true)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            persistState()
            return
        }
        if let idx = queue.firstIndex(where: { $0.id == track.id }), track.id != currentTrack?.id {
            queue.remove(at: idx)
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.id == track.id }), track.id != currentTrack?.id {
            shuffledQueue.remove(at: idx)
        }
        persistState()
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset):
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track, manual: true)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
        persistState()
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
        persistState()
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    func startFM() {
        guard !isFMMode || !isPlaying else { return }
        if MusicProviderContext.shared.current == .qq { PlatformMusicAPI.shared.resetQQFM() }
        qishuiFeedState = nil
        fmUpcoming = []
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance(manual: true) }
        persistState()
    }

    /// Starts a Qishui listening scene: the first feed page plays as a
    /// queue, and FM keeps pulling the next pages as the queue drains.
    func playQishuiScene(_ scene: QishuiListeningScene) {
        guard MusicProviderContext.shared.current == .qishui else { return }
        pause()
        let state = QishuiMusicAPI.shared.feedState(.scene(scene))
        // The feed fetch outlives a platform switch: re-check the ticket
        // after every await, or a scene fetched under Qishui starts
        // playing after the listener already left for another platform.
        let ticket = MusicProviderContext.shared.ticket
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await QishuiMusicAPI.shared.feedPage(state)
                try MusicProviderContext.shared.check(ticket)
                guard !page.songs.isEmpty else {
                    ToastCenter.shared.show(String(localized: "此场景暂无推荐歌曲"))
                    return
                }
                let tracks = try PlatformMusicAPI.shared.tracks(page.songs)
                try MusicProviderContext.shared.check(ticket)
                self.play(tracks: tracks, source: .none)
                self.qishuiFeedState = page.state
                self.isFMMode = true
            } catch is CancellationError {
                return
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance(manual: true) }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance(manual: true)
            do {
                try await MusicAPI.fmTrash(id: track.id)
            } catch {
                // A silent try? used to leave the listener believing the
                // song was marked "don't like" while the server never
                // recorded it (01-F12): say so, like toggleLike does.
                Self.resolveLog.error("FM trash failed: \(String(describing: error))")
                ToastCenter.shared.show(String(localized: "标记“不喜欢”失败，请稍后重试"))
            }
        }
    }

    /// 05-F11: report an FM failure where the listener can see it. The
    /// message is published for the CarPlay FM tab (which renders it as
    /// the tab's error state) and a phone toast is only the fallback when
    /// CarPlay is not connected — never both, so the driver never gets a
    /// toast in their pocket instead of a message on the car screen, and
    /// the phone never shows a toast duplicating the tab.
    private func reportFMFailure(_ message: String) {
        fmErrorMessage = message
        guard !isCarPlayConnected else { return }
        ToastCenter.shared.show(message)
    }

    /// Whether a CarPlay session is live right now.
    private var isCarPlayConnected: Bool {
        UIApplication.shared.connectedScenes.contains { $0 is CPTemplateApplicationScene }
    }

    private func fmAdvance(manual: Bool = false) async {
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        // A new advance starts clean; a failure below re-sets it.
        fmErrorMessage = nil
        if fmUpcoming.isEmpty {
            if qishuiFeedState != nil {
                // Qishui scene feed continues page by page.
                if let page = try? await QishuiMusicAPI.shared.feedPage(qishuiFeedState!) {
                    qishuiFeedState = page.state
                    fmUpcoming = (try? PlatformMusicAPI.shared.tracks(page.songs)) ?? []
                }
                if fmUpcoming.isEmpty {
                    qishuiFeedState = nil
                    reportFMFailure(String(localized: "此场景暂无更多推荐"))
                    return
                }
            } else {
                for attempt in 0..<3 {
                    if let tracks = try? await fetchFMTracks(), !tracks.isEmpty {
                        fmUpcoming = tracks
                        break
                    }
                    if attempt == 2 {
                        reportFMFailure(String(localized: "获取私人漫游数据失败"))
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        guard !fmUpcoming.isEmpty else { return }
        let track = fmUpcoming.removeFirst()
        pendingAutoAdvance = true
        startPlaying(track, manual: manual)
        if fmUpcoming.count < 1 {
            if qishuiFeedState != nil {
                if let page = try? await QishuiMusicAPI.shared.feedPage(qishuiFeedState!) {
                    qishuiFeedState = page.state
                    fmUpcoming.append(contentsOf: (try? PlatformMusicAPI.shared.tracks(page.songs)) ?? [])
                }
            } else if let more = try? await fetchFMTracks() {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    /// FM feed per provider: NetEase 私人漫游, QQ 雷达 / 猜你喜欢,
    /// KuGou 私人 FM, Bodian 推荐. Qishui scenes run through the feed
    /// state in fmAdvance instead of this helper.
    private func fetchFMTracks() async throws -> [Track] {
        if MusicProviderContext.shared.current == .netease { return try await MusicAPI.personalFM() }
        return try await PlatformMusicAPI.shared.personalFM()
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool) {
        if usesOfflineQueue, !nextCandidates().isEmpty {
            pendingAutoAdvance = !userInitiated
            advanceOffline()
            return
        }
        if isFMMode {
            Task { await fmAdvance(manual: userInitiated) }
            return
        }
        if !playNextList.isEmpty {
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track, manual: userInitiated)
            return
        }
        guard !activeQueue.isEmpty else { return }
        var idx = currentIndex + 1
        if idx >= activeQueue.count {
            guard repeatMode == .all else {
                if userInitiated {
                    ToastCenter.shared.show(String(localized: "已经是最后一首了"))
                } else {
                    // Queue tail, natural end: drain the finished item so
                    // a later tap on play re-resolves instead of no-op
                    // playing a spent item (and opening a fresh reporting
                    // session for a song already heard whole), and reset
                    // the clock so it restarts from the top.
                    isPlaying = false
                    progress = 0
                    engine.replaceCurrentItem(with: nil)
                    releaseCurrentPlaybackResources()
                    NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                    persistState()
                }
                return
            }
            idx = 0
        }
        currentIndex = idx
        pendingAutoAdvance = !userInitiated
        startPlaying(activeQueue[idx], manual: userInitiated)
    }

    private func handleItemEnded() {
        finishPlaybackReporting(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            return
        }

        if !isPlaying {
            // Ended while paused: the item is spent and no further end
            // event will arrive, so converge to the tail stopped state
            // instead of leaving a dead item behind (01-F10). Draining
            // it sends the next play press down the re-resolve branch,
            // which restarts from the top (see togglePlayPause).
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
            return
        }

        if repeatMode == .one, !isFMMode {
            seek(to: 0)
            engine.play()
            isPlaying = true
            beginPlaybackReporting()
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0,
                              manual: Bool = false) {
        // A track the listener picked, skipped to or retried by hand gets
        // its failure memory cleared before resolving: a source that died
        // once must not be skipped on the strength of that one failure.
        // Automatic advances keep the memory, so a dead song is skipped fast.
        if manual {
            Task { await UnblockFailureMemory.shared.remove(source: .custom, trackID: track.id) }
        }
        // A song imported on this device goes on the on-device recent-plays
        // record; it has no platform history to report to (see
        // beginPlaybackReporting).
        if LocalMusicStore.shared.isLocal(track.id) {
            LocalMusicStore.shared.recordPlayed(track.id)
        }
        playbackFailure = nil
        openingUnblockGeneration = nil
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        pendingAudioResourceLoader?.cancel()
        pendingAudioResourceLoader = nil
        finishPlaybackReporting(completed: false)
        // A new track voids a seek aimed at the previous resolve (01-F09);
        // a seek made during *this* resolve is stored again by seek().
        pendingSeekPosition = nil
        // Silence the outgoing song now rather than when the next one is
        // ready: resolving its URL can take seconds, and meanwhile the old
        // item would keep playing under the new song's title and lyrics.
        if engine.currentItem != nil {
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
        }
        currentTrack = track
        playbackAccountID = PlaybackSession.canonicalAccountID(AccountStore.shared.profile?.userId)
        progress = resumeAt
        duration = track.duration
        servedQuality = nil
        unblockSource = nil
        currentUnblockSourceID = nil
        attemptedUnblockSources.removeAll()
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        isTrial = false
        lyrics = nil
        isPlaying = true
        lyricsCursor.activeIndex = nil
        lastLyricsCursorTime = 0
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        // The cache writes this track starts belong to the account playing
        // now: register it before the resolve task exists, so the loader
        // and prefetcher stamp their writes with this scope (03-F01).
        AudioCache.shared.setCurrentScope(accountScope: offlineAccountScope,
                                          provider: MusicProviderContext.shared.current.rawValue)
        // Nothing is sounding yet — the URL is still resolving — so the
        // lock screen must not claim playback until the asset is in.
        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration, playbackRate: 0)
        persistState()

        Task {
            await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt)
        }
        Task {
            await loadLyrics(for: track, generation: generation)
        }
    }

    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    /// - Parameter officialFailed: set by the mid-stream retry: the track's
    ///   own platform already gave an address that died, so its branches
    ///   are skipped and the unlock chain runs instead.
    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0,
                                officialFailed: Bool = false,
                                officialError: Error? = nil,
                                requiresActivePlayback: Bool = false) async {
        let quality = SettingsManager.shared.audioQuality.rawValue
        let allowsUnblock = SettingsManager.shared.canResolveUnblockedTracks
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies
        // The best explanation of why the official chain failed, first
        // refusal wins: a QQ/vkey or platform refusal outranks the
        // NetEase fallback's, and a mid-stream death outranks both.
        var officialReason: String? = officialError.map(PlaybackFailure.describe)
        guard !requiresActivePlayback || isPlaying else { return }

        // A song imported on this device plays straight from its file: no
        // account, no network, no quality ladder, no unlock chain. This sits
        // ahead of the download lease so a local song never waits on it.
        if !skipsLocalCopies, let localURL = LocalMusicStore.shared.fileURL(for: track.id) {
            _ = await installResolvedAsset(AVURLAsset(url: localURL), for: track, generation: generation,
                                           durationMS: track.durationMS, resumeAt: resumeAt, isLocalFile: true)
            return
        }

        // A downloaded copy beats the network, and is all there is without one.
        if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease) {
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        if cacheEnabled {
            do {
                // A copy from a third-party source is not played ahead of
                // the service: it was cached when the service once refused
                // the song, often for a moment, and would otherwise stand in
                // for it from then on. It is still played below, once the
                // service refuses again.
                if let cached = try await AudioCache.shared.entry(
                    for: track.id,
                    requestedQuality: quality,
                    allowsUnblock: false,
                    accountScope: offlineAccountScope,
                    provider: MusicProviderContext.shared.current.rawValue
                ) {
                    guard generation == resolveGeneration else { return }
                    let lease = await AudioCache.shared.retain(cached)
                    guard generation == resolveGeneration else {
                        releaseAudioCacheLease(lease)
                        return
                    }
                    servedQuality = cached.metadata.servedQuality
                    if case .unblock(let source) = cached.metadata.source {
                        unblockSource = source
                    }
                    _ = await installResolvedAsset(
                        AVURLAsset(url: cached.fileURL),
                        for: track,
                        generation: generation,
                        durationMS: nil,
                        cacheLease: lease,
                        resumeAt: resumeAt
                    )
                    return
                }
            } catch {
                print("Audio cache lookup failed: \(error)")
            }
        }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, allowsUnblock: allowsUnblock, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
            unavailableOffline(track, generation: generation)
            return
        }

        // A QQ search result plays straight from QQ (vkey flow) — it has
        // no NetEase id to resolve, so the request below would be wasted.
        // If vkey refuses (a VIP-only song over anonymous auth), fall
        // through to the normal chain, which may still find the song on
        // another source.
        if !officialFailed, let qqMid = track.qqMid, !qqMid.isEmpty {
            do {
                let resolved = try await QQMusicAPI.shared.playback(songmid: qqMid, mediaMid: track.qqMediaMid,
                                                                    quality: ProviderAudioQuality(rawValue: quality) ?? .current)
                if let urlString = resolved.result?.url, let url = track.remotePlaybackURL(urlString) {
                    unblockSource = String(localized: "QQ 音乐")
                    _ = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                   durationMS: track.durationMS > 0 ? track.durationMS : nil, resumeAt: resumeAt)
                    return
                }
                if let refusal = resolved.refusal, officialReason == nil {
                    officialReason = refusal.localizedDescription
                }
            } catch {
                if !(error is CancellationError), officialReason == nil {
                    officialReason = PlaybackFailure.describe(error)
                }
            }
        }

        // A KuGou / Qishui / Bodian track plays straight from its own
        // service, like the QQ branch above. Failure falls through to the
        // normal chain, which may still find the song on another source.
        if !officialFailed, let song = track.platformSong, song.source != .qq, song.source != .netease {
            do {
                if let data = try await PlatformMusicAPI.shared.songURLs(ids: [track.id], level: quality).first,
                   let urlString = data.url, !urlString.isEmpty, let url = track.remotePlaybackURL(urlString) {
                    unblockSource = song.source.name
                    _ = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                   durationMS: track.durationMS > 0 ? track.durationMS : nil, resumeAt: resumeAt)
                    return
                }
            } catch {
                // A single-track refusal, thrown rather than swallowed:
                // keep it as the official reason for the toast.
                if !(error is CancellationError), officialReason == nil {
                    officialReason = PlaybackFailure.describe(error)
                }
            }
        }

        var data: SongURLData?
        do {
            if !officialFailed {
                // The requested tier, then standard — and when no tier
                // returns an address, the first refusal record, so the
                // caller can say why (its code/fee) rather than only that
                // playback failed.
                data = try await MusicAPI.preferredSongURL(ids: [track.id], level: quality)
            }
        } catch {
            guard generation == resolveGeneration else { return }
            if !(error is CancellationError) {
                if officialReason == nil { officialReason = PlaybackFailure.describe(error) }
                Self.resolveLog.error("Playback URL for \(track.id) failed: \(String(describing: error))")
            }
            // A download covers a request that died on the network. Anything
            // else goes on below: a cached copy, then third-party sources.
            if ConnectivityFailure.matches(error) {
                if let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                    await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                    return
                }
                guard generation == resolveGeneration else { return }
                if usesOfflineQueue {
                    if cacheEnabled, await loadFallbackCache(for: track, generation: generation, allowsUnblock: allowsUnblock, resumeAt: resumeAt) { return }
                    guard generation == resolveGeneration else { return }
                    unavailableOffline(track, generation: generation)
                    return
                }
            }
        }
        guard generation == resolveGeneration else { return }

        // The service answered without an address: keep its code/fee so
        // the toast can say why, instead of only that playback failed.
        if let data, data.url?.isEmpty ?? true, officialReason == nil {
            officialReason = NeteaseRefusal.describe(code: data.code, fee: data.fee)
        }

        var resolvedURL: URL?
        if let urlString = data?.url {
            resolvedURL = track.remotePlaybackURL(urlString)
        }

        // The service refused, or offers only a trial: a copy already cached,
        // of the service's own at another quality or of a third-party source,
        // plays before third-party sources are asked again. Trials are never
        // cached, so a cached copy of a trial song is the whole song.
        if resolvedURL == nil || data?.freeTrialInfo != nil, cacheEnabled,
           await loadFallbackCache(for: track, generation: generation, allowsUnblock: allowsUnblock, resumeAt: resumeAt) {
            return
        }
        guard generation == resolveGeneration else { return }

        // The service refused — try third-party sources (unblock-style).
        if resolvedURL == nil || data?.freeTrialInfo != nil, allowsUnblock {
            if await resolveAndLoadUnblocked(track, generation: generation, resumeAt: resumeAt) { return }
        }
        guard generation == resolveGeneration else { return }

        // The cache was already searched above, before third-party sources.
        guard let url = resolvedURL else {
            // Nothing anywhere could play: fold the official reason into
            // the running failure account and show the multi-line toast.
            let official = officialReason
                ?? (data?.freeTrialInfo != nil ? String(localized: "仅提供试听片段") : nil)
                ?? track.playability(privilege: nil,
                                    isLoggedIn: AccountStore.shared.isLoggedIn,
                                    vipType: AccountStore.shared.vipType).reason
                ?? (track.platformSong == nil
                    ? NeteaseRefusal.describe(code: data?.code, fee: data?.fee ?? 0)
                    : String(localized: "没有返回播放地址"))
            noteFailure(for: track, official: official)
            handleUnplayable()
            return
        }

        servedQuality = data?.level
        if data?.freeTrialInfo != nil {
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"))
        }
        _ = await loadResolvedURL(track, url: url, durationMS: data?.time, generation: generation, resumeAt: resumeAt)
    }

    private func resolveAndLoadUnblocked(
        _ track: Track,
        generation: Int,
        requiresActivePlayback: Bool = false,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        guard await CustomSourceStore.shared.hasEnabledSources else { return false }

        // Try third-party sources one at a time until one actually opens:
        // a source that resolves but whose stream dies is recorded and
        // the next one is tried, instead of giving up on the first dead
        // stream. The loop only claims a stream it watched open.
        while true {
            guard generation == resolveGeneration,
                  !requiresActivePlayback || isPlaying
            else { return false }

            let resolution = await UnblockService.resolve(
                track,
                excluding: attemptedUnblockSources
            )
            attemptedUnblockSources.formUnion(resolution.attemptedSources)
            // Every round's failures join the running account, so the
            // toast can name each source that was tried.
            noteFailure(for: track, sources: resolution.failures)
            guard let unblocked = resolution.source else { return false }
            guard generation == resolveGeneration,
                  !requiresActivePlayback || isPlaying
            else { return false }

            currentUnblockSourceID = unblocked.id
            unblockSource = unblocked.displayName
            servedQuality = unblocked.servedQuality?.rawValue
            isTrial = false

            openingUnblockGeneration = generation
            let loadResult = await loadResolvedURL(
                track,
                url: unblocked.url,
                durationMS: nil,
                generation: generation,
                resumeAt: resumeAt,
                awaitsOpenOutcome: true
            )
            switch loadResult {
            case .loaded:
                openingUnblockGeneration = nil
                ToastCenter.shared.show(String(localized: "已使用第三方音源：\(unblocked.displayName)"))
                return true
            case .superseded:
                openingUnblockGeneration = nil
                return false
            case .failed:
                // The stream was installed but never opened: record why,
                // clear the stream, and try the next source.
                let reason = engine.currentItem?.error.map(PlaybackFailure.describe)
                    ?? String(localized: "没有返回播放地址")
                // Invalidate first: the item's own failure callback must
                // not fire the ordinary path as well.
                itemStatusObservation?.invalidate()
                itemStatusObservation = nil
                openingUnblockGeneration = nil
                if playbackFailure == nil {
                    playbackFailure = PlaybackFailure(platform: PlaybackFailure.platformName(for: track), official: nil)
                }
                playbackFailure?.note(source: unblocked.displayName, reason: reason)
                currentUnblockSourceID = nil
                unblockSource = nil
                engine.replaceCurrentItem(with: nil)
                releaseCurrentPlaybackResources()
                AudioSpectrum.shared.beginPreparing()
                continue
            }
        }
    }

    /// Records a failure into the running account for this track,
    /// creating it on first use. The official reason takes the newest
    /// value; each source keeps its first reason.
    private func noteFailure(for track: Track, official: String? = nil, sources: [UnblockFailure] = []) {
        var failure = playbackFailure ?? PlaybackFailure(platform: PlaybackFailure.platformName(for: track), official: nil)
        failure.merge(official: official, sources: sources)
        playbackFailure = failure
    }

    /// Mid-stream failure, second time around: the official stream is
    /// dead and the reload already failed once. A connection failure
    /// tries an offline copy first; otherwise the whole chain runs again
    /// with the official stream marked failed (its branches skipped,
    /// tried sources excluded), and the unlock loop tries the rest.
    /// Still nothing: `resolveAndLoad` ends in the multi-line toast.
    private func openAnotherSource(track: Track, generation: Int, error: Error?,
                                   requiresActivePlayback: Bool, resumeAt: TimeInterval) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        // Defensive twin of the handleItemFailure intercept: a local file
        // must never re-enter the platform resolve chain, whichever caller
        // routes it here.
        if LocalMusicStore.shared.isLocal(track.id) {
            playbackFailure = PlaybackFailure(platform: "", official: String(localized: "本地文件无法播放或已被删除"))
            handleUnplayable()
            return
        }
        if let error, ConnectivityFailure.matches(error) {
            noteFailure(for: track, official: PlaybackFailure.describe(error))
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        Task {
            await resolveAndLoad(track, generation: generation, skipsLocalCopies: true,
                                resumeAt: resumeAt, officialFailed: true,
                                officialError: error, requiresActivePlayback: requiresActivePlayback)
        }
    }

    private func handleUnplayable() {
        consecutiveFailures += 1
        // 05-F11: in FM mode the failure belongs on the car screen, not
        // in the driver's pocket — publish it for the CarPlay FM tab
        // (phone toast only when CarPlay is not connected). Outside FM
        // mode the toast is unchanged.
        let message: String
        if let track = currentTrack, let failure = playbackFailure, !failure.lines.isEmpty {
            message = failure.message(for: track)
        } else if let track = currentTrack {
            message = String(localized: "《\(track.name)》无法播放：没有返回播放地址")
        } else {
            message = String(localized: "没有返回播放地址")
        }
        if isFMMode { reportFMFailure(message) } else { ToastCenter.shared.show(message) }
        guard isPlaying else {
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            // Stopped: the lock screen and the disk must agree that
            // nothing is playing (05-F3).
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
            return
        }
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
        }
    }

    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0,
        awaitsOpenOutcome: Bool = false
    ) async -> ResolvedURLLoadResult {
        // The loader built below stamps its write with the current scope;
        // re-assert it here so the write lands under the account that is
        // playing now, even if the resolve ran long (03-F01).
        AudioCache.shared.setCurrentScope(accountScope: offlineAccountScope,
                                          provider: MusicProviderContext.shared.current.rawValue)
        // Skip a CDN host that just failed to connect (see CDNHost).
        let remote = CDNHost.preferred(for: url)

        var asset = AVURLAsset(url: remote)
        var resourceLoader: CachingAudioResourceLoader?
        if SettingsManager.shared.enableAudioCache, !isTrial {
            let cacheLimitMB = await SettingsManager.shared.effectiveAudioCacheSizeMB()
            guard generation == resolveGeneration else { return .superseded }
            let source: AudioCacheSource = unblockSource.map(AudioCacheSource.unblock) ?? .origin
            do {
                let loader = try CachingAudioResourceLoader(
                    remoteURL: remote,
                    trackID: track.id,
                    requestedQuality: SettingsManager.shared.audioQuality.rawValue,
                    servedQuality: servedQuality,
                    source: source,
                    maximumCacheSizeMB: cacheLimitMB
                )
                guard generation == resolveGeneration else {
                    loader.cancel()
                    return .superseded
                }
                let cachedAsset = AVURLAsset(url: loader.assetURL)
                loader.attach(to: cachedAsset)
                pendingAudioResourceLoader = loader
                resourceLoader = loader
                asset = cachedAsset
            } catch {
                print("Audio source will play without caching: \(error)")
            }
        }

        return await installResolvedAsset(
            asset,
            for: track,
            generation: generation,
            durationMS: durationMS,
            remoteURL: remote,
            resourceLoader: resourceLoader,
            resumeAt: resumeAt,
            awaitsOpenOutcome: awaitsOpenOutcome
        )
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        allowsUnblock: Bool,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(
                for: track.id,
                allowsUnblock: allowsUnblock,
                accountScope: offlineAccountScope,
                provider: MusicProviderContext.shared.current.rawValue
            ) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            servedQuality = cached.metadata.servedQuality
            if case .unblock(let source) = cached.metadata.source {
                unblockSource = source
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL),
                for: track,
                generation: generation,
                durationMS: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return true
        } catch {
            print("Audio cache fallback lookup failed: \(error)")
            return false
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        resourceLoader: CachingAudioResourceLoader? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0,
        awaitsOpenOutcome: Bool = false,
        isLocalFile: Bool = false
    ) async -> ResolvedURLLoadResult {
        // Resolve the audio track before the item goes live: an audio mix attached
        // after playback starts is silently ignored. The one tap now drives both
        // the spectrum and iOS equalizer, so local/cache/offline assets take the
        // same path as remote streams. Unsupported sources still play untouched.
        let assetTrack = await loadAudioTrack(from: asset, timeout: 2)
        guard generation == resolveGeneration,
              resourceLoader.map({ pendingAudioResourceLoader === $0 }) ?? true else {
            resourceLoader?.cancel()
            if let cacheLease {
                releaseAudioCacheLease(cacheLease)
            }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return .superseded
        }

        let item = AVPlayerItem(asset: asset)
        if let assetTrack,
           let mix = AudioSpectrum.shared.makeAudioMix(for: assetTrack) {
            item.audioMix = mix
        } else {
            AudioSpectrum.shared.markUntappable()
        }

        itemStatusObservation?.invalidate()
        let sourceID = currentUnblockSourceID
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            switch item.status {
            case .readyToPlay:
                Task { @MainActor in
                    self?.itemBecameReady(generation: generation)
                }
            case .failed:
                let error = item.error
                Task { @MainActor in
                    if let sourceID {
                        self?.handleUnblockItemFailure(track: track, generation: generation, sourceID: sourceID, error: error)
                    } else {
                        self?.handleItemFailure(
                            track: track,
                            generation: generation,
                            remoteURL: remoteURL,
                            durationMS: durationMS,
                            error: error,
                            isLocalFile: isLocalFile
                        )
                    }
                }
            default:
                break
            }
        }

        if let old = endObserver {
            NotificationCenter.default.removeObserver(old)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleItemEnded()
            }
        }
        let previousResourceLoader = audioResourceLoader
        let previousCacheLease = audioCacheLease
        let previousOfflineLease = offlinePlaybackLease
        if resourceLoader != nil {
            pendingAudioResourceLoader = nil
        }
        audioResourceLoader = resourceLoader
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        engine.replaceCurrentItem(with: item)
        previousResourceLoader?.cancel()
        if let previousCacheLease {
            releaseAudioCacheLease(previousCacheLease)
        }
        if let previousOfflineLease { Task { try? await OfflineStore.shared.release(previousOfflineLease) } }
        // A seek made while this track was still resolving wins over the
        // resume position captured when playback started (01-F09).
        let effectiveResumeAt = pendingSeekPosition ?? resumeAt
        pendingSeekPosition = nil
        if effectiveResumeAt > 0 {
            // The item's own length when known; the published duration may
            // still belong to the previous song or be unknown.
            let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
            let time = CMTime(seconds: length > 0.1 ? min(effectiveResumeAt, length - 0.1) : effectiveResumeAt, preferredTimescale: 600)
            _ = await engine.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            guard generation == resolveGeneration else { return .superseded }
        }
        if isPlaying {
            engine.play()
            beginPlaybackReporting()
            // The stream is in: only now may the lock screen claim
            // playback (05-F10). startPlaying reported rate 0 while
            // resolving; this lifts it once the asset is sounding.
            NowPlayingManager.shared.updateElapsed(progress, rate: 1)
        }

        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            // Paused while resolving: the re-published metadata must not
            // claim playback either — startPlaying already reported rate 0.
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration, playbackRate: isPlaying ? 1 : 0)
        }
        if awaitsOpenOutcome {
            // The caller is looping over third-party sources: it needs to
            // know whether this stream actually opened, not just that the
            // item was installed. Other callers keep the old behaviour —
            // their item's own failure callback owns the retry.
            return await waitForItemOutcome(item, generation: generation)
        }
        return .loaded
    }

    /// Waits for an installed item to become ready or fail, so the
    /// third-party loop knows whether the stream actually opened. A stream
    /// still undecided after 12 s reports failure: the old "success"
    /// made the caller toast "已使用第三方音源" for a stream that may
    /// never have opened. The loop then tries the next source, and the
    /// toast is only shown once a stream really opens (see
    /// resolveAndLoadUnblocked). A superseded generation ends the wait
    /// at once.
    private func waitForItemOutcome(_ item: AVPlayerItem, generation: Int) async -> ResolvedURLLoadResult {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            guard generation == resolveGeneration else { return .superseded }
            switch item.status {
            case .readyToPlay: return .loaded
            case .failed: return .failed
            default: break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .failed
    }

    private func handleUnblockItemFailure(
        track: Track,
        generation: Int,
        sourceID: AudioSourceID,
        error: Error?
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentUnblockSourceID == sourceID,
              // The open loop is installing this stream right now: it owns
              // the failure, and this callback must not fire as well.
              openingUnblockGeneration != generation
        else { return }

        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        // The third-party stream died mid-play: record why, then try
        // another source from where playback stopped.
        if let name = unblockSource {
            let reason = error.map(PlaybackFailure.describe) ?? String(localized: "没有返回播放地址")
            if playbackFailure == nil {
                playbackFailure = PlaybackFailure(platform: PlaybackFailure.platformName(for: track), official: nil)
            }
            playbackFailure?.note(source: name, reason: reason)
        }
        attemptedUnblockSources.insert(sourceID)
        currentUnblockSourceID = nil
        unblockSource = nil
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.beginPreparing()

        guard isPlaying else {
            return
        }

        let resumeAt = progress > 1 ? progress : 0
        openAnotherSource(track: track, generation: generation, error: error,
                          requiresActivePlayback: true, resumeAt: resumeAt)
    }

    /// The song is playing for real: the failure streak is over.
    private func itemBecameReady(generation: Int) {
        guard generation == resolveGeneration else { return }
        consecutiveFailures = 0
    }

    /// An upstream stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure goes to the
    /// third-party sources, then skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?,
        isLocalFile: Bool = false
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentUnblockSourceID == nil
        else { return }

        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()

        // A local file that fails to play has no platform chain to fall
        // back to: report it and stop instead of re-resolving it through
        // the network sources (04-P1-7). The empty platform keeps the
        // toast to exactly the reason line (see PlaybackFailure.line).
        if isLocalFile {
            playbackFailure = PlaybackFailure(platform: "", official: String(localized: "本地文件无法播放或已被删除"))
            handleUnplayable()
            return
        }

        let connectivity = error.map(ConnectivityFailure.matches) ?? false

        guard itemRetryGeneration != generation else {
            // Second failure: the reload already failed once. The unified
            // switch-source entry takes it from here — offline copy when
            // the network is gone, otherwise a full re-resolve with the
            // official stream marked failed.
            let resumeAt = progress > 1 ? progress : 0
            openAnotherSource(track: track, generation: generation, error: error,
                              requiresActivePlayback: false, resumeAt: resumeAt)
            return
        }
        itemRetryGeneration = generation
        // A QQ vkey address that died mid-stream is dead for good: forget
        // it before re-resolving, or the next round hands back the same
        // dead address.
        if let qqMid = track.qqMid, !qqMid.isEmpty {
            // Only this song's entries go: other songs keep their
            // cached vkey addresses (02-F-06).
            QQMusicAPI.shared.discardPlaybackAddresses(songmid: qqMid)
        }
        let twin = remoteURL.flatMap { url in
            error.flatMap { CDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        Task {
            if let twin {
                _ = await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                print("Audio cache could not release its playback lease: \(error)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        let resourceLoader = audioResourceLoader
        let cacheLease = audioCacheLease
        audioResourceLoader = nil
        audioCacheLease = nil
        resourceLoader?.cancel()
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    /// Resolves the asset's audio track, giving up after `timeout` so a slow or
    /// uncooperative source delays playback no longer than it would today.
    private func loadAudioTrack(from asset: AVURLAsset, timeout: TimeInterval) async -> AVAssetTrack? {
        await withTaskGroup(of: AVAssetTrack?.self) { group in
            group.addTask {
                try? await asset.loadTracks(withMediaType: .audio).first
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func loadLyrics(for track: Track, generation: Int) async {
        // A song imported on this device has no lyrics page on any service:
        // mark it as having no lyrics so the UI shows nothing instead of
        // waiting on a load that will never come.
        if LocalMusicStore.shared.isLocal(track.id) {
            lyrics = ParsedLyrics()
            return
        }
        let scope = offlineAccountScope
        if let scope, let saved = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: scope) {
            guard generation == resolveGeneration else { return }
            lyrics = LyricsParser.parse(saved)
            updateLyricsCursor(at: progress)
        }
        // Offline with nothing cached: no fetch is possible. Only mark
        // empty when nothing was cached above; cached lyrics stay.
        guard !usesOfflineQueue else {
            if lyrics == nil { lyrics = ParsedLyrics() }
            return
        }
        // A QQ search result has no NetEase lyrics page; fetch QQ's own.
        if let qqMid = track.qqMid, !qqMid.isEmpty {
            guard let qqLyrics = try? await QQMusicAPI.shared.lyric(songmid: qqMid),
                  let original = qqLyrics.original, !original.isEmpty else {
                if lyrics == nil { lyrics = ParsedLyrics() }
                return
            }
            guard generation == resolveGeneration else { return }
            let response = LyricResponse(
                lrc: .init(lyric: original),
                tlyric: qqLyrics.translation.map { LyricResponse.LyricBody(lyric: $0) },
                romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil)
            lyrics = LyricsParser.parse(response)
            updateLyricsCursor(at: progress)
            if let scope, SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
                await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: scope)
            }
            return
        }
        // KuGou / Qishui / Bodian tracks have no NetEase lyrics page either.
        if let song = track.platformSong, song.source != .qq, song.source != .netease,
           let response = try? await PlatformMusicAPI.shared.lyric(id: track.id),
           let raw = response.lrc?.lyric, !raw.isEmpty {
            guard generation == resolveGeneration else { return }
            lyrics = LyricsParser.parse(response)
            updateLyricsCursor(at: progress)
            if let scope, SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
                await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: scope)
            }
            return
        }
        let response = try? await MusicAPI.lyric(id: track.id)
        guard generation == resolveGeneration else { return }
        // Nothing matched this song: mark it as having no lyrics so the
        // UI shows nothing instead of waiting on a load that will never come.
        guard let response else {
            if lyrics == nil { lyrics = ParsedLyrics() }
            return
        }
        lyrics = LyricsParser.parse(response)
        updateLyricsCursor(at: progress)
        if let scope, SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
            await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: scope)
        }
    }

    // MARK: - Offline playback

    /// Downloads belong to one account; see `activateAccount`.
    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    private func nextCandidates() -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isFMMode, repeatAll: repeatMode == .all)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
    }

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    private func updatePrefetch() {
        guard isPlaying, !isBuffering, SettingsManager.shared.enableAudioCache, let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { queuePrefetcher.update(nil); return }
        let upcoming = PrefetchLimits().window(nextCandidates().map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let scope = offlineAccountScope
        let pending = Set(DownloadManager.shared.pendingJobs.filter { $0.accountScope == scope }.map(\.track.id))
        queuePrefetcher.update(.init(scope: scope, currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.audioQuality.rawValue,
                                     allowsUnblock: SettingsManager.shared.canResolveUnblockedTracks,
                                     pendingDownloadTrackIDs: pending))
    }

    /// A downloaded copy of the track. Online it must match the chosen quality
    /// or better; offline, any quality will do.
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     anyQuality: Bool = false) async -> OfflinePlaybackLease? {
        let scope = offlineAccountScope
        var lease = lease
        if lease == nil, let scope {
            lease = try? await OfflineStore.shared.acquire(accountScope: scope, trackID: track.id,
                preferredQuality: SettingsManager.shared.audioQuality.rawValue,
                allowLowerQuality: anyQuality || !networkState.connected)
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration, scope == offlineAccountScope,
              lease.descriptor.identity.accountScope == scope else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        servedQuality = lease.descriptor.identity.quality
        _ = await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        let scope = offlineAccountScope
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates, scope: scope,
                quality: SettingsManager.shared.audioQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation,
                  self.offlineAccountScope == scope else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                NowPlayingManager.shared.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate) else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index): self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index): self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲")) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        let allowsUnblock = SettingsManager.shared.canResolveUnblockedTracks
        return (try? await AudioCache.shared.fallbackEntry(for: trackID, allowsUnblock: allowsUnblock,
                                                            accountScope: offlineAccountScope,
                                                            provider: MusicProviderContext.shared.current.rawValue)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    /// Downloads belong to one account. Audio leased under the previous
    /// account stops, and the offline queue scan starts over.
    func activateAccount(scope: String?) {
        // A nil scope is transient — the profile is still loading or the
        // login is refreshing — not a switch: pause new offline work but
        // keep the current lease playing and the in-memory list intact
        // (03-F07). Only a real switch between two non-nil scopes stops
        // playback; explicit logout already stops it through
        // resetForMusicAccountChange before this is ever called with nil.
        guard let scope else {
            offlineScan?.cancel()
            offlineScan = nil
            offlineScanID = UUID()
            return
        }
        guard offlineActivatedScope != scope else { return }
        let hadScope = offlineActivatedScope != nil
        offlineActivatedScope = scope
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        scheduleUpdatePrefetch()
        guard hadScope, offlinePlaybackLease != nil else { return }
        resolveGeneration += 1
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    // MARK: - Playback reporting

    /// Begin reporting the track now playing, once per track. Called from
    /// the point playback actually begins — every resolved asset reaches
    /// it through `installResolvedAsset`, and a resume reaches it from
    /// `togglePlayPause`. The KuGou and cloud reporters ignore a repeat
    /// begin for the track they already hold; the NetEase session starts
    /// only when none is in progress.
    private func beginPlaybackReporting() {
        guard let track = currentTrack else { return }
        // A song imported on this device has no platform identity to log
        // against, so none of the platform reporters start for it. (The
        // KuGou reporter also guards this itself: it returns unless the
        // track carries a KuGou platform song, which a local song never
        // does.)
        if LocalMusicStore.shared.isLocal(track.id) { return }
        if !isTrial { cloudHistoryReporter.begin(track) }
        kugouReporter.begin(track: track, position: livePlaybackTime)
        guard historySession == nil else { return }
        historySession = historyReporter.start(trackID: track.id, sourceID: source.sourceID,
            duration: track.duration, quality: servedQuality, fee: track.fee)
    }

    /// Close out the track now playing: the cloud write, the KuGou end
    /// event and the NetEase duration event, each for the account that
    /// started the play. Safe to call when nothing is in progress — a
    /// finished session is nil, so a second finish is a no-op.
    private func finishPlaybackReporting(completed: Bool) {
        cloudHistoryReporter.finish()
        kugouReporter.finish(position: livePlaybackTime, completed: completed)
        guard let session = historySession else { return }
        historySession = nil
        historyReporter.finish(session, playbackTime: progress, duration: duration, completed: completed)
    }

    /// Feed the listening accumulators from the periodic time observer.
    /// A paused or buffering player still re-anchors, so the gap never
    /// counts as heard.
    private func samplePlaybackReporting() {
        guard !isScrubbing else { return }
        samplePlaybackReporting(position: livePlaybackTime,
            advancing: isPlaying && !isBuffering)
    }

    private func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        kugouReporter.sample(position: position, advancing: advancing)
        cloudHistoryReporter.sample(position: position, advancing: advancing)
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        // The resolve below awaits network calls: if the platform changed
        // while it ran, its tracks belong to the old platform and must
        // not start playing under the new one (01-F04).
        let ticket = MusicProviderContext.shared.ticket
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                try MusicProviderContext.shared.check(ticket)
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch is CancellationError {
                return
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        // The online resolve awaits network calls; a platform switch in
        // the meantime invalidates its result, the same way the offline
        // path validates its scope. Callers treat CancellationError as a
        // silent drop (01-F04).
        let ticket = MusicProviderContext.shared.ticket
        let resolved = try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
        try MusicProviderContext.shared.check(ticket)
        return resolved
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await MusicAPI.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await MusicAPI.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await MusicAPI.dailyRecommendSongs(), .daily)
        case .cloud:
            // Cloud drive is NetEase-only here; other platforms have no equivalent yet.
            guard MusicProviderContext.shared.current == .netease else { return nil }
            let songs = try await MusicAPI.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            // Recent plays and rankings are NetEase-only here.
            guard MusicProviderContext.shared.current == .netease else { return nil }
            guard AccountStore.shared.isLoggedIn else { return nil }
            return (try await MusicAPI.recentSongs().map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            if context.id < 0 {
                return (try await PlatformMusicAPI.shared.playlistDetail(id: context.id).playlist.tracks,
                        .playlist(context.id))
            }
            let response = try await MusicAPI.playlistDetail(id: context.id)
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await MusicAPI.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    /// 03-F19: while an account switch is clearing local state, sync
    /// publishing must see no session at all. `SyncService` reads this
    /// property through its `playbackContext` closure, so returning nil
    /// here is the explicit stop: no publish that reads the context from
    /// here on can pick up the old account's queue. Set first in
    /// `resetForMusicAccountChange`, cleared only after the cleared state
    /// is flushed to disk (see there). Never set on the normal cut-song /
    /// pause paths, so ordinary publishing is unaffected.
    private var playbackSyncSuppressed = false

    var playbackSession: PlaybackSession? {
        guard !playbackSyncSuppressed, let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: repeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedPlaybackAccountID
        try session.validateAccess(accountID: accountID)
        finishPlaybackReporting(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(session.currentTrack, resumeAt: session.progress, manual: true)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Materialize a Mac AutoMix order on iOS, which has no AutoMix engine.
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.currentTrack
        playbackAccountID = PlaybackSession.canonicalAccountID(session.accountID)
        playNextList = session.playNext
        source = session.source
        if let mode = RepeatMode(rawValue: session.repeatMode) { repeatMode = mode }
        isFMMode = session.isFM
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
    }

    func checkpointPlayback() { samplePlaybackReporting(); persistState() }

    func suspendForAccountChange() {
        finishPlaybackReporting(completed: false)
        Task { await kugouReporter.waitForPendingSubmissions(timeout: 3) }
        resolveGeneration += 1
        pause()
        pendingAudioResourceLoader?.cancel()
        pendingAudioResourceLoader = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
    }

    /// Full reset on account switch / logout: the old account's queue,
    /// progress and lyrics must not leak into the new one.
    func resetForMusicAccountChange() {
        // 03-F19: stop sync publishing before touching any state, so a
        // publish that reads the context from here on sees no session —
        // never the old account's queue.
        playbackSyncSuppressed = true
        suspendForAccountChange()
        qishuiFeedState = nil
        queue = []; shuffledQueue = []; playNextList = []
        currentTrack = nil; currentIndex = -1
        recentContexts = []; source = .none; fmUpcoming = []
        progress = 0; duration = 0
        isPlaying = false; isBuffering = false; isFMMode = false
        showNowPlaying = false
        lyrics = nil
        // The old account's quality badge must not survive the switch:
        // the bar shows servedQuality whenever it is set, even with no
        // current track (01-F07).
        servedQuality = nil; unblockSource = nil; isTrial = false
        // The old account's failure streak and per-track failure notes
        // must not survive the switch: a fresh account re-tries its own
        // sources from a clean slate (01-F06).
        consecutiveFailures = 0
        playbackFailure = nil
        attemptedUnblockSources = []
        currentUnblockSourceID = nil
        openingUnblockGeneration = nil
        itemRetryGeneration = nil
        advancingAfterFailure = false
        persistState()
        // 03-F19: `persistState` only enqueues the cleared state
        // (`PlaybackStateStorage` coalesces writes for 150 ms), so flush
        // the empty session to disk before publishing is allowed again —
        // a later publish can only ever read the cleared state.
        PlaybackStateStorage.flush()
        playbackSyncSuppressed = false
        NowPlayingManager.shared.clear()
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL) else { return }
        // Recents outlive the queue: pull them out of the raw JSON first,
        // so a state file whose session half no longer decodes does not
        // take the recently-played list down with it (01-F17).
        struct RecentsOnly: Decodable { var recentContexts: [PlayContext]? }
        if let recents = try? JSONDecoder().decode(RecentsOnly.self, from: data),
           let list = recents.recentContexts {
            recentContexts = Array(list.prefix(Self.recentContextsLimit))
        }
        guard let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let session = state.session {
            do {
                try session.validate()
                // 03-F02: the same account check resume(_:) runs, but only
                // when the current account is knowable yet. PlayerService
                // is created before AccountStore.bootstrap() applies
                // non-NetEase profiles (IOSMainWindow holds the player
                // first, then .task bootstraps), so a nil id here means
                // "not loaded yet", not "guest": discarding on it would
                // drop every non-NetEase user's queue on every cold start.
                // A definite mismatch is still discarded, and a guest
                // identity holding an account-stamped session is too.
                if let current = AccountStore.shared.authenticatedPlaybackAccountID {
                    try session.validateAccess(accountID: current)
                } else if !AccountStore.shared.hasAuthCookie,
                          PlaybackSession.canonicalAccountID(session.accountID) != nil {
                    throw SyncError.accountMismatch
                }
                applyPlaybackSession(session)
                NowPlayingManager.shared.updateMetadata(for: session.currentTrack, duration: duration, playbackRate: 0)
                // Nothing plays until the user resumes, so load the lyrics
                // now or the now-playing page waits on them until then.
                let generation = resolveGeneration
                Task {
                    await loadLyrics(for: session.currentTrack, generation: generation)
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        // Legacy records carry no account id: restore them only while no
        // account is signed in, so a logged-in account never inherits a
        // pre-account queue (03-F02). A nil id at this point can also mean
        // the profile is still loading (see above); a guest-era queue is
        // the only queue there is then, so restoring it is the safe side.
        guard AccountStore.shared.authenticatedPlaybackAccountID == nil else { return }
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration, playbackRate: 0)
            // Freeze this one shuffle now: the legacy file never stored
            // its order, so without this every cold start would wash it
            // again and the next song would change each launch (01-F18).
            persistState()
            Task {
                await loadLyrics(for: activeQueue[idx], generation: resolveGeneration)
            }
        }
    }

    private static var stateFileURL: URL {
        HAoDirectories.applicationSupport().appendingPathComponent("player-state.json")
    }
}
#endif
