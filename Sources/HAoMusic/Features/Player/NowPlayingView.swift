import SwiftUI
import Combine

/// Immersive full-window now-playing page: artwork-tinted gradient backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// True while W-A's mini-player → full-player morph is running
    /// (key owned by IOSMainWindow; `morphVisible && morphPhase < 1 &&
    /// !reduceMotion`). While true the in-place covers below stay
    /// clear so only the morph overlay's cover is visible; the cover
    /// anchors keep publishing, so the overlay never loses the frame.
    @Environment(\.isPlayerMorphing) private var isPlayerMorphing
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingDragAction) private var dismissNowPlayingDragAction
    #endif

    #if os(iOS)
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    /// The last cover actually shown. A track change swaps `loadedArtwork`
    /// to the new URL before its image loads, which used to drop the
    /// artwork to the grey placeholder + vivid gradient for one flash
    /// (chen 2026-12-01: tapping next flashes the player). `artworkImage`
    /// falls back to this until the new cover lands.
    @State private var lastArtworkImage: PlatformImage?
    /// The track whose cover is on screen. Only advances when that track's
    /// image has actually arrived — the cover + backdrop crossfade on this,
    /// not on `currentTrack`, so nothing moves until the new cover is ready.
    @State private var displayedArtworkTrackID: Int?
    #endif
    @State private var activeIndex: Int?
    /// The line the list has already scrolled to. A cursor update for the
    /// line already followed must not restart the scroll animation, and a
    /// jump of more than one line is a seek or a line tap — snap straight
    /// there instead of animating across the gap.
    @State private var followedIndex: Int?
    @State private var isUserScrolling = false
    @State private var showLyricsOnMobile = false
    /// Counts full-screen lyrics openings on iOS. The lyrics lists are
    /// pre-mounted behind the artwork, so their `onAppear` runs at
    /// player-open, not lyrics-open; bumping this when the page opens is
    /// the re-centre signal the lists listen for.
    @State private var lyricsRecenterNonce = 0
    /// The delayed second re-centre attempt after a lyrics opening;
    /// cancelled when a newer opening (or a track change) supersedes it.
    @State private var lyricsRecenterTask: Task<Void, Never>?
    /// While the full-screen lyrics page is up, the playback controls start
    /// hidden so the lyrics run to the bottom edge; tapping blank lyrics
    /// calls them back (the tap-to-toggle interface). Reset on every lyrics
    /// enter/exit so the next entry starts hidden.
    @State private var lyricsControlsRevealed = false
    /// The playback controls are hidden only while the lyrics page is up and
    /// the user has not called them back with a blank tap.
    private var lyricsControlsHidden: Bool {
        showLyricsOnMobile && !lyricsControlsRevealed
    }
    @State private var showQueueOnMobile = false
    /// Lyrics or comments in the regular page's right column (macOS, iPad).
    @State private var regularColumnPage = RegularColumnPage.lyrics
    #if os(iOS)
    @State private var showSoundEffects = false
    #endif

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 720
            ZStack {
                backdrop

                if isCompact {
                    // Cap the compact layout at the screen height. The
                    // lyrics middle is a ScrollView (inside the pager's
                    // TabView) whose ideal height is its full content, so
                    // without a cap the VStack sizes taller than the screen
                    // in the lyrics state and shoves the scrubber, transport
                    // and secondary row off the bottom edge (#18). A max cap
                    // only binds when the content overflows: the artwork
                    // state is shorter than the screen and stays exactly as
                    // it is; the lyrics state flexes the middle and the
                    // lyrics scroll inside it.
                    compactLayout(size: geo.size)
                        .frame(maxHeight: geo.size.height)
                } else {
                    #if os(iOS)
                    switch settings.landscapeNowPlayingStyle {
                    case .classic:
                        regularLayout(size: geo.size)
                    case .immersive:
                        landscapeImmersiveLayout(size: geo.size)
                    }
                    #else
                    regularLayout(size: geo.size)
                    #endif
                }
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            #if os(macOS)
            .overlay(alignment: .topTrailing) {
                // Toward the top-trailing corner, level with the window
                // buttons (#128): a 36pt bubble whose center matches the 14pt
                // traffic lights (y 19…33 inside the 52pt titlebar). Clear of
                // the leading corner, where the sidebar toggle sits on the
                // page below.
                collapseButton(diameter: 36, glyphSize: 14)
                    .padding(.top, 8)
                    .padding(.trailing, 24)
            }
            #else
            .overlay(alignment: .topLeading) {
                if showsClassicChrome(isCompact: isCompact) {
                    collapseButton(diameter: 36, glyphSize: 14)
                        .padding(.top, 20)
                        .padding(.leading, 20)
                }
            }
            #endif
            .overlay(alignment: .topTrailing) {
                if isCompact, showsClassicChrome(isCompact: isCompact) {
                    HStack(spacing: 8) {
                        #if os(iOS)
                        // The EQ button used to sit here; the reference design
                        // moved it into the "..." menu instead. Hidden while
                        // the full-screen lyrics page is up: its title row
                        // carries its own "..." menu, and this one would sit
                        // on top of the title row's buttons.
                        if !showLyricsOnMobile {
                            soundEffectsMenu()
                        }
                        #endif

                        // No lyrics matched this song: there is no lyrics
                        // page to open, so hide the toggle. While loading
                        // (lyrics == nil) it stays, and while the lyrics
                        // page is open it stays so the user can go back.
                        if player.lyrics?.isEmpty != true || showLyricsOnMobile {
                            Button {
                                // Plain set: the staged lyrics motion is
                                // driven by the `showLyricsOnMobile` value,
                                // and a spring transaction here would
                                // override its timing.
                                showLyricsOnMobile.toggle()
                            } label: {
                                Image(systemName: showLyricsOnMobile ? "music.note" : "quote.bubble")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(showLyricsOnMobile ? Theme.accent : .primary.opacity(0.85))
                                    .frame(width: 36, height: 36)
                                    .background(.primary.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                    .padding(.top, 20)
                    .padding(.trailing, 20)
                }
            }
            #if os(iOS)
            .overlay(alignment: .topTrailing) {
                // The non-compact two-column page (iPad split-screen,
                // iPhone landscape classic style) has no "..." menu
                // anywhere else, so the equalizer gets one here. The
                // landscape immersive page keeps its own utility row.
                if !isCompact, settings.landscapeNowPlayingStyle == .classic {
                    soundEffectsMenu()
                        .padding(.top, 20)
                        .padding(.trailing, 20)
                }
            }
            #endif
            #if os(iOS)
            .overlay {
                if settings.nowPlayingMode == .minimal && showQueueOnMobile {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showQueueOnMobile = false }
                        .accessibilityLabel("关闭播放列表")
                        .accessibilityAddTraits(.isButton)
                }
            }
            #endif
        }
        #if os(macOS)
        // The window toolbar is hidden while this page is up, but SwiftUI keeps
        // reserving its safe area, which pushed the whole immersive layout —
        // close button included — a toolbar's height down from the window top.
        // iOS keeps its safe area: there the inset is the status bar / notch.
        .ignoresSafeArea()
        #endif
        .preferredColorScheme(.dark)
        .onChange(of: windowVisibility.isVisible) { visible in
            Task { @MainActor in LyricBlurGate.shared.setWindowActive(visible) }
        }
        #if os(iOS)
        .soundEffectsPresentation(
            isPresented: $showSoundEffects,
            settings: settings
        )
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { onOpenDestination(.downloaded) },
            enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        #endif
        #if os(iOS)
        .onAppear {
            // 打开播放器永远先显示封面那一面，不强制跳歌词；想看歌词点封面或歌词按钮。
            showLyricsOnMobile = false
            showQueueOnMobile = false
        }
        .onChange(of: settings.nowPlayingMode) { _ in
            showLyricsOnMobile = false
            showQueueOnMobile = false
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if settings.nowPlayingMode == .minimal || settings.nowPlayingMode == .vinyl {
                showLyricsOnMobile = false
            }
        }
        .onChange(of: showLyricsOnMobile) { isShown in
            // Entering or leaving lyrics resets the in-lyrics controls
            // toggle, so the controls always start hidden on entry.
            lyricsControlsRevealed = false
            Task { @MainActor in LyricBlurGate.shared.beginTransition() }
            // The lyrics lists are pre-mounted behind the artwork, so
            // their onAppear ran at player-open and never re-centres on
            // the sung line: opening the page is the re-centre signal.
            if isShown {
                lyricsRecenterNonce += 1
            }
        }
        .onChange(of: player.showNowPlaying) { _ in
            Task { @MainActor in LyricBlurGate.shared.beginTransition() }
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func showsClassicChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return !isCompact || settings.nowPlayingMode == .classic
        #else
        return true
        #endif
    }

    #if os(iOS)
    /// The "..." menu for the classic and regular layouts: the equalizer
    /// lives here (chen 2026-11-26), opening the same sound-effects sheet
    /// as the immersive/vinyl/minimal menus. Styled like the other chrome
    /// buttons (36pt circle; the landscape utility row passes 40 to match
    /// its circleButton/RoutePicker buttons). macOS has no in-player
    /// sheet — its EQ lives in Settings → 音效 — so this menu is iOS-only.
    private func soundEffectsMenu(diameter: CGFloat = 36) -> some View {
        Menu {
            Button {
                showSoundEffects = true
            } label: {
                Label("音效", systemImage: "waveform")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: diameter, height: diameter)
                .background(.primary.opacity(0.12), in: Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("playerMoreMenu")
    }
    #endif

    /// Collapse back to the browse UI. Shared by both platforms so the macOS
    /// layout can park it beside the window buttons (#128).
    private func collapseButton(diameter: CGFloat, glyphSize: CGFloat) -> some View {
        Button {
            close()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: diameter, height: diameter)
                .background(.primary.opacity(0.12), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        followedIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
        }
    }

    /// Re-centre the lyrics list on the sung line when the full-screen
    /// lyrics page opens. The first attempt runs at once (the list is
    /// already laid out — it was pre-mounted behind the artwork); the
    /// second lands ~0.5 s later, after the staged open motion settles,
    /// in case the first fired before layout settled. Both stand down
    /// while the user is scrolling by hand, so the 3 s hold in
    /// `LyricsScrollTracking` keeps working untouched.
    private func recenterToCursor(proxy: ScrollViewProxy) {
        guard !isUserScrolling else { return }
        adoptCursor(proxy: proxy)
        lyricsRecenterTask?.cancel()
        lyricsRecenterTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            guard !isUserScrolling else { return }
            adoptCursor(proxy: proxy)
        }
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL) ?? lastArtworkImage
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        loadedArtworkColors
        #endif
    }

    private var backdrop: some View {
        // No wallpaper here: chen 2026-11-26 — the player never shows the
        // wallpaper, only the pages do.
        FluidColorField(image: artworkImage, colors: colors, trackID: displayedArtworkTrackID)
            .ignoresSafeArea()
            // Reduce Motion: the palette swap is instant, not a dissolve.
            .animation(reduceMotion ? nil : AppAnimation.spring, value: colors)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: displayedArtworkTrackID)
    }

    /// The player backdrop, round 3: the cover itself, blown up 1.24x and
    /// blurred hard (radius 80) at near-flat saturation (0.92), under a
    /// black gradient that is light at the top (0.34), lightest mid-page
    /// (0.20) and deep at the bottom (0.79), so the white title,
    /// transport and time rows keep their contrast on any cover. The page
    /// is forced dark (`.preferredColorScheme(.dark)` on the body), so
    /// this reads the same in both system appearances. The old field —
    /// palette orbs at saturation 1.35 — is gone: the backdrop is the
    /// cover now, not its palette. (The landscape karaoke page keeps its
    /// own StaticKaraokeBackdrop — the P2-5 deferred item — untouched.)
    private struct FluidColorField: View {
        let image: PlatformImage?
        let colors: ArtworkColors
        let trackID: Int?

        var body: some View {
            GeometryReader { geo in
                ZStack {
                    if let image {
                        Image(platformImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(1.24)
                            .blur(radius: 80)
                            .saturation(0.92)
                            // A new track is a new image identity: the old
                            // cover dissolves out and the new one in
                            // instead of cutting (driven by the animation
                            // on `trackID` at the call site).
                            .id(trackID)
                            .transition(.opacity)
                    } else {
                        // No cover yet: the palette gradient holds the
                        // tint until the artwork loads.
                        LinearGradient(
                            colors: [colors.primary, colors.secondary],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    }
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.34), location: 0),
                            .init(color: .black.opacity(0.20), location: 0.5),
                            .init(color: .black.opacity(0.79), location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .accessibilityHidden(true)
        }
    }

    /// Deleted in the build-7 pass: the cover no longer swells ~5% on play
    /// (the 1.055 bounce). Playing vs paused is carried by the paused
    /// shrink in `artworkSurface` / `immersiveArtworkSurface` alone.
    /// Kept as a no-op so existing call sites still compile.
    private struct PlayingArtworkBounce: ViewModifier {
        let isPlaying: Bool
        let enabled: Bool

        func body(content: Content) -> some View {
            content
        }
    }

    #if os(iOS)
    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(768)
    }

    private func loadArtwork() async {
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            // A track with no artwork at all is the only case that
            // clears the palette; a track change keeps the previous
            // palette until the new cover's loads (no flash to fallback).
            loadedArtworkColors = .fallback
            // No cover coming: drop the held image too, or the old
            // cover would sit on a track that has none.
            lastArtworkImage = nil
            displayedArtworkTrackID = nil
            return
        }
        // Seed from the in-memory cache (the CachedAsyncImage trick): a
        // track change to an already-decoded cover swaps instantly instead
        // of flashing the placeholder while the new image loads.
        loadedArtwork = CachedImageState(url: url, image: ImageCache.shared.cachedImage(for: url))
        if let seeded = loadedArtwork.image(for: url) {
            applyArtwork(seeded, for: url, cacheKey: urlString)
        }
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image { applyArtwork(image, for: url, cacheKey: urlString) }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
        lastArtworkImage = image
        // The new cover is in: advance the on-screen identity so the
        // cover + backdrop crossfade to it now (not at tap time).
        displayedArtworkTrackID = player.currentTrack?.id
    }
    #endif

    // MARK: - Layouts

    private func regularLayout(size: CGSize) -> some View {
        // Everything below the artwork needs ~300pt; shrink the artwork on
        // short displays (iPhone landscape) instead of clipping it.
        let artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        // Cap the two-column band and centre it. Spreading each column to
        // `.infinity` across an ultra-wide display (iPad landscape, ~1368pt)
        // left the left column's content floating in an oversized half and a
        // wide blank gutter on the right (#62).
        let maxBandWidth: CGFloat = hasRegularRightColumn ? 1040 : 560
        return HStack(spacing: 0) {
            leftColumn(artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
            if hasRegularRightColumn {
                regularRightColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: maxBandWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.Spacing.group)
        .padding(.vertical, size.height < 500 ? 24 : 40)
    }

    #if os(iOS)
    /// Full-screen karaoke page for iPhone landscape / iPad. The scrubber is
    /// deliberately absent: the sung line and its wipe own the middle of the
    /// screen, the track sits at the bottom-left and the transport at the
    /// bottom-right, over a slowly drifting artwork backdrop.
    private func landscapeImmersiveLayout(size: CGSize) -> some View {
        ZStack {
            StaticKaraokeBackdrop(image: artworkImage, colors: colors)

            VStack(spacing: 0) {
                landscapeUtilityRow
                    .padding(.top, Theme.Spacing.component)
                    .padding(.trailing, Theme.Spacing.group)

                Group {
                    if showQueueOnMobile {
                        CompactQueueContent()
                            .transition(.opacity)
                    } else {
                        lyricsScroll(
                            horizontalPadding: 60,
                            karaoke: true
                        )
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: 1000)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(AppAnimation.quick, value: showQueueOnMobile)

                HStack(alignment: .center, spacing: Theme.Spacing.control) {
                    landscapeNowPlayingMetadata
                    Spacer(minLength: 12)
                    landscapeTransportRow
                }
                .padding(.horizontal, Theme.Spacing.group)
                .padding(.bottom, max(16, size.height * 0.03))
            }
        }
    }

    private var landscapeUtilityRow: some View {
        HStack(spacing: Theme.Spacing.control) {
            Spacer(minLength: 0)

            circleButton(
                icon: "list.bullet", size: 15,
                tint: showQueueOnMobile ? Theme.accent : nil
            ) {
                withAnimation(AppAnimation.spring) {
                    showQueueOnMobile.toggle()
                }
            }
            .accessibilityLabel(showQueueOnMobile ? "关闭播放队列" : "显示播放队列")

            RoutePickerButton(diameter: 44, glyphSize: 18)

            // The EQ button used to sit in this row; the reference design moved
            // it into the "..." menu instead (chen 2026-11-26). 44pt to
            // match the row's other round buttons.
            soundEffectsMenu(diameter: 44)
        }
    }

    private var landscapeNowPlayingMetadata: some View {
        HStack(spacing: Theme.Spacing.control) {
            artworkView(size: 52, cornerRadius: Theme.Radius.large)

            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                    NowPlayingQualityBadge()
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .system(size: 15),
                        color: .white.opacity(0.8),
                        onOpenDestination: onOpenDestination
                    )
                    .lineLimit(1)
                }
            }
            // The title block fades as one unit on a track change, like the
            // other title rows.
            .id(player.currentTrack?.id)
            .transition(.opacity)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    private var landscapeTransportRow: some View {
        HStack(spacing: Theme.Spacing.component) {
            // The one transport: bare triangles, no circles.
            CompactTransportControls()
                .frame(width: 200)

            if let track = player.currentTrack {
                let liked = account.isLiked(track.id)
                Button {
                    Task { await account.toggleLike(trackID: track.id) }
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(liked ? Theme.accent : .white.opacity(0.85))
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            } else {
                // Keep the trailing slot so the transport never shifts.
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .accessibilityIdentifier("landscapeTransportRow")
    }

    /// A still backdrop for the karaoke page: the blurred cover over the
    /// palette gradient, with a luminance-scaled scrim. The looping
    /// 24 fps TimelineView drift (full-screen blur redraw + plusLighter
    /// glows) is gone — a static backdrop.
    private struct StaticKaraokeBackdrop: View {
        let image: PlatformImage?
        let colors: ArtworkColors

        var body: some View {
            GeometryReader { geo in
                ZStack {
                    LinearGradient(
                        colors: [colors.primary, colors.secondary],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )

                    if let image {
                        Image(platformImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(
                                width: geo.size.width * 1.5,
                                height: geo.size.height * 1.5
                            )
                            .blur(radius: 70)
                            .opacity(0.72)
                    }

                    LinearGradient(
                        colors: [
                            .black.opacity(0.1 + colors.brightness * 0.2),
                            .black.opacity(0.2 + colors.brightness * 0.5),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
    }
    #endif

    @ViewBuilder
    private func compactLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        case .classic:
            classicCompactLayout(size: size)
        case .immersive:
            immersiveCompactLayout(size: size)
        case .minimal:
            minimalCompactLayout(size: size)
        }
        #else
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        default:
            classicCompactLayout(size: size)
        }
        #endif
    }

    private func vinylCompactLayout(size: CGSize) -> some View {
        // Round 2: the 320 cap bound on every tall phone (390×844 was
        // 320). Cap 360: 390 → 337.6 (+17.6, height-bound), 402 → 349.6
        // (+29.6), 430 → 360 (+40); SE 375×667 stays 266.8 (height-bound,
        // unchanged).
        let discDimension = min(size.width - 32, size.height * 0.40, 360)
        let showsVinyl = !showLyricsOnMobile && !showQueueOnMobile

        return VStack(spacing: 0) {
            #if os(iOS)
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsVinyl,
                onOpenDestination: onOpenDestination,
                onOpenSoundEffects: { showSoundEffects = true }
            )
                .padding(.bottom, 10)
            #else
            Spacer().frame(height: 30)
            trackMetaView(width: discDimension)
                .padding(.bottom, Theme.Spacing.small)
            #endif

            ZStack {
                if showsVinyl {
                    VStack(spacing: 16) {
                        Spacer(minLength: 4)

                        VinylTurntableView(
                            artworkImage: artworkImage,
                            isPlaying: player.isPlaying,
                            trackId: player.currentTrack?.id,
                            size: discDimension,
                            onTap: {
                                // No lyrics matched this song: there is no
                                // lyrics page to open.
                                guard player.lyrics?.isEmpty != true else { return }
                                withAnimation(AppAnimation.spring) {
                                    showLyricsOnMobile = true
                                }
                            },
                            onNextTrack: {
                                player.next()
                            },
                            onPreviousTrack: {
                                player.previous()
                            }
                        )
                        .accessibilityIdentifier("vinylTurntable")

                        MiniLyricsView(onOpen: {
                            withAnimation(AppAnimation.spring) {
                                showLyricsOnMobile = true
                            }
                        })
                        .frame(maxWidth: .infinity, maxHeight: 80)

                        Spacer(minLength: 0)
                    }
                    .transition(.opacity)
                } else if showQueueOnMobile {
                    #if os(iOS)
                    CompactQueueContent()
                        .transition(.opacity)
                    #else
                    lyricsColumn
                        .transition(.opacity)
                    #endif
                } else {
                    #if os(iOS)
                    NowPlayingLyricsPager(isShown: true, horizontalInset: 32) {
                        IOSImmersiveLyricsColumn(recenterNonce: lyricsRecenterNonce)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(AppAnimation.spring) {
                                    showLyricsOnMobile = false
                                }
                            }
                    }
                    .transition(.opacity)
                    #else
                    lyricsColumn
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(AppAnimation.spring) {
                                showLyricsOnMobile = false
                            }
                        }
                        .transition(.opacity)
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            #if os(iOS)
            immersiveControls
            #else
            VStack(spacing: Theme.Spacing.component) {
                NowPlayingScrubber()
                    .padding(.horizontal, Theme.Spacing.group)
                controls()
            }
            .padding(.bottom, Theme.Spacing.component)
            #endif
        }
        .padding(.horizontal, Theme.Spacing.component)
    }

    /// The staged-motion curve for the full-screen lyrics page: the
    /// system's smooth spring where available, the matching timing curve
    /// below iOS 17 / macOS 14. Nil under Reduce Motion — the page swaps
    /// instantly instead.
    private func stagedMotion(duration: Double, delay: Double = 0) -> Animation? {
        guard !reduceMotion else { return nil }
        if #available(iOS 17, macOS 14, *) {
            return .smooth(duration: duration).delay(delay)
        }
        return .timingCurve(0.4, 0, 0.2, 1, duration: duration).delay(delay)
    }

    /// The lyrics panel's entrance spring (stiffness 350 / damping 40).
    /// The interpolating spring needs iOS 17 / macOS 14; older systems
    /// fall back to the app spring.
    private var lyricsPanelSpring: Animation {
        if #available(iOS 17, macOS 14, *) {
            return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40)
        }
        return AppAnimation.spring
    }

    private func classicCompactLayout(size: CGSize) -> some View {
        // Cover, round 2: width-driven, not height-capped. The round-1
        // formula min(width × 0.78, height × 0.42, 340) only grew the
        // 390pt cover 300 → 304.2pt — the 340 cap and the 0.78 factor
        // both bound before the width did. Now the cover takes the full
        // column (width − 32, the 16pt side padding) up to a 380 cap,
        // and the height term only guards short screens: height − 416
        // is the ~416pt the rest of the stack needs (44 header spacer +
        // title/artist + MiniLyrics strip + scrubber + transport +
        // paddings), while the old height × 0.42 stays as a floor so a
        // short screen never shrinks below today's cover.
        // 390×844 → 358 (+53.8); 402×874 → 370 (+56.4);
        // 430×932 → 380 (+44.6); SE 375×667 → 280.1 (unchanged).
        let artworkDim = min(size.width - 32, max(size.height * 0.42, size.height - 416), 380)
        #if os(iOS)
        // Full-screen lyrics: the classic page is three layers. The lyrics
        // page stays mounted behind the artwork — its text hosts are never
        // rebuilt across the transition, so the first frames don't stall.
        // While the lyrics page is up, the scrubber and transport collapse
        // (fade + slide down) so the lyrics run to the bottom edge;
        // tapping blank lyrics calls them back. Tapping the cover, the
        // mini lyrics or the lyrics button opens the lyrics page with the
        // staged motion below; the animation lives on the
        // `showLyricsOnMobile` value, so the toggles set it plainly,
        // with no `withAnimation` wrapper that would override the staging.
        // The outer spacing is 0 and the 16pt above the scrubber lives on
        // the controls block itself, so collapsing it to zero height hands
        // the whole column to the lyrics instead of leaving a gap.
        return VStack(spacing: 0) {
            ZStack {
                classicLyricsLayer()
                    .allowsHitTesting(showLyricsOnMobile)
                    .accessibilityHidden(!showLyricsOnMobile)

                classicArtworkLayer(artworkDim: artworkDim)
                    .offset(y: showLyricsOnMobile && !reduceMotion ? -300 : 0)
                    .opacity(showLyricsOnMobile ? 0 : 1)
                    .animation(
                        stagedMotion(duration: showLyricsOnMobile ? 0.24 : 0.22,
                                     delay: showLyricsOnMobile ? 0 : 0.07),
                        value: showLyricsOnMobile
                    )
                    .allowsHitTesting(!showLyricsOnMobile)
                    .accessibilityHidden(showLyricsOnMobile)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // The scrubber sits on the same 16pt column line as the cover,
            // the title and the transport — like the immersive mode. The
            // extra 24pt inset left it narrower than the cover.
            VStack(spacing: Theme.Spacing.component) {
                NowPlayingScrubber()
                controls()
            }
            .padding(.top, Theme.Spacing.component)
            .padding(.bottom, Theme.Spacing.component)
            .frame(height: lyricsControlsHidden ? 0 : nil, alignment: .bottom)
            .clipped()
            .opacity(lyricsControlsHidden ? 0 : 1)
            .offset(y: lyricsControlsHidden ? 24 : 0)
            .animation(
                stagedMotion(duration: lyricsControlsHidden ? 0.24 : 0.22,
                             delay: lyricsControlsHidden ? 0 : 0.07),
                value: lyricsControlsHidden
            )
            .allowsHitTesting(!lyricsControlsHidden)
            .accessibilityHidden(lyricsControlsHidden)
        }
        .padding(.horizontal, Theme.Spacing.component)
        #else
        return VStack(spacing: Theme.Spacing.component) {
            Spacer().frame(height: 44)
            if showLyricsOnMobile {
                lyricsColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                VStack(spacing: Theme.Spacing.component) {
                    artworkView(size: artworkDim) {
                        withAnimation(AppAnimation.spring) {
                            showLyricsOnMobile = true
                        }
                    }
                    trackMetaView(width: artworkDim)
                    MiniLyricsView {
                        withAnimation(AppAnimation.spring) {
                            showLyricsOnMobile = true
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .transition(.asymmetric(
                    insertion: .opacity,
                    removal: reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
                ))
            }
            // The scrubber sits on the same 16pt column line as the cover,
            // the title and the transport — like the immersive mode. The
            // extra 24pt inset left it narrower than the cover.
            VStack(spacing: Theme.Spacing.component) {
                NowPlayingScrubber()
                controls()
            }
            .padding(.bottom, Theme.Spacing.component)
        }
        .padding(.horizontal, Theme.Spacing.component)
        #endif
    }

    #if os(iOS)
    /// The full-screen lyrics page: a compact title row up top, the lyrics
    /// list in the middle. Pre-mounted (its rows sit at opacity 0 while
    /// closed) so the lyrics viewport is never rebuilt across the
    /// transition. The scrubber and transport collapse while this page is
    /// up, so the lyrics run to the bottom edge; tapping blank lyrics
    /// calls them back, and the title-row cover or the top lyrics button
    /// leaves the page — the user is never trapped without controls.
    private func classicLyricsLayer() -> some View {
        VStack(spacing: Theme.Spacing.component) {
            // 44pt of header clearance, plus 20pt so the title row's
            // trailing buttons clear the top-trailing lyrics toggle.
            Spacer().frame(height: 64)
            HStack(spacing: Theme.Spacing.control) {
                artworkView(size: 72, cornerRadius: Theme.Radius.large) {
                    showLyricsOnMobile = false
                }
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true }
                )
            }
            // Round 3: pulling down on this title row dismisses the
            // player through the same interactive drag path the minimal
            // layout already uses (`minimalDismissGesture` → the
            // presentation's drag action). The row's taps keep working:
            // the gesture is simultaneous, and a tap never travels the
            // gesture's 3pt minimum. The scrollable list below is
            // untouched, so reading lyrics never drags the player.
            // (Classic mode has no follow-finger offset — the
            // presentation only drives it for non-classic modes — and
            // dismisses past 110pt / a fast flick; see
            // `NowPlayingPresentationMetrics.shouldDismiss`.)
            .contentShape(Rectangle())
            .simultaneousGesture(minimalDismissGesture)
            .offset(y: showLyricsOnMobile || reduceMotion ? 0 : 40)
            .opacity(showLyricsOnMobile ? 1 : 0)
            .animation(
                stagedMotion(duration: showLyricsOnMobile ? 0.40 : 0.24,
                             delay: showLyricsOnMobile ? 0.08 : 0),
                value: showLyricsOnMobile
            )

            // Scale and opacity sit on separate containers so neither
            // animation overrides the other.
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    NowPlayingLyricsPager(isShown: showLyricsOnMobile, horizontalInset: 32) {
                        lyricsColumn
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // Blank lyrics call the hidden controls back (tap
                        // to toggle); leaving the page is the title-row
                        // cover or the top lyrics button.
                        lyricsControlsRevealed.toggle()
                    }
                }
                .scaleEffect(!showLyricsOnMobile && !reduceMotion ? 0.90 : 1)
                .animation(reduceMotion ? nil : lyricsPanelSpring, value: showLyricsOnMobile)
            }
            .opacity(showLyricsOnMobile ? 1 : 0)
            .animation(
                reduceMotion ? nil : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.18),
                value: showLyricsOnMobile
            )
        }
    }

    /// The artwork state of the classic page: cover, title and mini
    /// lyrics. Slides up and fades when the lyrics page comes in.
    /// Round 3: while the morph runs (`isPlayerMorphing`) the in-place
    /// cover is a clear placeholder of the same size — the morph
    /// overlay owns the only visible cover, so the paused 0.8 → 0.95
    /// scale step never shows as a landing zoom. The cover anchor
    /// stays on the wrapper either way, so the overlay keeps its
    /// frame; the cover tap stays inside `artworkView`, untouched.
    private func classicArtworkLayer(artworkDim: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.component) {
            Spacer().frame(height: 44)
            VStack(spacing: Theme.Spacing.component) {
                Group {
                    if isPlayerMorphing {
                        Color.clear
                    } else {
                        artworkView(size: artworkDim) {
                            showLyricsOnMobile = true
                        }
                    }
                }
                .frame(width: artworkDim, height: artworkDim)
                .anchorPreference(key: PlayerCoverAnchorKey.self, value: .bounds) { $0 }
                trackMetaView(width: artworkDim)
                MiniLyricsView {
                    showLyricsOnMobile = true
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    #endif

    #if os(iOS)
    private func immersiveCompactLayout(size: CGSize) -> some View {
        // Full-width cover: as wide as the column allows, and as tall as
        // the space between the header and the controls allows. The
        // MiniLyrics strip (80: three lines, ~79pt of content) plus its
        // spacing is reserved, so the cover can never push the transport /
        // utility row off-screen.
        let middleHeight = size.height
            - NowPlayingPresentationMetrics.immersiveHeaderTopInset
            - ImmersiveArtworkTransition.compactArtworkDimension
            - 12 // header bottom padding
            - 212 // scrubber + transport + utility row + paddings.
                  // Round 2: the controls actually grew to 222 (transport
                  // 80 + secondary row 52), but the reserve stays 212 —
                  // raising it would shrink the SE cover 245 → 235. The
                  // 10pt is absorbed by the middle region's flexible
                  // spacers (SE: cover stays 245, MiniLyrics ±5.5pt soft
                  // overflow inside the 12/16pt gaps, controls on-screen).
        // Round 2: the 340 cap bound on every tall phone. Cap 380:
        // 390×844 → 358 (+18, width-bound), 402×874 → 370 (+30),
        // 430×932 → 380 (+40); SE 375×667 stays 245 (height-bound).
        // The max(0, …) keeps a short landscape screen from proposing a
        // negative cover (pre-existing: the old formula went negative
        // there too); the header, lyrics and controls still lay out.
        let artworkDimension = max(0, min(size.width - 32, middleHeight - 80 - 12 - 16, 380))
        let showsExpandedArtwork = !showLyricsOnMobile && !showQueueOnMobile

        return VStack(spacing: 0) {
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsExpandedArtwork,
                onOpenDestination: onOpenDestination,
                onTapArtwork: collapseImmersiveArtwork,
                onOpenSoundEffects: { showSoundEffects = true }
            )
            // Round 3: while the lyrics/queue page is up, this header is
            // the top of that page — pulling down on it dismisses the
            // player through the existing interactive drag path. Gated
            // to the lyrics/queue state so a pull on the artwork page's
            // header does nothing new; the compact cover tap still
            // collapses back to the artwork.
            .simultaneousGesture(
                minimalDismissGesture,
                including: showLyricsOnMobile || showQueueOnMobile ? .all : .none
            )
            .padding(.bottom, Theme.Spacing.control)

            ZStack {
                immersiveArtworkContent(artworkDimension: artworkDimension)
                    .opacity(showsExpandedArtwork ? 1 : 0)
                    .allowsHitTesting(showsExpandedArtwork)
                    .accessibilityHidden(!showsExpandedArtwork)

                if showQueueOnMobile {
                    CompactQueueContent()
                        .transition(.opacity)
                } else {
                    NowPlayingLyricsPager(isShown: showLyricsOnMobile, horizontalInset: 32) {
                        IOSImmersiveLyricsColumn(recenterNonce: lyricsRecenterNonce)
                    }
                        // Blank lyrics call the hidden controls back (tap
                        // to toggle); row taps still seek. Leaving the
                        // page is the header cover or the lyrics toggle
                        // in the controls row.
                        .contentShape(Rectangle())
                        .onTapGesture { lyricsControlsRevealed.toggle() }
                        .opacity(showLyricsOnMobile ? 1 : 0)
                        .scaleEffect(showLyricsOnMobile || reduceMotion ? 1 : 0.9)
                        .allowsHitTesting(showLyricsOnMobile)
                        .accessibilityHidden(!showLyricsOnMobile)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // While the lyrics page is up, the controls collapse (fade +
            // slide down) so the lyrics run to the bottom edge; a blank
            // tap on the lyrics calls them back. Applied here, not inside
            // `immersiveControls` — the vinyl layout shares that block
            // and its lyrics state keeps its controls.
            immersiveControls
                .frame(height: lyricsControlsHidden ? 0 : nil, alignment: .bottom)
                .clipped()
                .opacity(lyricsControlsHidden ? 0 : 1)
                .offset(y: lyricsControlsHidden ? 24 : 0)
                .animation(
                    stagedMotion(duration: lyricsControlsHidden ? 0.24 : 0.22,
                                 delay: lyricsControlsHidden ? 0 : 0.07),
                    value: lyricsControlsHidden
                )
                .allowsHitTesting(!lyricsControlsHidden)
                .accessibilityHidden(lyricsControlsHidden)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    // Round 3: while the morph runs the in-place surface
                    // is clear — the morph overlay owns the only visible
                    // cover, so the paused 0.8 → 0.95 scale step never
                    // shows as a landing zoom. The anchor above (on the
                    // placeholder) keeps publishing either way.
                    Group {
                        if isPlayerMorphing {
                            Color.clear
                        } else {
                            immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                        }
                    }
                    .frame(width: targetFrame.width, height: targetFrame.height)
                    .position(x: targetCenterX, y: targetFrame.midY)
                    .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
    }

    private var immersiveControls: some View {
        VStack(spacing: Theme.Spacing.component) {
            NowPlayingScrubber()
            CompactTransportControls()
            CompactSecondaryControls(
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: toggleImmersiveLyrics,
                onToggleQueue: toggleImmersiveQueue
            )
        }
        .padding(.top, Theme.Spacing.component)
        .padding(.bottom, Theme.Spacing.component)
        .accessibilityIdentifier("immersiveControls")
    }

    private func immersiveArtworkContent(artworkDimension: CGFloat) -> some View {
        VStack(spacing: 12) {
            Spacer(minLength: 8)
            Color.clear
                .frame(width: artworkDimension, height: artworkDimension)
                .contentShape(Rectangle())
                .onTapGesture(perform: onTapImmersiveArtwork)
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.expanded: $0] }
                // Round 3: the morph handoff anchor — W-A's overlay
                // reads this frame. It lives on the placeholder (never
                // the floating surface), so it publishes in every state,
                // including while the surface below is clear mid-morph.
                .anchorPreference(key: PlayerCoverAnchorKey.self, value: .bounds) { $0 }
            MiniLyricsView(onOpen: showImmersiveLyrics)
                // A cap, not a fixed height: three lyric lines are ~79pt,
                // and with no lyrics the band collapses to nothing instead
                // of holding 96pt of empty space under the cover.
                .frame(maxWidth: .infinity, maxHeight: 80)
            Spacer(minLength: 0)
        }
    }

    private func immersiveArtworkSurface(isExpanded: Bool) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    // The cover crossfades on `displayedArtworkTrackID`,
                    // which only advances when the new cover has arrived
                    // (see `applyArtwork`): the old cover holds until
                    // then instead of flashing the placeholder.
                    .id(displayedArtworkTrackID)
                    .transition(.opacity)
            } else {
                Rectangle()
                    .fill(.white.opacity(0.08))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isExpanded ? Theme.Radius.detail : Theme.Radius.large,
                style: .continuous
            )
        )
        .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
        // Paused artwork rests at 95% and grows to full size on play — the
        // one paused shrink, shared with `artworkSurface`. The header
        // (collapsed) cover never shrinks.
        .scaleEffect(isExpanded && !player.isPlaying ? 0.95 : 1)
        .animation(reduceMotion ? nil : AppAnimation.spring, value: player.isPlaying)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: displayedArtworkTrackID)
        .modifier(PlayingArtworkBounce(isPlaying: player.isPlaying, enabled: isExpanded))
    }

    private func toggleImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    private func showImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = true
        }
    }

    /// Tapping the top-left cover while lyrics/queue are up returns to the
    /// expanded artwork — the Apple Music gesture requested in #50. Idempotent,
    /// so a tap while already expanded is a harmless no-op.
    private func collapseImmersiveArtwork() {
        guard showLyricsOnMobile || showQueueOnMobile else { return }
        withAnimation(ImmersiveArtworkTransition.animation) {
            showLyricsOnMobile = false
            showQueueOnMobile = false
        }
    }

    /// Tapping the expanded cover: with "点封面打开专辑" on it opens the
    /// album (as the reference artwork link does); otherwise it flips to the full
    /// lyrics page. Lyrics and MiniLyrics stay reachable from the utility
    /// row either way.
    private func onTapImmersiveArtwork() {
        if settings.openAlbumOnArtworkClick,
           let album = player.currentTrack?.album, album.id != 0, !album.name.isEmpty {
            onOpenDestination(.album(album.id))
        } else {
            showImmersiveLyrics()
        }
    }

    private func toggleImmersiveQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    private func minimalCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 32, 0)
        // Round 2: cap 378 → 398. 390/402 were already width-bound
        // (358/370, unchanged); 430×932 → 398 (+20, full column);
        // SE 375×667 stays 320.2 (height-bound, unchanged).
        let artworkDimension = min(contentWidth, size.height * 0.48, 398)

        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color.clear
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true },
                    metadataOnly: true
                )
                    .padding(.top, NowPlayingPresentationMetrics.immersiveHeaderTopInset)
                    .opacity(showLyricsOnMobile ? 1 : 0)
                    .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(height: 90)
            // Round 3: this header is the top of the minimal lyrics page
            // (the middle list's own dismiss gesture is switched off
            // while lyrics are up, so it never fights the scroll) —
            // pulling down here dismisses the player through the same
            // interactive drag path.
            .contentShape(Rectangle())
            .simultaneousGesture(minimalDismissGesture)

            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)

                artworkView(size: artworkDimension)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)
                    .accessibilityIdentifier("immersiveArtwork")
                    .accessibilityLabel("显示歌词")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleMinimalLyrics() }
                    .opacity(showLyricsOnMobile ? 0 : 1)
                    .allowsHitTesting(!showLyricsOnMobile)

                NowPlayingLyricsPager(isShown: showLyricsOnMobile, horizontalInset: 32) {
                    IOSMinimalLyricsColumn(recenterNonce: lyricsRecenterNonce) {
                        showLyricsOnMobile = false
                    }
                }
                .opacity(showLyricsOnMobile ? 1 : 0)
                .allowsHitTesting(showLyricsOnMobile)
                .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .simultaneousGesture(
                minimalDismissGesture,
                including: showLyricsOnMobile ? .none : .all
            )
            .padding(.bottom, 20)

            minimalControls
        }
        .frame(width: contentWidth)
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.bottom, Theme.Spacing.component)
        .animation(AppAnimation.quick, value: showLyricsOnMobile)
    }

    private var minimalControls: some View {
        VStack(spacing: Theme.Spacing.component) {
            ZStack {
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true }
                )
                    .opacity(showLyricsOnMobile ? 0 : 1)
                    .allowsHitTesting(!showLyricsOnMobile)
                    .accessibilityHidden(showLyricsOnMobile)
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true },
                    actionsOnly: true
                )
                    .opacity(showLyricsOnMobile ? 1 : 0)
                    .allowsHitTesting(showLyricsOnMobile)
                    .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(height: 44)
            // No extra inset: the scrubber and the transport sit on the
            // same 16pt column line as the cover, like the classic and
            // immersive modes.
            NowPlayingScrubber()
                .padding(.top, 20)
            MinimalTransportControls(
                backdrop: colors,
                showQueue: $showQueueOnMobile,
                onOpenDestination: onOpenDestination
            )
        }
        .accessibilityIdentifier("immersiveControls")
    }

    private func toggleMinimalLyrics() {
        guard showLyricsOnMobile || player.lyrics?.isEmpty == false else { return }
        showLyricsOnMobile.toggle()
    }

    private var minimalDismissGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onChanged(isDownward ? translation.height : 0)
            }
            .onEnded { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onEnded(
                    isDownward ? translation.height : 0,
                    isDownward ? value.predictedEndTranslation.height : 0
                )
            }
    }
    #endif

    // MARK: - Views

    private func artworkView(
        size: CGFloat,
        cornerRadius: CGFloat = Theme.Radius.detail,
        onTapArtwork: (() -> Void)? = nil
    ) -> some View {
        Group {
            if settings.openAlbumOnArtworkClick,
               let album = player.currentTrack?.album, album.id != 0, !album.name.isEmpty {
                Button {
                    onOpenDestination(.album(album.id))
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
    }

    private func artworkSurface(
        size: CGFloat,
        cornerRadius: CGFloat = Theme.Radius.detail
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.08))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))
                )
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    // The cover crossfades on `displayedArtworkTrackID`,
                    // which only advances when the new cover has arrived
                    // (see `applyArtwork`): the old cover holds until
                    // then instead of flashing the placeholder.
                    .id(displayedArtworkTrackID)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
        .animation(AppAnimation.quick, value: artworkImage != nil)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: displayedArtworkTrackID)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        .animation(reduceMotion ? nil : AppAnimation.spring, value: player.isPlaying)
        .modifier(PlayingArtworkBounce(isPlaying: player.isPlaying, enabled: size >= 120))
    }

    /// Title + artist, left-aligned under the cover at the cover's width —
    /// the approved player layout. `width` is the artwork width at the call
    /// site (400 when there is no artwork on screen). On iOS the like button
    /// and the "..." menu sit at the title row's trailing edge (the approved
    /// screenshot), so the transport row below keeps shuffle / prev / play /
    /// next / AirPlay / repeat; macOS keeps the like in the transport row
    /// (no "..." menu precedent there — EQ lives in Settings).
    private func trackMetaView(width: CGFloat? = nil) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                    NowPlayingQualityBadge()
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .system(size: 15),
                        color: .white.opacity(0.8),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            // The title block fades as one unit on a track change; the
            // trailing buttons stay put, so a menu open across the change
            // is not torn down with them.
            .id(player.currentTrack?.id)
            .transition(.opacity)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
            .frame(maxWidth: .infinity, alignment: .leading)

            #if os(iOS)
            if let track = player.currentTrack {
                HStack(spacing: Theme.Spacing.tight) {
                    TrackFavoriteButton(track: track)
                    TrackMoreMenu(track: track, onOpenSoundEffects: { showSoundEffects = true })
                }
            }
            #endif
        }
        .frame(width: width ?? 400, alignment: .leading)
    }

    private func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.component) {
            Spacer()

            if settings.nowPlayingMode == .vinyl {
                VinylTurntableView(
                    artworkImage: artworkImage,
                    isPlaying: player.isPlaying,
                    trackId: player.currentTrack?.id,
                    size: artworkSize,
                    onTap: {
                        player.togglePlayPause()
                    },
                    onNextTrack: {
                        player.next()
                    },
                    onPreviousTrack: {
                        player.previous()
                    }
                )
            } else {
                artworkView(size: artworkSize)
            }
            trackMetaView(width: artworkSize)

            VStack(spacing: Theme.Spacing.component) {
                NowPlayingScrubber()
                    .frame(maxWidth: 400)
                controls()
            }

            Spacer()
        }
        .padding(.trailing, hasLyricsColumn ? Theme.Spacing.group : 0)
    }

    private func controls() -> some View {
        // Equal-width slots so the row always fits the screen: fixed-size
        // buttons in a plain HStack summed wider than a phone (≈430pt with
        // the like button on macOS), overflowing the layout and shoving the
        // overlays and metadata off the right edge. `maxWidth: .infinity`
        // per control makes the row scale to any width instead.
        HStack(spacing: 0) {
            #if os(macOS)
            // The like slot stays even when the track is briefly unavailable:
            // adding or removing it re-divides the equal-width row, which made
            // every other control jump sideways during a track change.
            // macOS-only: on iOS the like lives in the title row
            // (trackMetaView), so the transport keeps shuffle / prev / play /
            // next / AirPlay / repeat.
            Group {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track.id)
                    circleButton(
                        icon: liked ? "heart.fill" : "heart",
                        size: 22, tint: liked ? Theme.accent : nil, press: .standard
                    ) {
                        Task { await account.toggleLike(trackID: track.id) }
                    }
                    .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
            }
            .frame(maxWidth: .infinity)
            #endif

            if player.isFMMode {
                circleButton(icon: "trash", size: 18, diameter: 48, press: .standard) {
                    player.fmTrash()
                }
                .accessibilityLabel("不喜欢")
                .frame(maxWidth: .infinity)
            } else {
                // All three queue orders on the one button; the cycle skips
                // AutoMix wherever it could do nothing (AutoMix off, order
                // off), so this row keeps its present width and its two-state
                // behaviour there — as it does on iOS, which has no AutoMix at
                // all. Only the three values below differ per platform.
                circleButton(
                    icon: queueOrderIcon, size: 18, diameter: 48,
                    tint: queueOrderIsActive ? Theme.accent : nil, press: .standard,
                    action: cycleQueueOrder
                )
                #if os(macOS)
                .accessibilityLabel(player.queueOrder.controlHelp)
                #else
                .accessibilityLabel("随机播放")
                .accessibilityAddTraits(player.shuffleEnabled ? .isSelected : [])
                #endif
                .frame(maxWidth: .infinity)
                circleButton(icon: "backward.fill", size: 30, diameter: 72, press: .skip) {
                    player.previous()
                }
                .accessibilityLabel("上一首")
                .frame(maxWidth: .infinity)
            }

            playPauseButton()
                .frame(maxWidth: .infinity)

            circleButton(icon: "forward.fill", size: 30, diameter: 72, press: .skip) {
                player.next()
            }
            .accessibilityLabel("下一首")
            .frame(maxWidth: .infinity)

            RoutePickerButton(diameter: 48, glyphSize: 20)
                .frame(maxWidth: .infinity)

            if player.isFMMode {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 44, height: 44)
                    .frame(maxWidth: .infinity)
            } else {
                circleButton(
                    icon: player.repeatMode == .one ? "repeat.1" : "repeat",
                    size: 18, diameter: 48,
                    tint: player.repeatMode != .off ? Theme.accent : nil, press: .standard
                ) {
                    player.cycleRepeatMode()
                }
                .accessibilityLabel("循环播放")
                .accessibilityValue(repeatModeAccessibilityValue)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityIdentifier("nowPlayingTransport")
    }

    /// The one transport's play/pause: a bare white triangle, no circle,
    /// matching `CompactTransportControls` (44pt glyph, 80pt target).
    /// Round 3: the glyph morphs play↔pause on iOS 17+ (opacity
    /// crossfade below), and the press is the transport style.
    private func playPauseButton(diameter: CGFloat = 80, glyphSize: CGFloat = 44) -> some View {
        Button {
            player.togglePlayPause()
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: glyphSize, weight: .bold))
                .foregroundStyle(.white)
                .modifier(PlayPauseSymbolEffect())
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(TransportPressButtonStyle())
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
    }

    // MARK: - Queue-order control

    /// The queue-order button's three platform-dependent values. macOS cycles
    /// `listed → shuffled → autoMix`; iOS has no AutoMix and toggles shuffle.

    private var queueOrderIcon: String {
        #if os(macOS)
        player.queueOrder.symbolName
        #else
        "shuffle"
        #endif
    }

    /// Spoken state of the repeat button, which cycles three modes.
    private var repeatModeAccessibilityValue: Text {
        switch player.repeatMode {
        case .off: return Text("不循环")
        case .all: return Text("列表循环")
        case .one: return Text("单曲循环")
        }
    }

    private var queueOrderIsActive: Bool {
        #if os(macOS)
        player.queueOrder != .listed
        #else
        player.shuffleEnabled
        #endif
    }

    private func cycleQueueOrder() {
        #if os(macOS)
        player.cycleQueueOrder()
        #else
        player.toggleShuffle()
        #endif
    }

    /// Round 3: `press` picks the transport press treatment. It
    /// defaults to `.legacy` (the old `.pressable`, untouched) so the
    /// landscape utility row and every other caller keep their exact
    /// behaviour; the classic transport row below passes `.standard`
    /// for its slots and `.skip` for prev/next.
    private func circleButton(icon: String, size: CGFloat, diameter: CGFloat = 44,
                              tint: Color? = nil, press: TransportPress = .legacy,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint ?? .white.opacity(0.8))
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(TransportPressButtonStyle(variant: press))
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        lyricsScroll(horizontalPadding: Theme.Spacing.group)
    }

    // MARK: - Regular right column

    /// The song's comments sit beside its lyrics, one switch away, so a song
    /// without lyrics still has a right column when it has comments.
    private var hasRegularRightColumn: Bool {
        hasLyricsColumn || commentsTrack != nil
    }

    private var commentsTrack: Track? {
        guard let track = player.currentTrack,
              SongCommentsMenuButton.isAvailable(for: track) else { return nil }
        return track
    }

    private var regularRightColumn: some View {
        ZStack(alignment: .top) {
            Group {
                if regularColumnPage == .comments, let track = commentsTrack {
                    RegularCommentsPanel(track: track)
                        .id(track.id)
                        .padding(.top, 52)
                        .transition(.opacity)
                } else if hasLyricsColumn {
                    lyricsColumn
                        .transition(.opacity)
                } else {
                    // No lyrics matched this song: show nothing.
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if commentsTrack != nil {
                RegularColumnSwitch(selection: $regularColumnPage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.group)
            }
        }
        .animation(AppAnimation.quick, value: regularColumnPage)
    }

    /// The scrolling lyric list shared by the regular page and the
    /// landscape immersive page. One inset rule everywhere: half the
    /// viewport above and below the lines, so the active line can sit
    /// mid-viewport at any window size.
    @ViewBuilder
    private func lyricsScroll(
        horizontalPadding: CGFloat,
        karaoke: Bool = false
    ) -> some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                GeometryReader { geo in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: karaoke ? .center : .leading,
                                   spacing: karaoke ? 26 : 32) {
                            Color.clear.frame(height: geo.size.height / 2)
                            ForEach(lyrics.lines) { line in
                                Group {
                                    if karaoke {
                                        landscapeKaraokeLine(line, isActive: line.id == activeIndex,
                                                             distance: activeIndex.map { line.id - $0 })
                                    } else {
                                        bigLyricLine(line, isActive: line.id == activeIndex,
                                                     distance: activeIndex.map { line.id - $0 })
                                    }
                                }
                                .id(line.id)
                            }
                            Color.clear.frame(height: geo.size.height / 2)
                        }
                        .padding(.horizontal, horizontalPadding)
                    }
                    // Round 3: the fade is 28pt at the top / 56pt at the
                    // bottom, computed from the viewport height — the old
                    // 12%/15% mask drifted with the screen (~60/75pt on a
                    // tall phone).
                    .mask(lyricFadeMask(height: geo.size.height))
                }
                // Inside the per-track identity so a mid-flick track change
                // tears the tracking down with the list and clears the flag.
                // Round 3: the 3s hold hands back here — when it runs out
                // the list springs back to the sung line, like the
                // immersive/minimal columns (the timer itself lives in
                // `LyricsScrollTracking`, untouched).
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                    guard let activeIndex else { return }
                    scrollLyricsTo(proxy, activeIndex, reduceMotion: reduceMotion)
                }
                // A new track gets a fresh list: reusing the old scroll view
                // crossfaded the outgoing and incoming lines on top of each
                // other for one frame while `lyrics` reloaded.
                .id(player.currentTrack?.id)
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    // Already following this line: restarting the scroll
                    // would yank a scroll already under way back to its
                    // start. A jump of more than one line is a seek or a
                    // line tap, not the next line — snap straight there
                    // instead of animating across the gap.
                    guard index != followedIndex else { return }
                    let jump = followedIndex.map { abs(index - $0) > 1 } ?? true
                    followedIndex = index
                    if jump {
                        proxy.scrollTo(index, anchor: .center)
                    } else {
                        scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
                    }
                }
                .onAppear {
                    // The cursor only fires on a line change, which can be many
                    // seconds away — on re-entering the page, adopt where the
                    // song already is instead of waiting for the next line.
                    adoptCursor(proxy: proxy)
                }
                #if os(iOS)
                .onChange(of: lyricsRecenterNonce) { nonce in
                    // The regular right column (macOS, iPad) shares this
                    // list and has no lyrics page to open, so this
                    // trigger is iOS-only.
                    guard nonce != 0 else { return }
                    recenterToCursor(proxy: proxy)
                }
                #endif
                .onChange(of: player.currentTrack?.id) { _ in
                    activeIndex = nil
                    followedIndex = nil
                    isUserScrolling = false
                    lyricsRecenterTask?.cancel()
                }
            }
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: Theme.Spacing.small) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
                Text("纯音乐，请欣赏")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics == nil {
            VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                SkeletonView().frame(height: 30)
                SkeletonView().frame(width: 260, height: 30)
                SkeletonView().frame(width: 180, height: 30)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
        } else {
            // No lyrics matched this song: show nothing.
            EmptyView()
        }
    }

    private func bigLyricLine(_ line: LyricLine, isActive: Bool, distance: Int?) -> some View {
        DistanceLyricRow(
            line: line, isActive: isActive, distance: distance, isBrowsing: isUserScrolling,
            mainActiveSize: 28, mainInactiveSize: 22,
            mainActiveWeight: .semibold, mainInactiveWeight: .regular,
            subActiveSize: 17, subInactiveSize: 15,
            translationActiveSize: 17, translationInactiveSize: 15,
            rowSpacing: Theme.Spacing.tight, centered: false
        ) {
            player.seek(to: line.time)
        }
        .equatable()
    }

    /// Centre-aligned karaoke line for the landscape page. The active line is
    /// large and carries the verbatim wipe like a KTV subtitle; the neighbours
    /// stay smaller and dimmer so the eye follows the sung line.
    /// The sung line never blurs, so the verbatim wipe stays cheap: only
    /// the resting rows carry the distance blur.
    private func landscapeKaraokeLine(_ line: LyricLine, isActive: Bool, distance: Int?) -> some View {
        DistanceLyricRow(
            line: line, isActive: isActive, distance: distance, isBrowsing: isUserScrolling,
            // All-pages font pass: the active line follows the settled
            // lyric main size, 28 semibold (inactive 22 regular).
            mainActiveSize: 28, mainInactiveSize: 22,
            mainActiveWeight: .semibold, mainInactiveWeight: .regular,
            subActiveSize: 17, subInactiveSize: 15,
            translationActiveSize: 17, translationInactiveSize: 15,
            rowSpacing: Theme.Spacing.small, centered: true
        ) {
            player.seek(to: line.time)
        }
        .equatable()
    }
}

