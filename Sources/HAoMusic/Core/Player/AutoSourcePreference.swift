#if os(iOS)
import Combine
import Foundation

/// The automatic source preference (Phase 7, N15): watches what the
/// player is actually serving, and once per track offers a strictly
/// better custom source when the serving tier is below Hi-Res.
///
/// The guardrails, each deliberate:
/// - Downloaded songs are exempt — a local file is already the best
///   copy, and switching away from it would be a downgrade.
/// - A track already pinned to a custom source is exempt — the
///   listener chose it, the automatic pass must not override it.
/// - A track already playing from a custom source is exempt.
/// - The evaluation only runs on a cheap connection: on metered or
///   constrained networks the automatic pass stays quiet (a manual
///   switch from the picker is always available).
/// - Once per track: a second evaluation for the same track id is a
///   no-op, even if the serving tier changes again.
@MainActor
final class AutoSourcePreference {
    static let shared = AutoSourcePreference()
    private init() {}

    private var cancellables = Set<AnyCancellable>()
    private var evaluatedTrackID: Int?

    func startObserving(player: PlayerService) {
        player.$currentTrack
            .combineLatest(player.$servedQuality)
            .sink { [weak self] track, served in
                guard let self, let track else { return }
                self.evaluate(player: player, track: track, servedQuality: served.flatMap(AudioQuality.init(rawValue:)))
            }
            .store(in: &cancellables)
    }

    /// The pure decision: is this track eligible for an automatic
    /// upgrade at all? The probe result decides the rest.
    static func shouldAutoPrefer(servedQuality: AudioQuality?,
                                 playsDownloadedCopy: Bool,
                                 pinned: PinnedPlaybackSource?,
                                 currentUnblockSourceID: AudioSourceID?,
                                 autoEnabled: Bool,
                                 networkConnected: Bool,
                                 networkExpensive: Bool) -> Bool {
        guard autoEnabled,
              networkConnected, !networkExpensive,
              !playsDownloadedCopy,
              pinned == nil,
              currentUnblockSourceID == nil,
              let servedQuality, servedQuality < .hires
        else { return false }
        return true
    }

    private func evaluate(player: PlayerService, track: Track, servedQuality: AudioQuality?) {
        let network = DownloadManager.shared.network
        guard Self.shouldAutoPrefer(servedQuality: servedQuality,
                                    playsDownloadedCopy: player.playsDownloadedCopy,
                                    pinned: player.pinnedSource,
                                    currentUnblockSourceID: player.currentUnblockSourceID,
                                    autoEnabled: SettingsManager.shared.autoPreferSource,
                                    networkConnected: network.connected,
                                    networkExpensive: network.expensive || network.constrained),
              evaluatedTrackID != track.id
        else { return }
        evaluatedTrackID = track.id
        Task {
            // First usable custom source wins the search — the picker
            // probes everything, the automatic pass only needs the
            // best one.
            let rows = await DownloadSourceSearch.search(track: track, quality: .hires, firstFoundOnly: true)
            // The track may have changed while the search ran, or the
            // listener may have pinned a source by hand.
            guard player.currentTrack?.id == track.id,
                  player.pinnedSource == nil,
                  let bestRow = DownloadSourceSearch.bestRow(in: rows),
                  case .found(let measured, _, _, _, _) = bestRow.result,
                  (measured?.rank ?? -1) > (servedQuality?.rank ?? -1)
            else { return }
            _ = await player.switchSource(to: .custom(bestRow.pin))
        }
    }
}
#endif
