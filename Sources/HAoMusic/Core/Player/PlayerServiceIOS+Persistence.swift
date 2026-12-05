#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+Persistence.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Persistence (recent contexts, session save/restore) of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Persistence (recent contexts, session save/restore)

    func recordRecent(_ context: PlayContext) {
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

    func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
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

    func applyPlaybackSession(_ session: PlaybackSession) {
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
        fmProvider = nil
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

    func persistState() {
        persistStateCallCount += 1
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
    }

    func restoreState() {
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
}
#endif