// MARK: - Distance-graded lyric rows

/// Blur gate for the lyric lists: every blurred row is its own offscreen
/// pass, and re-rendering them each frame through a transition stutters the
/// motion even with an idle main thread. Rows render sharp while the player
/// is zooming in or out, while the full-screen lyrics page is staging in or
/// out, or while the window is hidden; the blur eases back once the motion
/// settles (~0.7s, the zoom presentation's length).
@MainActor
final class LyricBlurGate: ObservableObject {
    static let shared = LyricBlurGate()
    @Published private(set) var suppressed = false

    private var transitioning = false
    private var windowActive = true
    private var settle: Task<Void, Never>?

    /// Call when a transition starts: player open/close, full-screen
    /// lyrics in/out. Blur stays off until the motion settles.
    func beginTransition() {
        transitioning = true
        refresh()
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, let self else { return }
            self.transitioning = false
            self.refresh()
        }
    }

    /// Call when the window's visibility changes.
    func setWindowActive(_ active: Bool) {
        windowActive = active
        refresh()
    }

    private func refresh() {
        let next = transitioning || !windowActive
        if next != suppressed { suppressed = next }
    }
}

/// The distance-graded lyric treatment, shared by every lyrics list: blur
/// and opacity are graded by the row's distance from the sung line, so far
/// lines dissolve instead of cutting off. Pure functions, so the desktop
/// panel can use the same curve with its own colours.
enum LyricRowTreatment {
    /// Blur reaches its limit three rows from the active line; opacity
    /// reaches its limit six rows out.
    static let maxDistance = 6

