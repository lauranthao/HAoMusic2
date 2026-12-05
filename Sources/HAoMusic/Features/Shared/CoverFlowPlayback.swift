import Combine
import SwiftUI

/// One platform's version of an album. A tuple can't be Hashable, so the pair is a named type.
struct CoverFlowAlbumVersion: Hashable {
    let provider: MusicProvider
    let id: Int
}

/// What a card plays.
enum CoverFlowTarget: Hashable {
    /// Every platform's version of one album, tried in the card's order.
    /// (The reference's playAlbum only asked NetEase — HAo tries each
    /// platform the album is known on, first playable one wins.)
    case album([CoverFlowAlbumVersion], name: String)
    case playlist(MusicProvider, Int, name: String)
    case track(Int)

    func isCurrent(source: PlaySource, trackID: Int?) -> Bool {
        guard let trackID else { return false }
        switch (self, source) {
        case (.track(let id), _): return id == trackID
        case (.album(let ids, _), .album(let id)): return ids.contains { $0.id == id }
        case (.playlist(_, let id, _), .playlist(let current)): return id == current
        default: return false
        }
    }
}

/// Plays whole albums and playlists from their cards, without opening them.
@MainActor
final class CoverFlowPlayback: ObservableObject {
    static let shared = CoverFlowPlayback()
    @Published private(set) var loading: CoverFlowTarget?
    private var request: Task<Void, Never>?

    func play(_ target: CoverFlowTarget) {
        guard loading != target else { return }
        request?.cancel()
        loading = target
        request = Task {
            do {
                switch target {
                case .album(let ids, let name): try await playAlbum(ids, name: name)
                case .playlist(let provider, let id, let name): try await playPlaylist(provider: provider, id: id, name: name)
                case .track: break
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { ToastCenter.shared.show(error.localizedDescription) }
            }
            if !Task.isCancelled { loading = nil }
        }
    }

    /// Tries each platform the album is known on, in the card's order:
    /// the first one that returns songs plays. A platform that fails or
    /// has no songs is skipped, never shown as an error.
    private func playAlbum(_ ids: [CoverFlowAlbumVersion], name: String) async throws {
        var lastError: (any Error)?
        for version in ids {
            do {
                let response = try await MusicAPI.album(provider: version.provider, id: version.id)
                try Task.checkCancellation()
                guard !response.songs.isEmpty else { continue }
                PlayerService.shared.play(tracks: response.songs, source: .album(version.id), context: .album(id: version.id, name: name))
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        throw MusicProviderError.missingTrack
    }

    /// The saved copy, or the first page, is enough to start with. The
    /// loader is scoped to the card's platform, and snapshots are off:
    /// a card play must not rewrite the detail page's saved copy.
    private func playPlaylist(provider: MusicProvider, id: Int, name: String) async throws {
        let content = PlaylistContent(
            playlistID: id, snapshots: nil, accountScope: { nil },
            detailLoader: { playlistID in
                try await MusicProviderContext.scope(provider) {
                    if playlistID < 0 { return try await PlatformMusicAPI.shared.playlistDetail(id: playlistID) }
                    return try await MusicAPI.playlistDetail(id: playlistID)
                }
            },
            tracksLoader: { ids in
                try await MusicProviderContext.scope(provider) {
                    try await MusicAPI.songDetails(ids: ids)
                }
            })
        var finished = false
        Task {
            await content.load()
            finished = true
        }
        while content.orderedTracks.isEmpty, !finished { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        guard !content.orderedTracks.isEmpty else {
            ToastCenter.shared.show(content.errorMessage ?? String(localized: "歌单暂无歌曲"))
            return
        }
        PlayerService.shared.play(tracks: content.orderedTracks, source: .playlist(id),
                                  context: .playlist(id: id, name: name))
    }
}

/// The play control in the centered card's corner.
struct CoverFlowPlayButton: View {
    let target: CoverFlowTarget
    let side: CGFloat
    let onPlay: () -> Void
    @ObservedObject private var playback = CoverFlowPlayback.shared
    @State private var isPlaying = PlayerService.shared.isPlaying
    @State private var source = PlayerService.shared.source
    @State private var trackID = PlayerService.shared.currentTrack?.id

    private var isCurrent: Bool { target.isCurrent(source: source, trackID: trackID) }
    private var size: CGFloat { max(36, min(48, side * 0.17)) }

    var body: some View {
        let pauses = isCurrent && isPlaying
        Button {
            if isCurrent { PlayerService.shared.togglePlayPause() } else { onPlay() }
        } label: {
            ZStack {
                Circle().fill(.black.opacity(0.45))
                Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
                if playback.loading == target {
                    ProgressView().tint(.white).controlSize(.small)
                } else {
                    Image(systemName: pauses ? "pause.fill" : "play.fill")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: pauses ? 0 : size * 0.03)
                }
            }
            .frame(width: size, height: size)
            // Easier to hit than it looks.
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pauses ? "暂停" : "播放")
        .accessibilityIdentifier("coverFlowPlay")
        .onReceive(PlayerService.shared.$isPlaying.removeDuplicates()) { isPlaying = $0 }
        .onReceive(PlayerService.shared.$source.removeDuplicates()) { source = $0 }
        .onReceive(PlayerService.shared.$currentTrack.map { $0?.id }.removeDuplicates()) { trackID = $0 }
    }
}
