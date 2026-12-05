#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+Preresolve.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// B3 next-track pre-resolve and queue prefetch of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - B3 next-track pre-resolve and queue prefetch

    /// The next track worth pre-resolving, if any. Mirrors the advance
    /// (`nextCandidates().first` is what the queue advances to), so the
    /// pre-resolved address is the one playback will actually want.
    func nextTrackForPreresolve() -> Track? {
        nextCandidates().first?.track
    }

    /// B3: resolves the next track's official URL while the current song
    /// is ending, so the advance installs it instead of waiting on the
    /// network. Called from the clock observer when the remaining time
    /// drops under 10 s; a no-op when there is nothing to resolve, the
    /// next track is local/downloaded, or a pre-resolve is already in
    /// flight. Only the official chain runs — never the unlock chain, whose
    /// toasts and failure-memory writes belong to real playback — and no
    /// failure is recorded or reported: a missed pre-resolve just means
    /// the advance resolves normally.
    func maybePreresolveNext() {
        guard isPlaying, !usesOfflineQueue, repeatMode != .one,
              let current = currentTrack, duration > 0,
              duration - progress < 10,
              let next = nextTrackForPreresolve(),
              next.id != current.id,
              preresolveTask == nil,
              preresolvedURL?.trackID != next.id,
              !LocalMusicStore.shared.isLocal(next.id),
              !DownloadManager.shared.isDownloaded(trackID: next.id)
        else { return }
        let generation = resolveGeneration
        preresolveTask = Task { [weak self] in
            guard let self else { return }
            let quality = SettingsManager.shared.audioQuality.rawValue
            if let pre = await self.preresolveOfficialURL(for: next, quality: quality) {
                guard !Task.isCancelled, generation == self.resolveGeneration else { return }
                self.preresolvedURL = pre
            }
            // If startPlaying cancelled this task it already cleared the
            // slot; only clear it when this task still owns it.
            if !Task.isCancelled {
                self.preresolveTask = nil
            }
        }
    }

    /// B3: whether a NetEase answer may be pre-resolved. Pure, so the
    /// regression test can call it without a player. A trial fragment
    /// must never be pre-resolved: the normal chain treats trial data
    /// specially (fallback cache, then the unlock chain, then a trial
    /// toast — and `loadResolvedURL` skips the caching loader while
    /// `isTrial` is set), but a pre-resolved entry carries no trial flag,
    /// so installed through `loadResolvedURL` with `isTrial` still false
    /// a trial clip would be cached as if it were the whole song and
    /// labelled with the requested tier — and the cache's own "trials are
    /// never cached" assumption would break for every later play. Refuse
    /// trials here so the advance resolves normally instead; the same
    /// rule the prefetcher already applies (`QueuePrefetcher.resolveSongURL`).
    static nonisolated func isPreresolvableNetEaseData(_ data: SongURLData) -> Bool {
        data.freeTrialInfo == nil && !(data.url?.isEmpty ?? true)
    }

    /// B3: the official chain only, in the same order `resolveAndLoad`
    /// runs it — QQ vkey, then the platform's `songURLs`, then NetEase
    /// (strict per-platform isolation: a foreign id never reaches the
    /// NetEase endpoint). No unlock chain, no trials, no failure memory.
    func preresolveOfficialURL(for track: Track, quality: String) async -> PreresolvedURL? {
        if let qqMid = track.qqMid, !qqMid.isEmpty {
            guard let resolved = try? await QQMusicAPI.shared.playback(songmid: qqMid, mediaMid: track.qqMediaMid,
                                                                       quality: ProviderAudioQuality(rawValue: quality) ?? .current),
                  let urlString = resolved.result?.url,
                  let url = track.remotePlaybackURL(urlString) else { return nil }
            return PreresolvedURL(trackID: track.id, url: url, servedQuality: nil,
                                  sourceName: "QQ 音乐", cacheable: false,
                                  durationMS: track.durationMS > 0 ? track.durationMS : nil,
                                  createdAt: Date())
        }
        if let song = track.platformSong, song.source != .qq, song.source != .netease {
            guard let data = try? await PlatformMusicAPI.shared.songURLs(ids: [track.id], level: quality).first,
                  let urlString = data.url, !urlString.isEmpty,
                  let url = track.remotePlaybackURL(urlString) else { return nil }
            return PreresolvedURL(trackID: track.id, url: url, servedQuality: nil,
                                  sourceName: song.source.name, cacheable: false,
                                  durationMS: track.durationMS > 0 ? track.durationMS : nil,
                                  createdAt: Date())
        }
        guard track.isNetEaseResolvable else { return nil }
        guard let data = try? await MusicAPI.preferredSongURL(ids: [track.id], level: quality),
              Self.isPreresolvableNetEaseData(data),
              let urlString = data.url, !urlString.isEmpty,
              let url = track.remotePlaybackURL(urlString) else { return nil }
        return PreresolvedURL(trackID: track.id, url: url,
                              servedQuality: data.level,
                              sourceName: nil, cacheable: true,
                              durationMS: track.durationMS > 0 ? track.durationMS : nil,
                              createdAt: Date())
    }

    /// B3: takes the pre-resolved URL for this track, if it is still fresh
    /// (60 s). A stale entry — the listener skipped away and came back —
    /// is dropped: signed URLs may have expired, and the advance resolves
    /// normally instead.
    func takePreresolvedURL(for track: Track) -> PreresolvedURL? {
        guard let pre = preresolvedURL, pre.trackID == track.id else { return nil }
        preresolvedURL = nil
        guard Date().timeIntervalSince(pre.createdAt) < 60 else { return nil }
        return pre
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    func observePrefetchInputs() {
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

    func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    func updatePrefetch() {
        guard isPlaying, !isBuffering, SettingsManager.shared.enableAudioCache, let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { queuePrefetcher.update(nil); return }
        let upcoming = PrefetchLimits().window(nextCandidates().map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let pending = Set(DownloadManager.shared.pendingJobs.map(\.track.id))
        queuePrefetcher.update(.init(scope: DownloadManager.scope, currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.audioQuality.rawValue,
                                     allowsUnblock: SettingsManager.shared.canResolveUnblockedTracks,
                                     pendingDownloadTrackIDs: pending))
    }
}
#endif