    static func clampedDistance(_ distance: Int?) -> Int? {
        distance.map { min(max($0, -maxDistance), maxDistance) }
    }

    /// `min(2.4, min(|distance|, 3) * 0.8)`: the sung line is sharp, three
    /// rows out the blur caps at 2.4 (round 3: down from 3.5). Zero while
    /// browsing, under Reduce Motion or increased contrast, while the gate
    /// is suppressing, or while no line is active (e.g. across a track
    /// change). The opacity curve below is unchanged.
    static func blur(
        distance: Int?, isBrowsing: Bool, reduceMotion: Bool,
        increasedContrast: Bool, gateSuppressed: Bool
    ) -> CGFloat {
        guard let distance, distance != 0, !isBrowsing, !reduceMotion,
              !increasedContrast, !gateSuppressed else { return 0 }
        return min(2.4, CGFloat(min(abs(distance), 3)) * 0.8)
    }

    /// The sung line is 1; already-sung lines sit at 0.30; upcoming lines
    /// fade from 0.58 by 0.055 a row, floored at 0.30; browsing (or
    /// increased contrast) holds every line at 0.72. No active line yet —
    /// e.g. across a track change — reads as browsing.
    static func opacity(
        distance: Int?, isActive: Bool, isBrowsing: Bool, increasedContrast: Bool
    ) -> Double {
        if isActive { return 1 }
        if isBrowsing || increasedContrast { return 0.72 }
        guard let distance else { return 0.72 }
        return distance < 0 ? 0.30 : max(0.30, 0.58 - Double(abs(distance)) * 0.055)
    }

