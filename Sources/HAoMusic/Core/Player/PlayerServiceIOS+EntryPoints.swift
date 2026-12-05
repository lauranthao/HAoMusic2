#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+EntryPoints.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Entry points, transport, queue operations and shuffle of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Entry points, transport, queue operations and shuffle

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if let context { recordRecent(context) }
        isFMMode = false
        fmProvider = nil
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
        // R4: a seek issued while a scrub is in progress must not persist
        // state. A continuous scrub (or rapid successive seeks) would
        // otherwise enqueue a full session encode per tick — the 150 ms
        // coalescing in PlaybackStateStorage only merges writes inside one
        // window, so a 2 s scrub at 10 seeks/s still costs ~10 disk
        // writes. The seek itself still moves (progress / engine / lock
        // screen above), only the write is skipped. The drag-end seek
        // persists: both scrub UIs clear `isScrubbing` before calling
        // seek (NowPlayingControlsView / PlayerBar), so the final
        // position is always saved. Deliberately NOT guarded inside
        // persistState(): pause / interruption / background checkpoint
        // must still write even mid-scrub, or a kill would lose progress.
        if !isScrubbing {
            persistState()
        }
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
    func removeQueueRow(at offset: Int, trackID: Int) {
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
    func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }
}
#endif
