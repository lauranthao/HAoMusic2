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
    /// Backdrop image generation: bumps on every artwork arrival (seeded,
    /// preview, full). The backdrop crossfades on this, not on the track
    /// id — the preview and the full image arrive under the same track,
    /// and without it the preview→full swap is a hard cut on a full-screen
    /// blurred image (chen 2026-12-02: 切歌闪背景). iOS-only in effect
    /// (macOS artwork comes from the store and never bumps it), but the
    /// declaration lives outside the iOS gate because the shared backdrop
    /// call site reads it.
    @State private var artworkGeneration = 0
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
    @State private var showSourcePicker = false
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
                                    .foregroundStyle(showLyricsOnMobile ? Theme.accentText : .primary.opacity(0.85))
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
        .sheet(isPresented: $showSourcePicker) {
            if let track = player.currentTrack {
                PlaybackSourcePicker(track: track)
            }
        }
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { onOpenDestination(.downloaded) },
            enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying && !(settings.nowPlayingMode == .minimal && showQueueOnMobile)))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: player.currentTrack?.id) {
            // Prefetch the other platforms' copies of the playing song
            // so the 「播放平台」 menu is ready when opened. A
            // prefetch skips on a metered connection; opening the menu
            // always looks up (PlaybackPlatforms.prepare).
            if let track = player.currentTrack {
                PlaybackPlatforms.shared.prepare(for: track, prefetch: true)
            }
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
            // Cross-platform versions of the playing song (Phase 4,
            // N6): switch in place, or see that a platform has none.
            // The source picker (Phase 7, N15) sits beside it: the
            // current platform's official tiers and every probed custom
            // source for the song playing now. This picks the SOURCE;
            // the menu above picks the PLATFORM (a different song
            // version).
            if let track = player.currentTrack {
                PlaybackPlatformMenuContent(track: track)
                Button {
                    showSourcePicker = true
                } label: {
                    Label("音源优选", systemImage: "arrow.up.arrow.down")
                }
            }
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
        // Only the held image: `loadedArtwork.image(for:)` flips to the
        // new cover the moment `loadArtwork` seeds it, one state update
        // BEFORE `applyArtwork` advances `displayedArtworkTrackID` /
        // `artworkGeneration` — so the cover's content changed while its
        // `.id()` was still the old track, and the crossfade had nothing
        // to fade between: the cover snapped, the backdrop lagged, and
        // the page flashed (chen 2026-12-03 video). `lastArtworkImage`
        // is written inside `applyArtwork`, in the same block as the
        // ids, so image + identity always change atomically and the
        // cover + backdrop crossfade together.
        lastArtworkImage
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
        NowPlayingBackdropView(image: artworkImage, colors: colors, imageID: artworkGeneration)
            .ignoresSafeArea()
            // The palette must move on the same `quick` (0.15s) beat as
            // the cover and the blurred image: it used to ride `spring`
            // (0.35s response), so on a tap-next the new cover landed in
            // 0.15s while the backdrop's base colour was still the old
            // track's for another ~0.2s — the whole page flashed
            // (chen 2026-12-03 video, third report after 12-01 and
            // 12-02 "切歌闪背景"). Reduce Motion: instant, not a dissolve.
            .animation(reduceMotion ? nil : AppAnimation.quick, value: colors)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: displayedArtworkTrackID)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: artworkGeneration)
    }

    #if os(iOS)
    // R5: the player and the lock screen fetch the same 1024px cover, so
    // ImageCache downloads it once — a 768px player fetch would be a
    // second download, a second disk file and a second memory entry
    // (the cache keys and fetches per size; see ImageCache.swift).
    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1024)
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
        // R2: only the first arrival per track bumps the backdrop
        // generation — seeded, preview and full used to bump it three
        // times, re-rendering the blurred backdrop three times for one
        // cover. Later arrivals still update the cover and palette, so a
        // failed full image leaves the preview backdrop instead of a
        // stale one from the previous track.
        let isFirstArrival = displayedArtworkTrackID != player.currentTrack?.id
        displayedArtworkTrackID = player.currentTrack?.id
        if isFirstArrival {
            artworkGeneration += 1
        }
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

            NowPlayingCircleButton(
                icon: "list.bullet", size: 15,
                tint: showQueueOnMobile ? Theme.accentText : nil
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
            NowPlayingArtworkView(size: 52, cornerRadius: Theme.Radius.large, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onOpenDestination: onOpenDestination)

            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(Theme.Typography.trackTitle)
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
                        font: Theme.Typography.secondary,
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
                        .foregroundStyle(liked ? Theme.accentText : .white.opacity(0.85))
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
                // Same header-to-content gap as the immersive layout
                // (12pt): the vinyl header used a literal 10pt.
                .padding(.bottom, Theme.Spacing.control)
            #else
            Spacer().frame(height: 30)
            NowPlayingTrackMetaView(width: discDimension, onOpenDestination: onOpenDestination, onOpenSoundEffects: { showSoundEffects = true })
                .padding(.bottom, Theme.Spacing.small)
            #endif

            // Audio visualizer, below-title placement (0.2.0 fix: the
            // strip used to render only in classic/regular).
            if settings.visualizerPosition == .belowTitle {
                visualizerStrip
            }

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
                NowPlayingControlsView()
            }
            .padding(.bottom, Theme.Spacing.component)
            #endif

            // Audio visualizer, bottom placement: foot of the column.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }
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

    /// The visualizer strip, or nothing when off (no gap). One helper so
    /// all placement sites never drift apart (Phase 7, 0.2.0; extended
    /// to immersive/minimal/vinyl in the 0.2.0 fix — twelve sites total:
    /// classic iOS/macOS, regular, immersive, minimal, vinyl × two
    /// positions each).
    @ViewBuilder
    private var visualizerStrip: some View {
        if settings.visualizerEnabled {
            NowPlayingVisualizerView()
                .frame(height: settings.visualizerMode.height)
        }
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
                NowPlayingControlsView()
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

            // Audio visualizer, bottom placement (Phase 7): the foot of
            // the player column, below the transport. It stays visible
            // while the lyrics page is up; the artwork layer flexes above
            // it. Only when the position setting says so.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }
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
                    NowPlayingArtworkView(size: artworkDim, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onTapArtwork: { withAnimation(AppAnimation.spring) { showLyricsOnMobile = true } }, onOpenDestination: onOpenDestination)
                    NowPlayingTrackMetaView(width: artworkDim, onOpenDestination: onOpenDestination, onOpenSoundEffects: { showSoundEffects = true })
                    // Audio visualizer (Phase 4, 0.2.0; position Phase 7):
                    // below the title by default; the bottom placement
                    // lives after the transport, below.
                    if settings.visualizerPosition == .belowTitle {
                        visualizerStrip
                    }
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
                NowPlayingControlsView()
            }
            .padding(.bottom, Theme.Spacing.component)

            // Audio visualizer, bottom placement (Phase 7): the foot of
            // the player column, below the transport. Only when the
            // position setting says so.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }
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
                NowPlayingArtworkView(size: 72, cornerRadius: Theme.Radius.large, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onTapArtwork: { showLyricsOnMobile = false }, onOpenDestination: onOpenDestination)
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
                        NowPlayingArtworkView(size: artworkDim, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onTapArtwork: { showLyricsOnMobile = true }, onOpenDestination: onOpenDestination)
                    }
                }
                .frame(width: artworkDim, height: artworkDim)
                .anchorPreference(key: PlayerCoverAnchorKey.self, value: .bounds) { $0 }
                NowPlayingTrackMetaView(width: artworkDim, onOpenDestination: onOpenDestination, onOpenSoundEffects: { showSoundEffects = true })
                // Audio visualizer (Phase 4, 0.2.0; position Phase 7):
                // below the title by default; the bottom placement lives
                // after the transport, below. The strip leaves with the
                // artwork layer when the lyrics page opens, and MiniLyrics
                // flexes around it; when the visualizer is off there is
                // no child and no gap. (On very short screens + ring mode
                // MiniLyrics can shrink toward zero — graceful, the lyrics
                // page is one tap away.)
                if settings.visualizerPosition == .belowTitle {
                    visualizerStrip
                }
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
        let visualizerHeight: CGFloat = settings.visualizerEnabled ? settings.visualizerMode.height : 0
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
            - visualizerHeight // visualizer strip when enabled (0.2.0 fix).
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

            // Audio visualizer, below-title placement (0.2.0 fix: the
            // strip used to render only in classic/regular — the default
            // immersive mode showed nothing even with the switch on).
            if settings.visualizerPosition == .belowTitle {
                visualizerStrip
            }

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

            // Audio visualizer, bottom placement: foot of the column,
            // below the transport. Stays visible while the lyrics page
            // is up; the artwork layer flexes above it.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }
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
            #if os(iOS)
            // Phase 2: volume is back on the now-playing page (chen
            // 2026-12-03, per the task book) — under the transport,
            // where Apple Music puts it. The vinyl layout shares this
            // block, so it gets the row too.
            NowPlayingVolumeRow()
            #endif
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
            onOpenDestination(.album(album.id, nil))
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
        // Visualizer strip height when enabled (0.2.0 fix: the strip
        // used to render only in classic/regular); the artwork cap is
        // taken off the remaining height so the strip never pushes the
        // artwork into the controls. On tall phones the artwork is
        // width-bound, so this changes nothing there.
        let visualizerHeight: CGFloat = settings.visualizerEnabled ? settings.visualizerMode.height : 0
        // Round 2: cap 378 → 398. 390/402 were already width-bound
        // (358/370, unchanged); 430×932 → 398 (+20, full column);
        // SE 375×667 stays 320.2 (height-bound, unchanged).
        let artworkDimension = min(contentWidth, (size.height - visualizerHeight) * 0.48, 398)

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

            // Audio visualizer, below-title placement (0.2.0 fix).
            if settings.visualizerPosition == .belowTitle {
                visualizerStrip
            }

            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)

                NowPlayingArtworkView(size: artworkDimension, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onOpenDestination: onOpenDestination)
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
            .padding(.bottom, Theme.Spacing.section)

            minimalControls

            // Audio visualizer, bottom placement: foot of the column,
            // below the transport.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }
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
                .padding(.top, Theme.Spacing.section)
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
                NowPlayingArtworkView(size: artworkSize, image: artworkImage, displayedTrackID: displayedArtworkTrackID, isPlaying: player.isPlaying, onOpenDestination: onOpenDestination)
            }
            NowPlayingTrackMetaView(width: artworkSize, onOpenDestination: onOpenDestination, onOpenSoundEffects: { showSoundEffects = true })

            // Audio visualizer (Phase 4, 0.2.0; position Phase 7): below
            // the title by default; the bottom placement lives after the
            // transport, below. The Spacers above and below absorb it.
            if settings.visualizerPosition == .belowTitle {
                visualizerStrip
            }

            VStack(spacing: Theme.Spacing.component) {
                NowPlayingScrubber()
                    .frame(maxWidth: 400)
                NowPlayingControlsView()
            }

            // Audio visualizer, bottom placement (Phase 7): the foot of
            // the left column, below the transport. Only when the
            // position setting says so.
            if settings.visualizerPosition == .bottom {
                visualizerStrip
            }

            Spacer()
        }
        .padding(.trailing, hasLyricsColumn ? Theme.Spacing.group : 0)
    }

    /// The queue-order button's three platform-dependent values. macOS cycles
    /// `listed → shuffled → autoMix`; iOS has no AutoMix and toggles shuffle.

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
            mainActiveSize: Theme.Typography.lyricMainActiveSize,
            mainInactiveSize: Theme.Typography.lyricMainInactiveSize,
            mainActiveWeight: Theme.Typography.lyricMainActiveWeight,
            mainInactiveWeight: Theme.Typography.lyricMainInactiveWeight,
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
            mainActiveSize: Theme.Typography.lyricMainActiveSize,
            mainInactiveSize: Theme.Typography.lyricMainInactiveSize,
            mainActiveWeight: Theme.Typography.lyricMainActiveWeight,
            mainInactiveWeight: Theme.Typography.lyricMainInactiveWeight,
            subActiveSize: 17, subInactiveSize: 15,
            translationActiveSize: 17, translationInactiveSize: 15,
            rowSpacing: Theme.Spacing.small, centered: true
        ) {
            player.seek(to: line.time)
        }
        .equatable()
    }
}