    /// Non-active rows rest at 0.98; the sung line (and every row while
    /// browsing) stays full size.
    static func scale(isActive: Bool, isBrowsing: Bool) -> CGFloat {
        (isActive || isBrowsing) ? 1 : 0.98
    }
}

/// One lyric row for every player lyrics list, with the distance-graded
/// treatment above. Equatable, so a line change re-renders only the rows
/// whose own visual inputs changed — never the whole column. The seek
/// closure is deliberately left out of the equality check.
private struct DistanceLyricRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    /// Signed rows from the active line (negative = already sung); nil
    /// while no line is active, e.g. across a track change.
    let distance: Int?
    let isBrowsing: Bool
    let mainActiveSize: CGFloat
    let mainInactiveSize: CGFloat
    let mainActiveWeight: Font.Weight
    let mainInactiveWeight: Font.Weight
    let subActiveSize: CGFloat
    let subInactiveSize: CGFloat
    let translationActiveSize: CGFloat
    let translationInactiveSize: CGFloat
    let rowSpacing: CGFloat
    let centered: Bool
    /// Inner padding of the row itself (the minimal mode's 12pt/4pt).
    var horizontalPadding: CGFloat = 0
    var verticalPadding: CGFloat = 0
    let seek: () -> Void

    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var blurGate = LyricBlurGate.shared

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.isActive == rhs.isActive
            && lhs.visualDistance == rhs.visualDistance && lhs.isBrowsing == rhs.isBrowsing
            && lhs.mainActiveSize == rhs.mainActiveSize && lhs.mainInactiveSize == rhs.mainInactiveSize
            && lhs.mainActiveWeight == rhs.mainActiveWeight && lhs.mainInactiveWeight == rhs.mainInactiveWeight
            && lhs.subActiveSize == rhs.subActiveSize && lhs.subInactiveSize == rhs.subInactiveSize
            && lhs.translationActiveSize == rhs.translationActiveSize
            && lhs.translationInactiveSize == rhs.translationInactiveSize
            && lhs.rowSpacing == rhs.rowSpacing && lhs.centered == rhs.centered
            && lhs.horizontalPadding == rhs.horizontalPadding
            && lhs.verticalPadding == rhs.verticalPadding
    }

    private nonisolated var visualDistance: Int? {
        LyricRowTreatment.clampedDistance(distance)
    }

    private var rowBlur: CGFloat {
        LyricRowTreatment.blur(
            distance: visualDistance, isBrowsing: isBrowsing, reduceMotion: reduceMotion,
            increasedContrast: contrast == .increased, gateSuppressed: blurGate.suppressed
        )
    }

    private var rowOpacity: Double {
        LyricRowTreatment.opacity(
            distance: visualDistance, isActive: isActive, isBrowsing: isBrowsing,
            increasedContrast: contrast == .increased
        )
    }

    /// The opacity spring. The interpolating spring needs iOS 17 / macOS 14;
    /// older systems fall back to the app spring.
    private var opacitySpring: Animation {
        if #available(iOS 17, macOS 14, *) {
            return .interpolatingSpring(mass: 1, stiffness: 100, damping: 18)
        }
        return AppAnimation.spring
    }

    var body: some View {
        Button(action: seek) {
            VStack(alignment: centered ? .center : .leading, spacing: rowSpacing) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: isActive ? subActiveSize : subInactiveSize, weight: .medium))
                        .foregroundStyle(.white.opacity(isActive ? 0.75 : 0.45))
                }
                LyricMainText(
                    line: line, isActive: isActive,
                    size: isActive ? mainActiveSize : mainInactiveSize,
                    weight: isActive ? mainActiveWeight : mainInactiveWeight,
                    verbatim: settings.verbatimLyrics,
                    // The row opacity below is the only dimming: the main
                    // text renders at full strength and the curve dims it.
                    inactiveOpacity: 1,
                    alignment: centered ? .center : .left
                )
                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: isActive ? translationActiveSize : translationInactiveSize, weight: .medium))
                        .foregroundStyle(.white.opacity(isActive ? 0.75 : 0.45))
                }
            }
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            .contentShape(Rectangle())
            .opacity(rowOpacity)
            .scaleEffect(LyricRowTreatment.scale(isActive: isActive, isBrowsing: isBrowsing),
                         anchor: centered ? .center : .leading)
            // A transparent shadow still costs an offscreen pass per visible
            // row, so the glow is only on the sung line.
            .shadow(color: .white.opacity(isActive ? 0.14 : 0), radius: isActive ? 12 : 0)
            .animation(reduceMotion ? nil : opacitySpring, value: rowOpacity)
            .blur(radius: rowBlur)
            // Drop blur instantly when a transition starts; ease it back
            // afterwards.
            .animation(reduceMotion || blurGate.suppressed ? nil : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.12), value: rowBlur)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: isBrowsing)
    }
}

