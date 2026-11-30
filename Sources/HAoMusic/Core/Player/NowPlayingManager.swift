import AVFoundation
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    #if os(iOS)
    /// Binds the app's Now Playing state to its AVPlayer. The system's Now
    /// Playing / lock-screen / Dynamic Island surface launches the app behind
    /// the session on a tap; publishing through the process-wide centers
    /// leaves that association implicit. `MPNowPlayingSession` is the iOS 16+
    /// API for it (macOS has no equivalent). This is the client-side
    /// hardening for #124/#40 — the launch itself is still controlled by the
    /// system and the installed app's signing identity.
    private var session: MPNowPlayingSession?
    #endif

    /// Where metadata is published. With a session this must be the session's
    /// own center — the default center is not associated with it.
    private var infoCenter: MPNowPlayingInfoCenter {
        #if os(iOS)
        if let session { return session.nowPlayingInfoCenter }
        #endif
        return .default()
    }

    /// The center metadata is actually published to. Exposed for tests only:
    /// the test host launches the app, PlayerService attaches with a real
    /// AVPlayer, so a session exists and `.default()` is not where the
    /// metadata lands — a test reading `.default()` would always see
    /// stopped / nil. No behaviour change.
    var publishedInfoCenter: MPNowPlayingInfoCenter { infoCenter }

    /// Where remote commands are registered. The session owns its own
    /// command center; registering on `.shared()` would leave those commands
    /// outside the session.
    private var commandCenter: MPRemoteCommandCenter {
        #if os(iOS)
        if let session { return session.remoteCommandCenter }
        #endif
        return .shared()
    }

    private init() {}

    #if os(iOS)
    private var activationAttemptInFlight = false
    private var lastActivationAttempt: Date = .distantPast
    /// `updateElapsed` ticks several times a second; activation is retried
    /// no more often than this.
    private static let activationRetryInterval: TimeInterval = 2

    /// Claims the session again when it has lost its active slot (another app
    /// took Now Playing while we were paused). While audio is audibly playing
    /// a refusal means this install cannot activate a session at all, which
    /// happens with some re-signed builds; the shared centers then take over
    /// so the lock screen and Control Center keep their controls.
    private func reclaimSessionIfNeeded(whilePlaying playing: Bool) {
        guard let session, !session.isActive, !activationAttemptInFlight,
              Date().timeIntervalSince(lastActivationAttempt) >= Self.activationRetryInterval
        else { return }
        activationAttemptInFlight = true
        lastActivationAttempt = Date()
        session.becomeActiveIfPossible { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activationAttemptInFlight = false
                if !success, playing { self.fallBackToSharedCenters() }
            }
        }
    }

    /// Gives up the session: commands move to `MPRemoteCommandCenter.shared()`
    /// and the current metadata is republished on the default info center.
    private func fallBackToSharedCenters() {
        guard let session, let player else { return }
        // 05-F15: unregister every target from the session's own command
        // center before dropping the session. Whether the old center
        // releases its targets when the session is released is system
        // behaviour the code cannot prove — a leftover target would fire
        // the old handler alongside the new one on the shared center —
        // so do not rely on it. The session's center is ours alone, so
        // removing all targets on it cannot disturb anyone else.
        let oldCenter = session.remoteCommandCenter
        for command in [
            oldCenter.playCommand, oldCenter.pauseCommand,
            oldCenter.togglePlayPauseCommand, oldCenter.nextTrackCommand,
            oldCenter.previousTrackCommand, oldCenter.changePlaybackPositionCommand,
            oldCenter.likeCommand, oldCenter.changeShuffleModeCommand,
            oldCenter.changeRepeatModeCommand,
        ] as [MPRemoteCommand] {
            command.removeTarget(nil)
        }
        self.session = nil
        registerRemoteCommands(for: player)
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        infoCenter.nowPlayingInfo = info.isEmpty ? nil : info
        infoCenter.playbackState = info.isEmpty ? .stopped : (rate > 0 ? .playing : .paused)
        refreshLikeState()
    }
    #endif

    /// - Parameter avPlayer: the iOS AVPlayer backing playback. When supplied,
    ///   the Now Playing session is bound to it so the system can identify the
    ///   app behind the session.
    func attach(to player: PlayerService, avPlayer: AVPlayer? = nil) {
        self.player = player
        #if os(iOS)
        if let avPlayer {
            let session = MPNowPlayingSession(players: [avPlayer])
            // We publish the full dictionary ourselves (elapsed time, queue
            // count, artwork), which the automatic publisher would omit.
            session.automaticallyPublishesNowPlayingInfo = false
            self.session = session
            session.becomeActiveIfPossible { _ in }
        }
        #endif
        registerRemoteCommands(for: player)
    }

    /// Registers the remote commands on the current command center. Run again
    /// when that center changes, i.e. when the session is given up.
    private func registerRemoteCommands(for player: PlayerService) {
        playbackStateCancellables.removeAll()
        let center = commandCenter

        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            // 05-F13: report "nothing to do" instead of success when there
            // is no track — the same guard play/pause already use.
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            // 05-F13: same guard as next, plus FM has no previous track
            // (PlayerService.previous() returns immediately in FM mode),
            // so report that instead of a silent success.
            guard let player, player.hasCurrentTrack, !player.isFMMode else { return .noActionableNowPlayingItem }
            player.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            // 05-F13: with no current track there is no item to seek in —
            // report failure instead of a silent success. hasCurrentTrack
            // is the proxy available here; the AVPlayer itself is private
            // to PlayerService.
            guard let player, player.hasCurrentTrack,
                  let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            commandCenter.likeCommand.isActive = false
            return
        }
        commandCenter.likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    /// - Parameter playbackRate: the rate to declare on the lock screen.
    ///   Defaults to 1.0 (playing), preserving every existing call site.
    ///   Pass 0 while a track is still resolving (05-F10) or when restoring
    ///   a queue without resuming (05-F2): metadata is published but the
    ///   lock screen shows paused instead of claiming playback.
    func updateMetadata(for track: Track, duration: TimeInterval, playbackRate: Double = 1.0) {
        #if os(iOS)
        // A session can lose its active slot while playback was stopped;
        // claim it again as soon as a new track is put up. The player may not
        // be audible yet, so a refusal here is not held against the session.
        reclaimSessionIfNeeded(whilePlaying: false)
        #endif
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: playbackRate,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = playbackRate > 0 ? .playing : .paused
        refreshLikeState()

        artworkTask?.cancel()
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                self.infoCenter.nowPlayingInfo = self.info
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        #if os(iOS)
        // Resuming the same track publishes through here, not updateMetadata.
        if rate > 0 { reclaimSessionIfNeeded(whilePlaying: true) }
        #endif
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
        commandCenter.likeCommand.isActive = false
    }
}
