#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+Lyrics.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Lyrics (cursor + loading) of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Lyrics (cursor + loading)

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
    func updateLyricsCursor(at seconds: TimeInterval) {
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

    func loadLyrics(for track: Track, generation: Int) async {
        // A song imported on this device has no lyrics page on any service:
        // mark it as having no lyrics so the UI shows nothing instead of
        // waiting on a load that will never come.
        if LocalMusicStore.shared.isLocal(track.id) {
            lyrics = ParsedLyrics()
            return
        }
        if let saved = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: DownloadManager.scope) {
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
            if SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
                await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: DownloadManager.scope)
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
            if SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
                await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: DownloadManager.scope)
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
        if SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
            await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: DownloadManager.scope)
        }
    }
}
#endif
