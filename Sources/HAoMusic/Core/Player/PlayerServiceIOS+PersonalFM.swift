#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+PersonalFM.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Personal FM (incl. Qishui scene feeds) of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Personal FM (incl. Qishui scene feeds)

    func startFM() {
        guard !isFMMode || !isPlaying else { return }
        fmProvider = nil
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
                // A Qishui scene is a Qishui FM session: the FM page's
                // provider badge must say so (Phase 4 roaming display).
                self.fmProvider = .qishui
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
            // Strict per-platform isolation (B1): `/radio/trash/add` is
            // NetEase-only (catalog `.fmFeedback`: QQ/Kugou nil) — a
            // foreign FM track's id must never reach it. The advance
            // already happened; there is nothing to record for a foreign
            // track, so skip silently instead of failing with a toast.
            guard track.isNetEaseResolvable else { return }
            do {
                try await MusicAPI.fmTrash(id: track.id)
            } catch {
                // A silent try? used to leave the listener believing the
                // song was marked "don't like" while the server never
                // recorded it (01-F12): say so, like toggleLike does.
                Self.resolveLog.error("FM trash failed: \(String(describing: error), privacy: .public)")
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
    func reportFMFailure(_ message: String) {
        fmErrorMessage = message
        guard !isCarPlayConnected else { return }
        ToastCenter.shared.show(message)
    }

    /// Whether a CarPlay session is live right now.
    var isCarPlayConnected: Bool {
        UIApplication.shared.connectedScenes.contains { $0 is CPTemplateApplicationScene }
    }

    func fmAdvance(manual: Bool = false) async {
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        // A new advance starts clean; a failure below re-sets it.
        fmErrorMessage = nil
        if fmUpcoming.isEmpty {
            if let feedState = qishuiFeedState {
                // Qishui scene feed continues page by page.
                do {
                    let page = try await QishuiMusicAPI.shared.feedPage(feedState)
                    qishuiFeedState = page.state
                    fmUpcoming = (try? PlatformMusicAPI.shared.tracks(page.songs)) ?? []
                } catch {
                    // B10: a dead feed is a failure to report, not an
                    // empty scene — a cancelled fetch just ends the
                    // advance silently (the listener is still on the
                    // current song).
                    guard !(error is CancellationError) else { return }
                    qishuiFeedState = nil
                    reportFMFailure(PlaybackFailure.describe(error))
                    return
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
            if let feedState = qishuiFeedState {
                do {
                    let page = try await QishuiMusicAPI.shared.feedPage(feedState)
                    qishuiFeedState = page.state
                    fmUpcoming.append(contentsOf: (try? PlatformMusicAPI.shared.tracks(page.songs)) ?? [])
                } catch {
                    // B10: the refill runs in the background while the
                    // new song is already playing — a failed page only
                    // means the next advance refills then; report it so
                    // the failure is visible instead of silently empty.
                    // A cancelled refill is superseded, not a failure.
                    if !(error is CancellationError) {
                        reportFMFailure(PlaybackFailure.describe(error))
                    }
                }
            } else if let more = try? await fetchFMTracks() {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    /// FM feed per provider: NetEase 私人漫游, QQ 雷达 / 猜你喜欢,
    /// KuGou 私人 FM, Bodian 推荐. Qishui scenes run through the feed
    /// state in fmAdvance instead of this helper.
    func fetchFMTracks() async throws -> [Track] {
        // FM roaming (Phase 4): the session's platform, not the
        // account's. Nil = the current platform (the pre-roaming
        // behaviour, unchanged).
        let provider = fmProvider ?? MusicProviderContext.shared.current
        if provider == .netease { return try await MusicAPI.personalFM() }
        return try await PlatformMusicAPI.shared.personalFM(provider: provider)
    }
}
#endif
