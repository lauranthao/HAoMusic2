import SwiftUI
import Combine

/// Phase 3 (0.2.0): the player cover + its tap behavior — moved out of
/// `NowPlayingView.swift` (`artworkView` / `artworkSurface` became
/// `NowPlayingArtworkView`; the cover itself is still resolved by the
/// caller). No behavior change: the view owns no artwork state, so the
/// hold-last-cover no-flash design is untouched.
/// `NowPlayingArtworkStore` was checked and NOT reused: it only covers
/// the macOS path; iOS keeps its own `loadedArtwork` / `lastArtworkImage`.
struct NowPlayingArtworkView: View {
    var size: CGFloat
    var cornerRadius: CGFloat = Theme.Radius.detail
    var image: PlatformImage?
    var displayedTrackID: Int?
    var isPlaying: Bool
    var onTapArtwork: (() -> Void)? = nil
    var onOpenDestination: (Destination) -> Void

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if settings.openAlbumOnArtworkClick,
               let album = player.currentTrack?.album, album.id != 0, !album.name.isEmpty {
                Button {
                    onOpenDestination(.album(album.id, nil))
                } label: {
                    artworkSurface(size: size, cornerRadius: cornerRadius)
                }
                .buttonStyle(.plain)
                .noFocusRing()
                .accessibilityLabel("打开专辑：\(album.name)")
            } else if let onTapArtwork {
                artworkSurface(size: size, cornerRadius: cornerRadius)
                    .onTapGesture(perform: onTapArtwork)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("显示歌词")
            } else {
                artworkSurface(size: size, cornerRadius: cornerRadius)
            }
        }
        // Swipe the artwork to skip (Phase 10, NowPlayingArtworkSwipe):
        // left = next, right = previous. On the shared component, so the
        // portrait, landscape and compact layouts all get it. Tap still
        // opens lyrics / the album — the drag only claims a touch that
        // actually moves (24pt), and only a deliberate horizontal swipe
        // (48pt, flatter than tall) skips. `previous()` already no-ops in
        // FM and restarts the track past 4s, so no extra gating here.
        .gesture(
            DragGesture(minimumDistance: 24, coordinateSpace: .local)
                .onEnded { value in
                    guard player.currentTrack != nil else { return }
                    let translation = value.translation
                    guard abs(translation.width) > 48,
                          abs(translation.width) > abs(translation.height) * 1.5 else { return }
                    if translation.width < 0 {
                        player.next()
                    } else {
                        player.previous()
                    }
                }
        )
    }

    private func artworkSurface(size: CGFloat, cornerRadius: CGFloat = Theme.Radius.detail) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.08))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))
                )
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    // The cover crossfades on `displayedTrackID`,
                    // which only advances when the new cover has arrived
                    // (see `applyArtwork`): the old cover holds until
                    // then instead of flashing the placeholder.
                    .id(displayedTrackID)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
        .animation(AppAnimation.quick, value: image != nil)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: displayedTrackID)
        .scaleEffect(isPlaying ? 1 : 0.95)
        .animation(reduceMotion ? nil : AppAnimation.spring, value: isPlaying)
        .modifier(PlayingArtworkBounce(isPlaying: isPlaying, enabled: size >= 120))
    }
}

/// Deleted in the build-7 pass: the cover no longer swells ~5% on play
/// (the 1.055 bounce). Playing vs paused is carried by the paused
/// shrink in `artworkSurface` / `immersiveArtworkSurface` alone.
/// Kept as a no-op so existing call sites still compile.
struct PlayingArtworkBounce: ViewModifier {
    let isPlaying: Bool
    let enabled: Bool

    func body(content: Content) -> some View {
        content
    }
}

#if os(iOS)
enum ImmersiveArtworkTransition {
    /// The one cover↔lyrics motion: the shared spring.
    static let animation = AppAnimation.spring
    static let compactArtworkDimension: CGFloat = 72
    static let compactHeaderSpacing: CGFloat = 12
    static let expandedMetadataOffset = -(
        compactArtworkDimension + compactHeaderSpacing
    )
}

enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

#endif