// MARK: - Shared title-row pieces

/// The served-quality badge for the full player: the tier the probe actually
/// measured on the served stream, never the tier that was asked for. Same
/// mapping as the mini player's bar (`AudioQuality(rawValue:)?.badge`):
/// 标准 / 较高 / 极高 / 无损 / 高解析. An unblock stream with no measured tier
/// shows "音源"; anything else shows nothing. A low tier is never labelled
/// Master — there is no Master tier to label it with: `AudioQuality` tops
/// out at `hires`, and an unknown level string simply shows nothing (or
/// "音源" for an unblock stream).
private struct NowPlayingQualityBadge: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        if let level = player.servedQuality, let quality = AudioQuality(rawValue: level) {
            QualityTag(text: quality.badge)
        } else if player.unblockSource != nil {
            QualityTag(text: String(localized: "音源"))
        }
    }
}

/// The title row's heart, shared by the immersive header and the
/// classic/regular title row so the two never drift apart: 20pt medium
/// glyph, accent when liked, 44pt target.
private struct TrackFavoriteButton: View {
    let track: Track

    @EnvironmentObject private var account: AccountStore

    var body: some View {
        let liked = account.isLiked(track.id)
        return Button {
            Task { await account.toggleLike(trackID: track.id) }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(liked ? Theme.accent : .white.opacity(0.88))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(liked ? "取消收藏" : "收藏")
        .accessibilityIdentifier("immersiveFavoriteButton")
    }
}

/// The "..." menu shared by the immersive header and the classic/regular
/// title row: downloads, blacklist, comments, play-next, add-to-playlist,
/// sleep timer, sound effects, copy link. One menu, one behaviour — the
/// entries are exactly the ones the header had.
private struct TrackMoreMenu: View {
    let track: Track
    let onOpenSoundEffects: () -> Void

