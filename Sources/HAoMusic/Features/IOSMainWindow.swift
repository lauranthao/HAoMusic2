import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
public struct IOSMainWindow: View {
    @StateObject private var player = PlayerService.shared
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @StateObject private var updater = IOSUpdater.shared
    @StateObject private var artworkStore = NowPlayingArtworkStore()
    @StateObject private var wallpaperLoader = WallpaperImageLoader.shared
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.scenePhase) private var scenePhase

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home

    /// Returning from the lock screen every few minutes must not rescan

    /// every download and playlist each time.

    @State private var lastForegroundRefresh: Date?
    @State private var showLogin = false
    @State private var showSettings = false
    @State private var showDisclaimerGate = false
    @AppStorage(Disclaimer.acceptedVersionKey) private var acceptedDisclaimer = 0
    @State private var homePath: [Destination] = []
    @State private var explorePath: [Destination] = []
    @State private var fmPath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var iPadPath: [Destination] = []

    public init() {}

    public var body: some View {
        UpstreamGate { gatedBody }
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
    }

    private var gatedBody: some View {
        presentationRoot
            .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }, enabled: !player.showNowPlaying))
            .modifier(MeteredDownloadAlert(enabled: !player.showNowPlaying))
            .environmentObject(player)
            .environmentObject(account)
            .environmentObject(settings)
            .environmentObject(toasts)
            .environmentObject(artworkStore)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            .environment(\.openLogin, { showLogin = true })
            .environment(\.presentSettingsSheet, { showSettings = true })
            .environment(\.openDestination, openDestination)
            .modifier(PlaybackLifecycle())
            .modifier(ScreenAwake(enabled: settings.keepNowPlayingAwake && player.showNowPlaying))
            .task {
                wallpaperLoader.refresh()
                await DownloadManager.shared.start()
                await account.bootstrap()
                if acceptedDisclaimer < Disclaimer.version {
                    showDisclaimerGate = true
                }
                if settings.autoCheckUpdates, DistributionChannel.current.allowsSelfUpdate {
                    IOSUpdater.shared.check(interactive: false)
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    // PlaybackStateStorage.save() only schedules a write
                    // 150ms out, so a kill inside that window loses the
                    // newest state. Checkpoint first — PlaybackLifecycle
                    // already does this on every phase change, but modifier
                    // order does not guarantee it runs before this handler —
                    // then flush the pending write synchronously. This is a
                    // background/termination path only, never the persist hot
                    // path, so the 150ms coalescing window stays intact.
                    player.checkpointPlayback()
                    PlaybackStateStorage.flush()
                    return
                }
                guard phase == .active else { return }
                if let last = lastForegroundRefresh, Date().timeIntervalSince(last) < 300 { return }
                lastForegroundRefresh = Date()
                Task {
                    await DownloadManager.shared.refreshLibrary()
                    // Second LocalMusicStore refresh point (the first is
                    // LocalMusicView.onAppear): files dropped into
                    // Documents/LocalMusic while the app was in the
                    // background appear without a restart. refresh() reuses
                    // loadIndex's reconcile logic — an in-progress import is
                    // never dropped and a half-copied file is skipped — so
                    // the call site just calls it, no second reconcile here.
                    LocalMusicStore.shared.refresh()
                    if DownloadManager.shared.network.connected { await account.refreshLibrary() }
                }
            }
            .onOpenURL { url in handleOpenURL(url) }
            .task(id: settings.showMainWindowAmbientBackground) {
                artworkStore.setArtworkNeeded(settings.showMainWindowAmbientBackground)
            }
            .onChange(of: settings.wallpaperEnabled) { _ in wallpaperLoader.refresh() }
            .onChange(of: settings.wallpaperCurrent) { _ in wallpaperLoader.refresh() }
            .sheet(isPresented: $updater.showSheet) {
                IOSUpdaterSheet()
            }
            .fullScreenCover(isPresented: $showDisclaimerGate) {
                DisclaimerView(onAgree: {
                    acceptedDisclaimer = Disclaimer.version
                    showDisclaimerGate = false
                })
            }
            // Presented here rather than from the Library tab or the iPad
            // sidebar: a sheet hosted inside the tab view is re-hosted when
            // the tabs update, which reset its navigation (#191 review).
            .sheet(isPresented: $showSettings) {
                // Outside the modifiers above, so hand the sheet the same
                // environment the rest of the app gets.
                SettingsSheet(
                    titleDisplayMode: UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic
                )
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
                .environmentObject(toasts)
                .environmentObject(artworkStore)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearance.colorScheme)
                .environment(\.openLogin, { showLogin = true })
                .environment(\.openDestination, openDestination)
            }
            .sheet(isPresented: $showLogin) {
                AccountLoginSheet(provider: account.provider)
                    .environmentObject(account)
                    .environmentObject(toasts)
            }
            .overlay(alignment: .top) {
                VStack(spacing: Theme.Spacing.small) {
                    if let toast = toasts.current {
                        ToastView(toast: toast)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if !player.hasCurrentTrack {
                        PlaybackHandoffBanner()
                    }
                }
                .padding(.top, Theme.Spacing.control)
            }
            .animation(AppAnimation.spring, value: toasts.current)
            .animation(AppAnimation.spring, value: player.hasCurrentTrack)
    }

    @ViewBuilder
    private var presentationRoot: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            if #available(iOS 18.0, *) {
                zoomNowPlayingRoot
            } else {
                // iOS 16/17 used to slide the page up in place, inside a
                // ZStack over the tabs. On iOS 17 that transition could stop
                // part way, leaving the page stuck short of the top (#213), so
                // these systems use the system cover too. Without the zoom
                // there is no system swipe to close it, so the page keeps its
                // own pull-down; what it uncovers is the cover's backdrop.
                systemNowPlayingRoot(usesSystemInteractiveDismissal: false)
            }
        } else {
            systemNowPlayingRoot(usesSystemInteractiveDismissal: true)
        }
    }

    private func systemNowPlayingRoot(usesSystemInteractiveDismissal: Bool) -> some View {
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                systemNowPlayingPresentation(
                    usesSystemInteractiveDismissal: usesSystemInteractiveDismissal
                )
            }
    }

    @available(iOS 18.0, *)
    private var zoomNowPlayingRoot: some View {
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                systemNowPlayingPresentation(usesSystemInteractiveDismissal: true)
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
            }
    }

    @ViewBuilder
    private func systemNowPlayingPresentation(usesSystemInteractiveDismissal: Bool) -> some View {
        // A clear cover background sends iOS 17 into an endless layout pass
        // over the page: the cover never comes up and the app freezes at
        // full CPU (#213, reproduced on the iOS 17.5 simulator). Earlier
        // systems keep the cover's own background.
        if #available(iOS 18.0, *) {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
                .presentationBackground(.clear)
        } else {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
        }
    }

    @ViewBuilder
    private var appContent: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            MainWindow(path: $iPadPath)
                // Wallpaper is a background layer only: it never joins the
                // layout, so it cannot move the sidebar or any content.
                .background { WallpaperBackgroundView(image: wallpaperLoader.image) }
        } else {
            tabInterface
                // Same layer, behind the tabs: the glass tab bar and mini
                // player stay exactly where they are with it on or off.
                .background { WallpaperBackgroundView(image: wallpaperLoader.image) }
                .overlay {
                    if settings.showMainWindowAmbientBackground {
                        MainWindowAmbientBackground(
                            colors: artworkStore.colors,
                            intensity: settings.mainWindowAmbientBackgroundIntensity
                        )
                        .ignoresSafeArea()
                    }
                }
        }
    }

    private func nowPlayingPresentation(usesSystemInteractiveDismissal: Bool) -> some View {
        // The cover animates its own way out; a SwiftUI animation would only
        // be layered on top of it.
        IOSNowPlayingPresentation(
            isPresented: $player.showNowPlaying,
            mode: settings.nowPlayingMode,
            usesSystemInteractiveDismissal: usesSystemInteractiveDismissal,
            dismissAnimation: nil
        ) {
            NowPlayingView(onOpenDestination: openDestination)
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
        }
        .modifier(NowPlayingLoginPresenter())
        // A fullScreenCover sits above the root toast overlay, so re-host the
        // same ToastCenter on the page (#182).
        .overlay(alignment: .top) {
            if let toast = toasts.current {
                ToastView(toast: toast)
                    .padding(.top, Theme.Spacing.control)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(AppAnimation.spring, value: toasts.current)
        .environmentObject(toasts)
    }

    @ViewBuilder
    private var tabInterface: some View {
        if #available(iOS 26.0, *) {
            iOS26TabInterface
        } else {
            customTabInterface
        }
    }

    /// Attach the bottom mini-player accessory only when something is playing.
    /// Leaving the modifier on with empty content still renders an empty,
    /// translucent accessory platter above the tab bar when idle (#35), so we
    /// apply it conditionally.
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(.onScrollDown)
            // Apply the accessory through a ViewModifier so the TabView keeps a
            // single identity across the hasCurrentTrack toggle. An if/else here
            // churns the TabView identity, which detaches the accessory's
            // matchedTransitionSource and makes the now-playing zoom anchor at
            // the screen centre (#57); not applying it when idle keeps the empty
            // accessory platter gone (#35).
            .modifier(MiniPlayerAccessoryModifier(
                isActive: player.hasCurrentTrack,
                transitionNamespace: nowPlayingTransition,
                colorScheme: resolvedColorScheme
            ))
            .animation(AppAnimation.spring, value: player.hasCurrentTrack)
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        TabView(selection: $selectedTab) {
            Tab("推荐", systemImage: "house", value: .home) {
                tabStack(.home) { HomeView() }
            }

            Tab("精选", systemImage: "square.grid.2x2", value: .explore) {
                tabStack(.explore) { ExploreView() }
            }

            Tab("漫游", systemImage: "wave.3.right.circle", value: .fm) {
                tabStack(.fm) { FMView() }
            }

            Tab("我的", systemImage: "person.crop.circle", value: .library) {
                tabStack(.library) { IOSLibraryView(showLogin: $showLogin) }
            }

            Tab(value: .search, role: .search) {
                tabStack(.search) { SearchView(query: "") }
            } label: {
                Label("搜索", systemImage: "magnifyingglass")
            }
        }
    }

    private var customTabInterface: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                page(.home) { tabStack(.home) { HomeView() } }
                page(.explore) { tabStack(.explore) { ExploreView() } }
                page(.fm) { tabStack(.fm) { FMView() } }
                page(.search) { tabStack(.search) { SearchView(query: "") } }
                page(.library) { tabStack(.library) { IOSLibraryView(showLogin: $showLogin) } }
            }

            VStack(spacing: Theme.Layout.FloatingChrome.barSpacing) {
                if player.hasCurrentTrack {
                    IOSMiniPlayerBar(presentation: .legacyOverlay)
                        .nowPlayingTransitionSource(in: nowPlayingTransition)
                        .padding(.horizontal, Theme.Spacing.control)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                GlassTabBar(items: Self.tabItems, selection: $selectedTab) { tab in
                    popToRoot(tab)
                }
            }
            .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin)
        }
        .animation(AppAnimation.spring, value: player.hasCurrentTrack)
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .explore: explorePath = []
        case .fm: fmPath = []
        case .search: searchPath = []
        case .library: libraryPath = []
        }
    }

    private func openDestination(_ destination: Destination) {
        player.showNowPlaying = false
        if UIDevice.current.userInterfaceIdiom == .pad {
            iPadPath.appendIfNotCurrent(destination)
            return
        }

        let path = binding(for: selectedTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    /// Open-In (Files / Mail / WeChat "Open in HAo Music"): the incoming
    /// URL is security-scoped and its access only lasts for this launch,
    /// so it must be copied into the sandboxed LocalMusic library — never
    /// played straight from the scoped URL. `importFiles` does the scoped
    /// access and the copy itself; the outer start/stop here keeps the
    /// permission alive for the whole batch. This is the app's only
    /// `.onOpenURL` (Info.plist already declares the audio document types).
    private func handleOpenURL(_ url: URL) {
        selectedTab = .library
        openDestination(.localMusic)
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let report = await LocalMusicStore.shared.importFiles([url])
            reportOpenURLImport(report)
        }
    }

    /// Same wording as LocalMusicView.reportImport, kept in sync by hand:
    /// that function is private to the local-music page.
    private func reportOpenURLImport(_ report: ImportResult) {
        var parts: [String] = []
        if report.imported > 0 {
            parts.append("已导入 \(report.imported) 首")
        }
        if report.duplicates > 0 {
            parts.append("\(report.duplicates) 首已存在")
        }
        if !report.unsupported.isEmpty {
            parts.append("不支持：\(report.unsupported.joined(separator: "、"))")
        }
        if !report.unreadable.isEmpty {
            parts.append("无法读取：\(report.unreadable.joined(separator: "、"))")
        }
        ToastCenter.shared.show(parts.isEmpty ? String(localized: "没有导入任何歌曲") : parts.joined(separator: "；"))
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        NavigationStack(path: binding(for: tab)) {
            // The wallpaper lives inside the stack's content, not just at
            // the window level: the iOS 26 TabView / NavigationStack paints
            // its own system background behind the pages, which hid the
            // window-level layer entirely (chen 2026-11-26). A background
            // modifier on the content sits above that paint, so the photo
            // shows through every tab page. It is a background only — it
            // never joins the layout, so it cannot move content, the mini
            // player, or the tab bar. Pushed detail pages keep the system
            // background (their own views, not this root content).
            content()
                .appDestinations()
                .background {
                    WallpaperBackgroundView(image: wallpaperLoader.image)
                }
        }
        .publishesWindowHorizontalInsets()
    }

    @ViewBuilder
    private func page<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .opacity(selectedTab == tab ? 1 : 0)
            .allowsHitTesting(selectedTab == tab)
            .zIndex(selectedTab == tab ? 1 : 0)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .fm: return $fmPath
        case .search: return $searchPath
        case .library: return $libraryPath
        }
    }
}

