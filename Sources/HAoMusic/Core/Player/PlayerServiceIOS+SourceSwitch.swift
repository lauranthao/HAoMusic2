#if os(iOS)
import Foundation

/// A pinned playback source (Phase 7, N15): the track a manual source
/// choice applies to, and the pin it chose. The player remembers it so
/// a retry re-asks the same pin and the picker can mark the current row.
/// A track change clears it.
struct PinnedPlaybackSource: Equatable {
    let trackID: Int
    let pin: CustomSourcePin
}

/// A manual source choice for the playing song (Phase 7, N15): one of
/// the track's own platform's tiers, or one probed custom source.
enum PlaybackSourceChoice: Equatable {
    case official(AudioQuality)
    case custom(CustomSourcePin)
}

@MainActor
extension PlayerService {

    /// Switches the playing song to another source, in place, from the
    /// current position (Phase 7, N15). A manual switch clears the
    /// track's custom-source failure memory first — the same rule
    /// manual playback follows — and bumps the resolve generation so
    /// an in-flight resolve for the old choice can never install
    /// after this one. Returns true only when the new stream opened.
    ///
    /// Failure ownership follows the existing open-loop protocol: the
    /// custom branch sets `openingUnblockGeneration`, so the item
    /// failure callback defers to this function and the recovery here
    /// re-runs the automatic chain; the official branch has no such
    /// gate, so the failure callback owns its own recovery and this
    /// function only reports the failure.
    func switchSource(to choice: PlaybackSourceChoice) async -> Bool {
        guard let track = currentTrack else { return false }
        await UnblockFailureMemory.shared.remove(source: .custom, trackID: track.id)
        resolveGeneration += 1
        let generation = resolveGeneration
        attemptedUnblockSources.removeAll()
        isSwitchingAudioQuality = true
        defer {
            // A newer switch may already be running: only the latest
            // one clears the flag.
            if resolveGeneration == generation { isSwitchingAudioQuality = false }
        }
        let position = PlaybackPlatforms.clampedResumePosition(
            currentPosition: livePlaybackTime, currentDuration: duration, newDuration: track.duration)

        switch choice {
        case .official(let quality):
            guard let stream = await Self.officialStreamURL(track: track, quality: quality) else {
                ToastCenter.shared.show(String(localized: "官方音源暂无此音质"))
                return false
            }
            pinnedSource = nil
            currentUnblockSourceID = nil
            unblockSource = nil
            servedQuality = stream.servedQuality?.rawValue ?? quality.rawValue
            isTrial = false
            let result = await loadResolvedURL(track, url: stream.url,
                                               durationMS: track.durationMS > 0 ? track.durationMS : nil,
                                               generation: generation, resumeAt: position,
                                               awaitsOpenOutcome: true)
            switch result {
            case .loaded:
                ToastCenter.shared.show(String(localized: "已切换到官方音源"))
                return true
            case .superseded:
                return false
            case .failed:
                servedQuality = nil
                ToastCenter.shared.show(String(localized: "切换失败"))
                return false
            }

        case .custom(let pin):
            guard let resolved = try? await CustomAudioSourceProvider.resolvePinned(track: track, pin: pin) else {
                ToastCenter.shared.show(String(localized: "该音源暂无法播放"))
                return false
            }
            pinnedSource = PinnedPlaybackSource(trackID: track.id, pin: pin)
            currentUnblockSourceID = .custom
            unblockSource = resolved.displayName
            servedQuality = resolved.servedQuality?.rawValue
            isTrial = false
            openingUnblockGeneration = generation
            let result = await loadResolvedURL(track, url: resolved.url, durationMS: nil,
                                               generation: generation, resumeAt: position,
                                               awaitsOpenOutcome: true)
            openingUnblockGeneration = nil
            switch result {
            case .loaded:
                if let source = unblockSource {
                    ToastCenter.shared.show(String(localized: "已切换到第三方音源：\(source)"))
                }
                return true
            case .superseded:
                return false
            case .failed:
                pinnedSource = nil
                currentUnblockSourceID = nil
                unblockSource = nil
                servedQuality = nil
                ToastCenter.shared.show(String(localized: "切换失败"))
                resolveGeneration += 1
                await resolveAndLoad(track, generation: resolveGeneration, resumeAt: position)
                return false
            }
        }
    }

    /// The track's own platform's stream at exactly one tier (Phase 7,
    /// N15): no fallback to standard, no trial-only tiers. Mirrors the
    /// official branches of the resolve chain, so the picker offers
    /// exactly the tiers the player itself would serve. Returns the
    /// stream and the tier the server actually returned for it.
    static func officialStreamURL(track: Track, quality: AudioQuality) async -> (url: URL, servedQuality: AudioQuality?)? {
        // QQ: the vkey flow, straight from the songmid. A refusal
        // (VIP-only over anonymous auth) is nil, not an error — the
        // picker simply does not offer the tier.
        if let qqMid = track.qqMid, !qqMid.isEmpty {
            do {
                let resolved = try await QQMusicAPI.shared.playback(
                    songmid: qqMid, mediaMid: track.qqMediaMid,
                    quality: ProviderAudioQuality(rawValue: quality.rawValue) ?? .current)
                if let urlString = resolved.result?.url,
                   let url = track.remotePlaybackURL(urlString) {
                    return (url, resolved.result?.quality)
                }
            } catch {
                if error is CancellationError { return nil }
            }
            return nil
        }
        // KuGou / Qishui / Bodian: the platform's own endpoint.
        if let song = track.platformSong, song.source != .qq, song.source != .netease {
            do {
                if let data = try await PlatformMusicAPI.shared.songURLs(ids: [track.id], level: quality.rawValue).first,
                   data.freeTrialInfo == nil,
                   let urlString = data.url, !urlString.isEmpty,
                   let url = track.remotePlaybackURL(urlString) {
                    return (url, data.level.flatMap(AudioQuality.init(rawValue:)) ?? quality)
                }
            } catch {
                if error is CancellationError { return nil }
            }
            return nil
        }
        // NetEase (or a legacy track with no platform handle): the
        // per-tier request, never the standard-falling-back one.
        guard track.isNetEaseResolvable else { return nil }
        do {
            guard let data = try await MusicAPI.songURLRetrying(ids: [track.id], level: quality.rawValue).first,
                  data.freeTrialInfo == nil,
                  let urlString = data.url, !urlString.isEmpty,
                  let url = track.remotePlaybackURL(urlString) else { return nil }
            return (url, data.level.flatMap(AudioQuality.init(rawValue:)) ?? quality)
        } catch {
            return nil
        }
    }
}
#endif