    @EnvironmentObject private var player: PlayerService
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?

    var body: some View {
        Menu {
            TrackDownloadActions(track: track, showsIcons: true)
            TrackBlacklistMenu(track: track, showsIcons: true)
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrack = track
            }
            Divider()
            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Divider()

            #if os(iOS)
            SleepTimerMenu(player: player)

            Divider()
            #endif

            Button {
                onOpenSoundEffects()
            } label: {
                Label("音效", systemImage: "waveform")
            }

            Divider()

            // The copied link is a NetEase song page: platform
            // tracks carry stable negative ids, for which that
            // URL is a dead link, so the entry only appears for
            // NetEase ids.
            if track.id > 0 {
                Button {
                    Platform.copyToPasteboard(
                        string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                    )
                    ToastCenter.shared.show(String(localized: "链接已复制"))
                } label: {
                    Label("复制链接", systemImage: "link")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .sheet(isPresented: $showAddToPlaylist) {
            AddToPlaylistSheet(track: track)
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }
}


/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45
    var alignment: NSTextAlignment = .left

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared

    /// Whether this line carries per-word timings: it is the line the
    /// karaoke overlay draws while it is sung, so its resting form must
    /// already be laid out — and lit — the same way.
    private var wordTimed: Bool {
        verbatim && !(line.words?.isEmpty ?? true)
    }

    var body: some View {
        if isActive, verbatim, let words = line.words, !words.isEmpty {
            // The sung line wipes on the native host (display link,
            // per-word): the SwiftUI TextRenderer karaoke was cut —
            // its API surface (TextProxy, customAttribute,
            // flattenedRuns) kept failing the build against the real
            // SDK, three rounds running. The wipe still runs; it just
            // lights word by word instead of character by character.
            KaraokeLyricLine(
                line: line,
                words: words,
                size: size,
                weight: weight,
                alignment: alignment,
                playing: player.isPlaying && windowVisibility.isVisible
            )
        } else {
            LyricText(
                line: line, size: size, weight: weight,
                // A word-timed line keeps one resting brightness whether or
                // not it is active: the karaoke wipe lights its letters
                // from the same dim floor (0.28 in `alphas(for:at:)`), so
                // the row must not jump brighter the moment it activates.
                // Only a line that never wipes goes fully bright when active.
                color: .white.opacity(isActive && !wordTimed ? 1 : (wordTimed ? min(inactiveOpacity, 0.28) : inactiveOpacity)),
                alignment: alignment,
                coreTextLayout: wordTimed
            )
        }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim. A word's time is shared by
    /// its letters; punctuation and spaces take none and light up with the
    /// character before them (or the first one, when they open the line).
    /// `unsung` is the dim floor: 0.28 for the native host, 0.34 for the
    /// SwiftUI renderer (round 3).
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval, unsung: Double = 0.28) -> [Double] {
        var out: [Double] = []
        for word in words {
            let chars = Array(word.text)
            guard !chars.isEmpty else { continue }
            let letters = chars.indices.filter { chars[$0].isLetter || chars[$0].isNumber }
            let slots = letters.isEmpty ? Array(chars.indices) : letters
            // A token the service timed at nothing still ramps, over 50 ms.
            let per = max(word.duration, 0.05) / Double(slots.count)
            var lit: [Int: Double] = [:]
            for (slot, index) in slots.enumerated() {
                let frac = min(max((time - (word.start + per * Double(slot))) / per, 0), 1)
                lit[index] = unsung + (1 - unsung) * frac
            }
            let opening = lit[slots[0]] ?? unsung
            for index in chars.indices {
                out.append(lit[index] ?? out.last ?? opening)
            }
        }
        // The words' text joined is the line's text; should they ever differ,
        // keep one opacity per character of the line.
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return out }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(out.dropFirst(leading).prefix(line.text.count))
    }
}

#if os(iOS)
private struct IOSImmersiveLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Full-screen lyrics openings, counted by the parent. The column is
    /// pre-mounted behind the artwork, so its `onAppear` runs at
    /// player-open, not lyrics-open; this is the re-centre signal.
    let recenterNonce: Int

    @State private var activeIndex: Int?
    /// The line the list has already scrolled to; see `NowPlayingView`.
    @State private var followedIndex: Int?
    @State private var isUserScrolling = false
    /// The delayed second re-centre attempt after a lyrics opening;
    /// cancelled when a newer opening (or a track change) supersedes it.
    @State private var recenterTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                ScrollViewReader { proxy in
                    // Same inset rule as every other lyrics list: half the
                    // viewport above and below the lines.
                    GeometryReader { geo in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 32) {
                                Color.clear.frame(height: geo.size.height / 2)
                                ForEach(lyrics.lines) { line in
                                    lyricLine(
                                        line,
                                        isActive: line.id == activeIndex,
                                        distance: activeIndex.map { line.id - $0 }
                                    )
                                    .id(line.id)
                                }
                                Color.clear.frame(height: geo.size.height / 2)
                            }
                            // 24pt, like the classic list: with the pager's
                            // 32pt inset the lyric text lands on the same
                            // 56pt line in every compact mode.
                            .padding(.horizontal, Theme.Spacing.group)
                        }
                        // Round 3: 28pt top / 56pt bottom fade, computed
                        // from the viewport height (was a 12%/15% mask).
                        .mask(lyricFadeMask(height: geo.size.height))
                    }
                    .accessibilityIdentifier("syncedLyricsScroll")
                    .onChange(of: lyricsCursor.activeIndex) { index in
                        guard index != activeIndex else { return }
                        activeIndex = index
                        guard !isUserScrolling, let index else { return }
                        // Already following this line: restarting the scroll
                        // would yank a scroll already under way back to its
                        // start. A jump of more than one line is a seek or a
                        // line tap — snap straight there instead of animating
                        // across the gap.
                        guard index != followedIndex else { return }
                        let jump = followedIndex.map { abs(index - $0) > 1 } ?? true
                        followedIndex = index
                        if jump {
                            proxy.scrollTo(index, anchor: .center)
                        } else {
                            scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
                        }
                    }
                    .onAppear {
                        adoptCursor(proxy: proxy)
                    }
                    .onChange(of: recenterNonce) { nonce in
                        guard nonce != 0 else { return }
                        recenterToCursor(proxy: proxy)
                    }
                    .onChange(of: player.currentTrack?.id) { _ in
                        activeIndex = nil
                        followedIndex = nil
                        recenterTask?.cancel()
                    }
                    .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                        guard let activeIndex else { return }
                        scrollLyricsTo(proxy, activeIndex, reduceMotion: reduceMotion)
                    }
                }
            } else if player.lyrics?.isInstrumental == true {
                VStack(spacing: Theme.Spacing.small) {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.white.opacity(0.6))
                    Text("纯音乐，请欣赏")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.lyrics == nil {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    SkeletonView().frame(height: 30)
                    SkeletonView().frame(width: 260, height: 30)
                    SkeletonView().frame(width: 180, height: 30)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.group)
            } else {
                // No lyrics matched this song: show nothing.
                EmptyView()
            }
        }
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        followedIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
        }
    }

    /// Re-centre on the sung line when the full-screen lyrics page opens.
    /// The first attempt runs at once (the list is already laid out — it
    /// was pre-mounted behind the artwork); the second lands ~0.5 s
    /// later, after the staged open motion settles, in case the first
    /// fired before layout settled. Both stand down while the user is
    /// scrolling by hand, so the 3 s hold keeps working untouched.
    private func recenterToCursor(proxy: ScrollViewProxy) {
        guard !isUserScrolling else { return }
        adoptCursor(proxy: proxy)
        recenterTask?.cancel()
        recenterTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            guard !isUserScrolling else { return }
            adoptCursor(proxy: proxy)
        }
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool, distance: Int?) -> some View {
        DistanceLyricRow(
            line: line, isActive: isActive, distance: distance, isBrowsing: isUserScrolling,
            mainActiveSize: 28, mainInactiveSize: 22,
            mainActiveWeight: .semibold, mainInactiveWeight: .regular,
            subActiveSize: 17, subInactiveSize: 15,
            translationActiveSize: 17, translationInactiveSize: 15,
            rowSpacing: Theme.Spacing.tight, centered: false
        ) {
            player.seek(to: line.time)
        }
        .equatable()
    }
}