enum IOSTab: Hashable {
    case home, explore, fm, search, library
}

extension IOSMainWindow {
    // Tab order kept as-is (chen: don't change the menu bar). One FM icon
    // on both tab implementations: wave.3.right.circle.
    static let tabItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "精选", icon: "square.grid.2x2"),
        .init(tab: .fm, title: "漫游", icon: "wave.3.right.circle"),
        .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
        .init(tab: .library, title: "我的", icon: "person.crop.circle"),
    ]
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// Keeps the screen awake while the now-playing page is open, when the
/// switch is on. The idle-timer flag is app-wide, so it is applied on
/// appear, cleared on disappear, and re-applied whenever the switch, the
/// page, or the foreground state changes — returning to the foreground
/// re-asserts it in case anything else moved the flag meanwhile.
private struct ScreenAwake: ViewModifier {
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { apply(enabled) }
            .onDisappear { apply(false) }
            .onChange(of: enabled) { apply($0) }
            .onChange(of: scenePhase) { phase in
                if phase == .active { apply(enabled) }
            }
    }

    private func apply(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }
}

/// Login requested from the player must be presented by the player itself:
/// the main window is already presenting its full-screen cover on iOS 18+.
/// Keeping this state here also makes cancellation return to the same player.
private struct NowPlayingLoginPresenter: ViewModifier {
    @EnvironmentObject private var account: AccountStore
    @State private var showLogin = false

