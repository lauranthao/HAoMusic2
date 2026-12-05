#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+Reporting.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Playback reporting of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Playback reporting

    /// Begin reporting the track now playing, once per track. Called from
    /// the point playback actually begins — every resolved asset reaches
    /// it through `installResolvedAsset`, and a resume reaches it from
    /// `togglePlayPause`. The KuGou and cloud reporters ignore a repeat
    /// begin for the track they already hold; the NetEase session starts
    /// only when none is in progress.
    func beginPlaybackReporting() {
        guard let track = currentTrack else { return }
        // A song imported on this device has no platform identity to log
        // against, so none of the platform reporters start for it. (The
        // KuGou reporter also guards this itself: it returns unless the
        // track carries a KuGou platform song, which a local song never
        // does.)
        if LocalMusicStore.shared.isLocal(track.id) { return }
        if !isTrial { cloudHistoryReporter.begin(track) }
        // A VIP trial snippet is a preview, not a play — the cloud
        // reporter skips it the same way, so the two histories agree
        // on what counts as played.
        if !isTrial { localHistoryRecorder.begin(track) }
        kugouReporter.begin(track: track, position: livePlaybackTime)
        guard historySession == nil else { return }
        historySession = historyReporter.start(trackID: track.id, sourceID: source.sourceID,
            duration: track.duration, quality: servedQuality, fee: track.fee)
    }

    /// Close out the track now playing: the cloud write, the KuGou end
    /// event and the NetEase duration event, each for the account that
    /// started the play. Safe to call when nothing is in progress — a
    /// finished session is nil, so a second finish is a no-op.
    func finishPlaybackReporting(completed: Bool) {
        cloudHistoryReporter.finish()
        localHistoryRecorder.finish()
        kugouReporter.finish(position: livePlaybackTime, completed: completed)
        guard let session = historySession else { return }
        historySession = nil
        historyReporter.finish(session, playbackTime: progress, duration: duration, completed: completed)
    }

    /// Feed the listening accumulators from the periodic time observer.
    /// A paused or buffering player still re-anchors, so the gap never
    /// counts as heard.
    func samplePlaybackReporting() {
        guard !isScrubbing else { return }
        samplePlaybackReporting(position: livePlaybackTime,
            advancing: isPlaying && !isBuffering)
    }

    func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        kugouReporter.sample(position: position, advancing: advancing)
        cloudHistoryReporter.sample(position: position, advancing: advancing)
        localHistoryRecorder.sample(position: position, advancing: advancing)
    }
}
#endif