// MARK: - Round 3 helpers (transport press, follow-scroll, lyric fade)

/// Which press treatment a transport-row button gets. `.legacy`
/// reproduces the old `.pressable` exactly (scale 0.90 / opacity 0.70,
/// quick) for the buttons this leg does not own; `.standard` /
/// `.skip` are the round-3 transport values.
private enum TransportPress {
    case legacy
    case standard
    case skip
}

/// Round-3 press feedback for the three transport rows (classic,
/// compact, minimal): press shrinks to 0.92 and fades to 0.62; the
/// press-in spring answers in 0.23s, the release spring in 0.22s with
/// a bouncy damping so the button springs back on tap. Prev/next
/// (`.skip`) shrink further to 0.84 and bloom a white ring around the
/// glyph while pressed.
private struct TransportPressButtonStyle: ButtonStyle {
    var variant: TransportPress = .standard

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed
        let scale: CGFloat = {
            switch variant {
            case .legacy: return isPressed ? 0.90 : 1
            case .standard: return isPressed ? 0.92 : 1
            case .skip: return isPressed ? 0.84 : 1
            }
        }()
        let opacity: Double = {
            switch variant {
            case .legacy: return isPressed ? 0.7 : 1
            case .standard, .skip: return isPressed ? 0.62 : 1
            }
        }()
        configuration.label
            .scaleEffect(scale)
            .opacity(opacity)
            .overlay {
                if variant == .skip {
                    Circle()
                        .stroke(.white.opacity(isPressed ? 0.55 : 0), lineWidth: 1.5)
                        .frame(width: 56, height: 56)
                        .scaleEffect(isPressed ? 1.18 : 0.9)
                }
            }
            .animation(pressAnimation(isPressed: isPressed), value: isPressed)
    }

    private func pressAnimation(isPressed: Bool) -> Animation {
        if variant == .legacy { return AppAnimation.quick }
        if isPressed {
            return .spring(response: 0.23, dampingFraction: 1)
        }
        return .spring(response: 0.22, dampingFraction: 0.55)
    }
}

/// Play/pause morph: on iOS 17+ the glyph deforms from play to pause
/// (and back) instead of crossfading; below iOS 17 / macOS 14 the
/// existing opacity crossfade stays. `symbolEffect` has no earlier
/// deployment, so the gate is load-bearing — do not drop it.
private struct PlayPauseSymbolEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17, macOS 14, *) {
            content.contentTransition(.symbolEffect(.replace))
        } else {
            content.contentTransition(.opacity)
        }
    }
}

/// End-of-track haptic for the scrubber: one light impact when a drag
/// reaches either end. `sensoryFeedback` is iOS 17+ / macOS 14+; older
/// systems keep the overshoot spring-back with no haptic.
private struct ScrubEndFeedback: ViewModifier {
    let trigger: Int

    func body(content: Content) -> some View {
        if #available(iOS 17, macOS 14, *) {
            content.sensoryFeedback(.impact(weight: .light), trigger: trigger)
        } else {
            content
        }
    }
}

/// Follow-scroll for every lyrics list: animated under the app spring,
/// an instant jump when Reduce Motion is on. One helper so the three
/// columns (classic, immersive, minimal) cannot drift apart.
private func scrollLyricsTo(_ proxy: ScrollViewProxy, _ index: Int, reduceMotion: Bool) {
    if reduceMotion {
        proxy.scrollTo(index, anchor: .center)
    } else {
        withAnimation(AppAnimation.spring) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

/// Top 28pt / bottom 56pt fade for a lyrics list of the given height.
/// The stops are computed from the height, so the fade stays 28/56pt
/// on every screen instead of drifting with the viewport (the old
/// 12%/15% mask was ~60/75pt on a tall phone).
private func lyricFadeMask(height: CGFloat) -> LinearGradient {
    let top = min(28 / max(height, 1), 0.45)
    let bottom = max(1 - 56 / max(height, 1), 0.55)
    return LinearGradient(
        stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: top),
            .init(color: .black, location: bottom),
            .init(color: .clear, location: 1),
        ],
        startPoint: .top, endPoint: .bottom
    )
}

// MARK: - Compact now-playing sections

private enum ImmersiveArtworkTransition {
    /// The one cover↔lyrics motion: the shared spring.
    static let animation = AppAnimation.spring
    static let compactArtworkDimension: CGFloat = 72
    static let compactHeaderSpacing: CGFloat = 12
    static let expandedMetadataOffset = -(
        compactArtworkDimension + compactHeaderSpacing
    )
}

private enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

private struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct CompactTrackHeader: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let showsExpandedArtwork: Bool
    let onOpenDestination: (Destination) -> Void
    /// Tap handler for the compact cover (used to collapse lyrics back to
    /// artwork). The real image floats above this placeholder with hit-testing
    /// disabled, so taps land here.
    var onTapArtwork: (() -> Void)? = nil
    /// Opens the sound-effects sheet (equalizer). The button used to sit in
    /// the player chrome; the reference design keeps it in the "..." menu instead.
    let onOpenSoundEffects: () -> Void

    var body: some View {
        HStack(spacing: ImmersiveArtworkTransition.compactHeaderSpacing) {
            Color.clear
                .frame(
                    width: ImmersiveArtworkTransition.compactArtworkDimension,
                    height: ImmersiveArtworkTransition.compactArtworkDimension
                )
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.compact: $0] }
                .contentShape(Rectangle())
                .onTapGesture { onTapArtwork?() }

            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                    NowPlayingQualityBadge()
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .system(size: 15),
                        color: .white.opacity(0.8),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(
                x: showsExpandedArtwork
                    ? ImmersiveArtworkTransition.expandedMetadataOffset
                    : 0
            )
            // The title block fades as one unit on a track change, like the
            // classic title row; the trailing buttons stay put.
            .id(player.currentTrack?.id)
            .transition(.opacity)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("immersiveTrackMetadata")

            if let track = player.currentTrack {
                HStack(spacing: 0) {
                    TrackFavoriteButton(track: track)

                    TrackMoreMenu(track: track, onOpenSoundEffects: onOpenSoundEffects)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct CompactTransportControls: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        // Round 3: each button carries its own press style (prev/next
        // bloom a white ring, play/pause morphs on iOS 17+) instead of
        // the shared `.pressable` — this row is also the vinyl and
        // minimal transport, so the treatment rides along there.
        HStack(spacing: 0) {
            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 72)
            }
            .buttonStyle(TransportPressButtonStyle(variant: .skip))
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44, weight: .bold))
                    .modifier(PlayPauseSymbolEffect())
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
            .buttonStyle(TransportPressButtonStyle())
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 72)
            }
            .buttonStyle(TransportPressButtonStyle(variant: .skip))
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
    }
}

#if os(iOS)
private struct CompactSecondaryControls: View {
    let showsLyrics: Bool
    let showsQueue: Bool
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void

    var body: some View {
        // Exactly three icons: lyrics, AirPlay, queue. EQ lives in the
        // "..." menu, not in this row.
        HStack(spacing: 0) {
            secondaryButton(
                icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                label: showsLyrics ? "显示封面" : "显示歌词",
                isActive: showsLyrics && !showsQueue
            ) { onToggleLyrics() }

            RoutePickerButton(diameter: 48, glyphSize: 20, background: .clear)
                .frame(maxWidth: .infinity)

            secondaryButton(
                icon: "list.bullet",
                label: showsQueue ? "关闭播放队列" : "显示播放队列",
                isActive: showsQueue
            ) { onToggleQueue() }
        }
    }

    private func secondaryButton(
        icon: String,
        label: LocalizedStringKey,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.8))
                .frame(width: 52, height: 52)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
        }
    }
}
#endif

private struct CompactQueueContent: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(spacing: Theme.Spacing.small) {
                modeButton(
                    icon: "arrow.right",
                    label: "顺序播放",
                    isActive: !player.shuffleEnabled && player.repeatMode == .off,
                    action: enableSequentialPlayback
                )
                modeButton(
                    icon: "shuffle",
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: player.toggleShuffle
                )
                modeButton(
                    icon: "repeat",
                    label: "列表循环",
                    isActive: player.repeatMode == .all
                ) {
                    player.repeatMode = player.repeatMode == .all ? .off : .all
                }
                modeButton(
                    icon: "repeat.1",
                    label: "单曲循环",
                    isActive: player.repeatMode == .one
                ) {
                    player.repeatMode = player.repeatMode == .one ? .off : .one
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text("继续播放")
                    .font(Theme.Typography.sectionTitle)
                    .foregroundStyle(.white)
                Spacer()
                Text("\(player.upcomingTracks.count) 首")
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }

            if player.upcomingTracks.isEmpty {
                VStack(spacing: Theme.Spacing.small) {
                    PlaybackHandoffList()
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                }
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: Theme.Spacing.micro) {
                        PlaybackHandoffList()
                            .padding(.bottom, Theme.Spacing.tight)
                        ForEach(
                            Array(player.upcomingTracks.prefix(100).enumerated()),
                            id: \.offset
                        ) { index, track in
                            CompactQueueRow(track: track, upcomingIndex: index)
                        }
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.85),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
        .padding(.top, Theme.Spacing.small)
    }

    private func modeButton(
        icon: String,
        label: LocalizedStringKey,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isActive ? Color.black.opacity(0.8) : .white.opacity(0.8))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.66)) : AnyShapeStyle(.white.opacity(0.1)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func enableSequentialPlayback() {
        if player.shuffleEnabled {
            player.toggleShuffle()
        }
        player.repeatMode = .off
    }
}

private struct CompactQueueRow: View {
    let track: Track
    let upcomingIndex: Int

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            player.jumpToUpcoming(at: upcomingIndex, matching: track.id)
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))

                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(track.name)
                        .font(Theme.Typography.trackTitle)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    if !track.artistNames.isEmpty {
                        Text(track.artistNames)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: Theme.Spacing.tight)

                Text(Formatters.duration(track.duration))
                    .font(Theme.Typography.badge.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.vertical, Theme.Spacing.tight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(track.artistNames.isEmpty ? track.name : "\(track.name)，\(track.artistNames)")
    }
}