    func body(content: Content) -> some View {
        content
            .environment(\.openLogin, { showLogin = true })
            .sheet(isPresented: $showLogin) {
                AccountLoginSheet(provider: account.provider)
                    .environmentObject(account)
            }
    }
}

// MARK: - Mini player bar for iOS

@available(iOS 26.0, *)
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let isActive: Bool
    let transitionNamespace: Namespace.ID
    let colorScheme: ColorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if isActive {
            content.tabViewBottomAccessory {
                IOSMiniPlayerAccessory(transitionNamespace: transitionNamespace)
                    // Pin the scheme so the search-active tab environment
                    // doesn't flip the bar's text to white (#31).
                    .environment(\.colorScheme, colorScheme)
            }
        } else {
            content
        }
    }
}

@available(iOS 26.0, *)
private struct IOSMiniPlayerAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var lastKnownPlacementIsInline: Bool?
    let transitionNamespace: Namespace.ID

    var body: some View {
        IOSMiniPlayerBar(presentation: presentation)
            // Match the complete system accessory, never only its artwork.
            .nowPlayingTransitionSource(in: transitionNamespace)
            .onChange(of: placementIsInline, initial: true) { _, isInline in
                if let isInline { lastKnownPlacementIsInline = isInline }
            }
    }

    private var placementIsInline: Bool? {
        placement.map { $0 == .inline }
    }

    private var presentation: IOSMiniPlayerBar.Presentation {
        NowPlayingPresentationMetrics.shouldUseInlineMiniPlayerLayout(
            placementIsInline: placementIsInline,
            lastKnownPlacementIsInline: lastKnownPlacementIsInline
        ) ? .inlineAccessory : .bottomAccessory
    }
}

private extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(
                id: NowPlayingTransitionID.surface,
                in: namespace
            )
        } else {
            // Pre-18 slides the full-screen cover up; there is no zoom to
            // pair with.
            self
        }
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay

        var isInline: Bool { self == .inlineAccessory }
        var drawsBackground: Bool { self == .legacyOverlay }
    }

    @EnvironmentObject private var player: PlayerService
    let presentation: Presentation

    var body: some View {
        playerBarSurface
            .simultaneousGesture(expandGesture)
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
                .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 4) {
            Button(action: showNowPlaying) {
                trackSummary
            }
            .buttonStyle(.plain)
            .accessibilityLabel(nowPlayingAccessibilityLabel)
            .accessibilityHint("打开正在播放")
            .accessibilityIdentifier("mini-player-now-playing")

            if !presentation.isInline {
                Button(action: player.previous) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .disabled(player.isFMMode)
                .opacity(player.isFMMode ? 0.35 : 1)
                .accessibilityLabel("上一首")
            }

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            if !presentation.isInline {
                Button(action: player.next) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("下一首")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private var trackSummary: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.small) {
            CachedAsyncImage(url: player.currentTrack?.album.picUrl?.resizedImageURL(128))
                .frame(
                    width: artworkSize,
                    height: artworkSize
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)

            VStack(alignment: .leading, spacing: metadataSpacing) {
                Text(player.currentTrack?.name ?? "")
                    .font(titleFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let artistNames = player.currentTrack?.artistNames, !artistNames.isEmpty {
                    Text(artistNames)
                        .font(artistFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Artwork sizes: 40pt non-inline, 30pt inline.
    private var artworkSize: CGFloat {
        presentation.isInline ? 30 : 40
    }

    private var titleFont: Font {
        presentation.isInline ? Theme.Typography.badge.weight(.semibold) : Theme.Typography.caption.weight(.semibold)
    }

    private var artistFont: Font {
        Theme.Typography.badge
    }

    private var metadataSpacing: CGFloat {
        presentation.isInline ? Theme.Spacing.micro : Theme.Spacing.tight
    }

    private var nowPlayingAccessibilityLabel: String {
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.currentTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var expandGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onEnded { value in
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        player.showNowPlaying = true
    }
}

// MARK: - iOS Library View

/// 我的 page: a compact glass profile card on top, then quick-access
/// tiles, a recent-plays shelf and list-style created playlists.
struct IOSLibraryView: View {
    @Binding var showLogin: Bool
    @EnvironmentObject private var account: AccountStore
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @Environment(\.openDestination) private var openDestination
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var recentPlays: [RecentPlay] = []
    @State private var isLoadingRecents = true
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var localMusic = LocalMusicStore.shared
    private let player = PlayerService.shared

    /// The liked list first, then the user's own playlists (the
    /// phoneCreatedPlaylists).
    private var phoneCreatedPlaylists: [PlaylistSummary] {
        guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
        return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if let profile = account.profile {
                    profileCard(profile: profile)
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    loginCard
                        .padding(.horizontal, Theme.Layout.contentInset)
                }

                SyncedLoginButtons()
                    .padding(.horizontal, Theme.Layout.contentInset)

                statsRow
                    .padding(.horizontal, Theme.Layout.contentInset)

                quickGrid
                    .padding(.horizontal, Theme.Layout.contentInset)

                if account.hasAuthCookie, MusicProviderContext.shared.current != .qq {
                    SectionHeader(title: "最近播放") {
                        openDestination(.recents)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if isLoadingRecents {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Theme.Spacing.section)
                    } else if recentPlays.isEmpty {
                        ShelfEmptyRow(title: "暂无播放记录")
                    } else {
                        recentShelf
                    }
                }

                if account.hasAuthCookie {
                    // 02-F-15: the last library load failed — say so in
                    // the library content area (not on the login card) and
                    // offer a retry instead of a silently empty list.
                    // Cleared by the next successful load.
                    if let libraryError = account.libraryErrorMessage {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            Text(libraryError)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("刷新歌单列表") {
                                Task { await account.refreshLibrary() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    }

                    HStack {
                        SectionHeader(title: "创建的歌单") {
                            openDestination(.librarySection(.createdPlaylists))
                        }
                        Spacer()
                        Button {
                            showNewPlaylist = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("新建歌单")
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if phoneCreatedPlaylists.isEmpty {
                        ShelfEmptyRow(title: "还没有创建歌单")
                    } else {
                        createdPlaylistList(phoneCreatedPlaylists)
                    }

                    SectionHeader(title: "收藏的歌单") {
                        openDestination(.librarySection(.subscribedPlaylists))
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if account.subscribedPlaylists.isEmpty {
                        ShelfEmptyRow(title: "暂无收藏歌单")
                    } else {
                        playlistShelf(account.subscribedPlaylists)
                    }

                    SectionHeader(title: "收藏的专辑") {
                        openDestination(.collections(.albums))
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if account.likedAlbums.isEmpty {
                        ShelfEmptyRow(title: "还没有收藏专辑")
                    } else {
                        albumShelf(account.likedAlbums)
                    }

                    SectionHeader(title: "收藏的歌手") {
                        openDestination(.collections(.artists))
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if account.likedArtists.isEmpty {
                        ShelfEmptyRow(title: "还没有收藏歌手")
                    } else {
                        artistShelf(account.likedArtists)
                    }
                }

                if account.isLoggedIn {
                    Button(role: .destructive) { logout() } label: {
                        Text("退出登录")
                            .font(Theme.Typography.secondary.weight(.medium))
                            .foregroundStyle(Theme.destructive)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, Theme.Layout.contentInset)
                }

                PlayerClearanceSpacer()
            }
        }
        .task(id: account.provider.rawValue) {
            await loadRecents()
        }
        .navigationTitle("我的")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    presentSettingsSheet()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        try await MusicAPI.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
    }

    private func profileCard(profile: UserProfile) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            Button { presentSettingsSheet() } label: {
                HStack(spacing: Theme.Spacing.component) {
                    if let avatarURL = profile.avatarUrl {
                        CachedAsyncImage(url: avatarURL.resizedImageURL(256))
                            .frame(width: 56, height: 56)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.tertiary)
                    }
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(profile.nickname)
                            .font(Theme.Typography.cardTitle)
                            .lineLimit(1)
                        Text("\(account.provider.name) · \(account.userPlaylists.count) 个歌单")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu {
                Button { presentSettingsSheet() } label: {
                    Label("账号管理", systemImage: "person.crop.circle")
                }
                if account.isLoggedIn {
                    Button(role: .destructive) { logout() } label: {
                        Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多操作")
        }
        .padding(Theme.Spacing.component)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    private var loginCard: some View {
        HStack(spacing: Theme.Spacing.component) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("登录\(account.provider.name)")
                    .font(Theme.Typography.cardTitle)
                Text("同步我喜欢的音乐、歌单与收藏")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button { showLogin = true } label: {
                Text("登录\(account.provider.name)")
                    .font(Theme.Typography.secondary.weight(.semibold))
                    .frame(minWidth: 116)
                    .frame(height: 44)
                    .foregroundStyle(.background)
                    .background(.primary, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(Theme.Spacing.component)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    private func logout() {
        Task {
            do { try await account.logout() }
            catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }

    private var statsRow: some View {
        HStack(spacing: 0) {
            statCell(icon: "heart", title: "喜欢", count: account.likedSongsPlaylist?.trackCount ?? 0) {
                openDestination(.likedSongs)
            }
            Divider()
            statCell(icon: "arrow.down", title: "下载", count: downloads.offlineTracks.filter(\.isDownloaded).count) {
                openDestination(.downloaded)
            }
            Divider()
            statCell(icon: "music.note", title: "本地", count: localMusic.tracks.count) {
                openDestination(.localMusic)
            }
        }
        .padding(.vertical, Theme.Spacing.small)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    private func statCell(icon: String, title: String, count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.tight) {
                Image(systemName: icon)
                Text(title)
                Text("\(count)").monospacedDigit()
            }
            .font(Theme.Typography.secondary.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    private var quickGrid: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: Theme.Spacing.component),
                GridItem(.flexible(), spacing: Theme.Spacing.component),
                GridItem(.flexible(), spacing: Theme.Spacing.component),
            ],
            spacing: Theme.Spacing.component
        ) {
            quickCell(icon: "music.note", title: "本地音乐") { openDestination(.localMusic) }
            quickCell(icon: "arrow.down.circle.fill", title: "我的下载") { openDestination(.downloaded) }
            quickCell(icon: "icloud.fill", title: "云盘") { openDestination(.cloud) }
            quickCell(icon: "calendar", title: "每日推荐") { openDestination(.daily) }
            quickCell(icon: "star", title: "我的收藏") { openDestination(.collections(.albums)) }
            quickCell(icon: "clock.fill", title: "最近播放") { openDestination(.recents) }
        }
    }

    private func quickCell(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.small) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundStyle(.primary)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                Text(title)
                    .font(Theme.Typography.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 92)
            .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var recentShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(Array(recentPlays.enumerated()), id: \.offset) { _, play in
                    Button {
                        player.play(tracks: recentPlays.map(\.song), source: .none, startAt: play.song, context: .recents)
                    } label: {
                        recentCard(track: play.song)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func recentCard(track: Track) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(256))
                .frame(width: 104, height: 104)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
            Text(track.name)
                .font(Theme.Typography.cardTitle)
                .lineLimit(1)
            Text(track.artistNames)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 104, alignment: .leading)
    }

    private func loadRecents() async {
        isLoadingRecents = true
        defer { isLoadingRecents = false }
        guard account.hasAuthCookie else { recentPlays = []; return }
        // QQ has no recent-plays endpoint, same as RecentsView: leave the
        // shelf hidden instead of showing an empty one.
        guard MusicProviderContext.shared.current != .qq else { recentPlays = []; return }
        let plays = (try? await MusicAPI.recentSongs()) ?? []
        guard !Task.isCancelled else { return }
        recentPlays = Array(plays.prefix(10))
    }

    private func createdPlaylistList(_ playlists: [PlaylistSummary]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(playlists.enumerated()), id: \.element.id) { index, playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    HStack(spacing: Theme.Spacing.small) {
                        CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(playlist.name)
                                .font(Theme.Typography.secondary)
                                .lineLimit(1)
                            Text("\(playlist.trackCount) 首")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, Theme.Spacing.small)
                }
                .buttonStyle(.plain)
                if index < playlists.count - 1 {
                    Divider()
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func playlistShelf(_ playlists: [PlaylistSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(playlists) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id)) {
                        CoverCardBody(
                            coverURL: playlist.coverURL?.resizedImageURL(384),
                            title: playlist.name,
                            playCount: playlist.playCount
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func albumShelf(_ albums: [AlbumSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(albums) { album in
                    NavigationLink(value: Destination.album(album.id)) {
                        CoverCardBody(
                            coverURL: album.picUrl?.resizedImageURL(384),
                            title: album.name,
                            subtitle: album.artistName
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistShelf(_ artists: [ArtistSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(artists) { artist in
                    NavigationLink(value: Destination.artist(artist.id)) {
                        VStack(spacing: Theme.Spacing.small) {
                            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                                .frame(width: 100, height: 100)
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                            Text(artist.name)
                                .font(Theme.Typography.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .frame(width: 100)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }
}

/// One library section as a full list page (created / subscribed playlists).
struct LibrarySectionView: View {
    let section: LibrarySection

    @EnvironmentObject private var account: AccountStore

    private var playlists: [PlaylistSummary] {
        switch section {
        case .createdPlaylists: return account.createdPlaylists
        case .subscribedPlaylists: return account.subscribedPlaylists
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                if playlists.isEmpty {
                    Text(section == .createdPlaylists ? String(localized: "还没有创建歌单") : String(localized: "暂无收藏歌单"))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, Theme.Layout.emptyStateInset)
                } else {
                    ForEach(playlists) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) {
                            HStack(spacing: Theme.Spacing.small) {
                                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(playlist.name)
                                        .font(Theme.Typography.secondary)
                                        .lineLimit(1)
                                    Text("\(playlist.trackCount) 首")
                                        .font(Theme.Typography.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, Theme.Spacing.small)
                        }
                        .buttonStyle(.plain)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Spacing.component)
        }
        .navigationTitle(section == .createdPlaylists ? String(localized: "创建的歌单") : String(localized: "收藏的歌单"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

#endif