private struct IOSMinimalLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    // The cursor ticks every 0.2 s with a 0.2 s lead; the published clock
    // only moves ~0.5 s at a time, so deriving the line from the clock
    // lagged the sung line by up to half a second.
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Full-screen lyrics openings, counted by the parent. The column is
    /// pre-mounted behind the artwork, so its `onAppear` runs at
    /// player-open, not lyrics-open; this is the re-centre signal.
    let recenterNonce: Int
    let onClose: () -> Void

    @State private var activeIndex: Int?
    /// The line the list has already scrolled to; see `NowPlayingView`.
    @State private var followedIndex: Int?
    @State private var isUserScrolling = false
    /// The delayed second re-centre attempt after a lyrics opening;
    /// cancelled when a newer opening (or a track change) supersedes it.
    @State private var recenterTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let lyrics = player.lyrics, !lyrics.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                Color.clear.frame(height: geometry.size.height / 2)
                                ForEach(lyrics.lines) { line in
                                    lyricLine(
                                        line,
                                        isActive: line.id == activeIndex,
                                        distance: activeIndex.map { line.id - $0 }
                                    )
                                    .id(line.id)
                                }
                                Color.clear.frame(height: geometry.size.height / 2)
                            }
                            // 12pt here + 12pt on each row = 24pt, like the
                            // classic list: with the pager's 32pt inset the
                            // lyric text lands on the same 56pt line.
                            .padding(.horizontal, 12)
                        }
                        // Round 3: 28pt top / 56pt bottom fade, computed
                        // from the viewport height (was a 12%/15% mask).
                        .mask(lyricFadeMask(height: geometry.size.height))
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeLyrics)
                        .accessibilityIdentifier("syncedLyricsScroll")
                        .onAppear {
                            adoptCursor(proxy: proxy)
                        }
                        .onChange(of: lyricsCursor.activeIndex) { index in
                            guard index != activeIndex else { return }
                            activeIndex = index
                            guard !isUserScrolling, let index else { return }
                            // Already following this line: restarting the scroll
                            // would yank a scroll already under way back to its
                            // start. A jump of more than one line is a seek or a
                            // line tap — snap straight there instead of animating
                            // across the gap.
                            guard index != followedIndex else { return }
                            let jump = followedIndex.map { abs(index - $0) > 1 } ?? true
                            followedIndex = index
                            if jump {
                                proxy.scrollTo(index, anchor: .center)
                            } else {
                                scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
                            }
                        }
                        .onChange(of: recenterNonce) { nonce in
                            guard nonce != 0 else { return }
                            recenterToCursor(proxy: proxy)
                        }
                        .onChange(of: player.currentTrack?.id) { _ in
                            activeIndex = nil
                            followedIndex = nil
                            recenterTask?.cancel()
                        }
                        .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                            guard let activeIndex else { return }
                            scrollLyricsTo(proxy, activeIndex, reduceMotion: reduceMotion)
                        }
                    }
                } else if player.lyrics?.isInstrumental == true {
                    VStack(spacing: Theme.Spacing.small) {
                        Image(systemName: "music.quarternote.3")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(.white.opacity(0.6))
                        Text("纯音乐，请欣赏")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: closeLyrics)
                } else {
                    VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                        SkeletonView().frame(height: 20)
                        SkeletonView().frame(width: 220, height: 20)
                        SkeletonView().frame(width: 160, height: 20)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.group)
                }
            }
        }
    }

    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        followedIndex = index
        guard let index else { return }
        Task { @MainActor in
            await Task.yield()
            scrollLyricsTo(proxy, index, reduceMotion: reduceMotion)
        }
    }

    /// Re-centre on the sung line when the full-screen lyrics page opens.
    /// The first attempt runs at once (the list is already laid out — it
    /// was pre-mounted behind the artwork); the second lands ~0.5 s
    /// later, after the staged open motion settles, in case the first
    /// fired before layout settled. Both stand down while the user is
    /// scrolling by hand, so the 3 s hold keeps working untouched.
    private func recenterToCursor(proxy: ScrollViewProxy) {
        guard !isUserScrolling else { return }
        adoptCursor(proxy: proxy)
        recenterTask?.cancel()
        recenterTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            guard !isUserScrolling else { return }
            adoptCursor(proxy: proxy)
        }
    }

    private func closeLyrics() {
        onClose()
    }

    private func lyricLine(
        _ line: LyricLine,
        isActive: Bool,
        distance: Int?
    ) -> some View {
        DistanceLyricRow(
            line: line, isActive: isActive, distance: distance, isBrowsing: isUserScrolling,
            mainActiveSize: 20, mainInactiveSize: 17,
            mainActiveWeight: .semibold, mainInactiveWeight: .medium,
            subActiveSize: 15, subInactiveSize: 13,
            translationActiveSize: 15, translationInactiveSize: 13,
            rowSpacing: Theme.Spacing.tight, centered: false,
            horizontalPadding: Theme.Spacing.control, verticalPadding: Theme.Spacing.tight
        ) {
            player.seek(to: line.time)
        }
        .equatable()
    }
}

// MARK: - Minimal track info row

private struct MinimalTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?
    @State private var airPlayRequest = 0
    let onOpenDestination: (Destination) -> Void
    let onOpenSoundEffects: () -> Void
    var metadataOnly = false
    var actionsOnly = false

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, Theme.Spacing.group)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        moreMenu(for: track)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        favoriteButton(for: track)
                        moreMenu(for: track)
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: Theme.Spacing.tight) {
            HStack(spacing: 6) {
                Text(player.currentTrack?.name ?? "")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
                NowPlayingQualityBadge()
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: .system(size: 15),
                    color: .white.opacity(0.8),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        // The title block fades as one unit on a track change, like the
        // other title rows.
        .id(player.currentTrack?.id)
        .transition(.opacity)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    private func favoriteButton(for track: Track) -> some View {
        let liked = account.isLiked(track.id)
        return Button {
            Task { await account.toggleLike(trackID: track.id) }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(liked ? Theme.accent : .white.opacity(0.88))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(liked ? "取消收藏" : "收藏")
        .accessibilityIdentifier("immersiveFavoriteButton")
    }

    private func moreMenu(for track: Track) -> some View {
        Menu {
            TrackDownloadActions(track: track, showsIcons: true)
            TrackBlacklistMenu(track: track, showsIcons: true)
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrack = track
            }
            Divider()
            Button {
                airPlayRequest += 1
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }

            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Divider()

            #if os(iOS)
            SleepTimerMenu(player: player)

            Divider()
            #endif

            Button {
                onOpenSoundEffects()
            } label: {
                Label("音效", systemImage: "waveform")
            }

            Divider()

            // Same gate as the compact header's menu: the copied link is a
            // NetEase song page, dead for platform tracks' negative ids.
            if track.id > 0 {
                Button {
                    Platform.copyToPasteboard(
                        string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                    )
                    ToastCenter.shared.show(String(localized: "链接已复制"))
                } label: {
                    Label("复制链接", systemImage: "link")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }
}

private struct MinimalTransportControls: View {
    @EnvironmentObject private var player: PlayerService
    let backdrop: ArtworkColors
    @Binding var showQueue: Bool
    let onOpenDestination: (Destination) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("播放列表")
            .accessibilityIdentifier("immersivePlaylistButton")

            // The one transport: bare triangles, no circles.
            CompactTransportControls()

            playbackModeButton
                .frame(width: 44)
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
        .sheet(isPresented: $showQueue) {
            queueSheet
                .modifier(OfflinePlaybackAlert(player: player, onDownloads: {
                    showQueue = false
                    onOpenDestination(.downloaded)
                }, enabled: showQueue && player.showNowPlaying))
                .modifier(MeteredDownloadAlert(enabled: showQueue && player.showNowPlaying))
        }
    }

    @ViewBuilder
    private var queueSheet: some View {
        if #available(iOS 16.4, *) {
            IOSPlaybackQueueView(backdrop: backdrop)
                .presentationDetents([.fraction(0.5)])
                .presentationBackgroundInteraction(.enabled)
        } else {
            IOSPlaybackQueueView(backdrop: backdrop)
                .presentationDetents([.fraction(0.5)])
        }
    }

    @ViewBuilder
    private var playbackModeButton: some View {
        if player.isFMMode {
            Color.clear
                .frame(width: 44, height: 44)
        } else {
            Button(action: player.cyclePlaybackMode) {
                Image(systemName: playbackModeIcon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(playbackModeTint)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }
            // Round 3: the mode toggle keeps its tint-as-selected-state
            // and gains the transport press feedback (was `.plain`, i.e.
            // no feedback at all).
            .buttonStyle(TransportPressButtonStyle())
            .accessibilityLabel(playbackModeLabel)
        }
    }

    private var playbackModeIcon: String {
        if player.shuffleEnabled { return "shuffle" }
        switch player.repeatMode {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var playbackModeTint: Color {
        (player.shuffleEnabled || player.repeatMode != .off)
            ? Theme.accent
            : .white.opacity(0.88)
    }

    private var playbackModeLabel: LocalizedStringKey {
        if player.shuffleEnabled { return "随机播放" }
        switch player.repeatMode {
        case .off: return "顺序播放"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }
}


#endif


// MARK: - Scrubber (white-on-dark variant)

struct NowPlayingScrubber: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    /// Visual overshoot past either end while dragging, capped at 18pt;
    /// springs back to the end on release. The seek value itself stays
    /// clamped to the track.
    @State private var overshoot: CGFloat = 0
    /// Whether the drag is currently sitting on an end, so the end
    /// haptic fires once per arrival instead of every frame.
    @State private var atEnd = false
    /// Increments each time a drag arrives at an end; drives the
    /// (iOS 17+ only) haptic.
    @State private var endFeedbackTrigger = 0

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : clock.progress
        return min(max(value / player.duration, 0), 1)
    }

    /// Bar thickness: a 7pt hairline at rest, 13pt while scrubbing.
    private var barHeight: CGFloat { isDragging ? 13 : 7 }

    var body: some View {
        VStack(spacing: Theme.Spacing.tight) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(height: barHeight)
                    Capsule()
                        .fill(.white.opacity(isDragging ? 1.0 : 0.62))
                        .frame(width: max(barHeight, width * fraction + max(overshoot, 0)), height: barHeight)
                    Circle()
                        .fill(.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: width * fraction - thumbDiameter / 2 + overshoot)
                        .opacity(isHovering || isDragging ? 1 : 0)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard player.duration > 0 else { return }
                            isDragging = true
                            player.isScrubbing = true
                            let rawX = value.location.x
                            let clamped = min(max(rawX / width, 0), 1)
                            dragProgress = clamped * player.duration
                            // Past either end the bar stretches with the
                            // finger, damped, up to 18pt — never further.
                            if rawX < 0 {
                                overshoot = max(rawX * 0.25, -18)
                            } else if rawX > width {
                                overshoot = min((rawX - width) * 0.25, 18)
                            } else {
                                overshoot = 0
                            }
                            let reachedEnd = clamped == 0 || clamped == 1
                            if reachedEnd, !atEnd {
                                endFeedbackTrigger += 1
                            }
                            atEnd = reachedEnd
                        }
                        .onEnded { _ in
                            player.seek(to: dragProgress)
                            isDragging = false
                            player.isScrubbing = false
                            atEnd = false
                            // Spring the overshoot back to the end.
                            withAnimation(AppAnimation.spring) {
                                overshoot = 0
                            }
                        }
                )
                .animation(AppAnimation.spring, value: isDragging)
            }
            .frame(height: 14)
            .onHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }

            HStack {
                Text(Formatters.duration(isDragging ? dragProgress : clock.progress))
                Spacer()
                // Apple Music shows the time left on the right, not the
                // total: the remaining time, with a minus sign, tracking
                // the drag position while scrubbing.
                Text(remainingLabel)
            }
            .font(Theme.Typography.badge.monospacedDigit())
            // While dragging the times brighten and drop 4pt.
            .foregroundStyle(.white.opacity(isDragging ? 1 : 0.7))
            .offset(y: isDragging ? 4 : 0)
            .animation(AppAnimation.spring, value: isDragging)
        }
        // The whole bar widens 1.025x while dragging.
        .scaleEffect(x: isDragging ? 1.025 : 1, y: 1)
        .animation(AppAnimation.spring, value: isDragging)
        .modifier(ScrubEndFeedback(trigger: endFeedbackTrigger))
    }

    /// The time left ("-1:23"): the total minus the shown position (the
    /// drag position while scrubbing), never below zero; no minus sign
    /// when there is no track.
    private var remainingLabel: String {
        let shown = isDragging ? dragProgress : clock.progress
        guard player.duration > 0 else { return Formatters.duration(0) }
        return "-" + Formatters.duration(max(0, player.duration - shown))
    }

    private var thumbDiameter: CGFloat {
        isDragging ? 14 : (isHovering ? 12 : 11)
    }
}

// MARK: - Mini lyrics (compact now-playing)

/// Three synced lyric lines (previous / current / next) filling the gap
/// between the track meta and the transport controls on compact layouts.
/// Tapping opens the full lyrics page.
struct MiniLyricsView: View {
    let onOpen: () -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor

    private var lines: (previous: LyricLine?, current: LyricLine?, next: LyricLine?) {
        guard let lyrics = player.lyrics, !lyrics.isEmpty else { return (nil, nil, nil) }
        guard let index = lyricsCursor.activeIndex else {
            return (nil, nil, lyrics.lines.first)
        }
        let all = lyrics.lines
        return (
            index > 0 ? all[index - 1] : nil,
            all[index],
            index + 1 < all.count ? all[index + 1] : nil
        )
    }

    var body: some View {
        let (previous, current, next) = lines
        Group {
            if current != nil || next != nil {
                VStack(spacing: 14) {
                    line(previous, emphasized: false)
                    line(current, emphasized: true)
                    line(next, emphasized: false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .animation(AppAnimation.spring, value: current?.id)
            } else {
                Color.clear
            }
        }
    }

    @ViewBuilder
    private func line(_ line: LyricLine?, emphasized: Bool) -> some View {
        Text(line?.text.isEmpty == false ? line!.text : " ")
            .font(emphasized ? .system(size: 17, weight: .semibold) : .system(size: 14, weight: .regular))
            .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            .lineLimit(1)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Spacing.group)
            .id(line?.id)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}
