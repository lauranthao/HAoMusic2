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

    /// Tabs that have been mounted at least once. On iOS 26 and below the
    /// custom tab interface used to mount all five pages at launch, so
    /// every page's `.task` fired its network loads at once. A tab is
    /// only built the first time it is selected; after that it stays
    /// mounted, so its state (scroll position, loaded content) survives
    /// tab switches exactly as before.
    @State private var mountedTabs: Set<IOSTab> = [.home]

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
                // The launch load counts as a refresh: start() restores the
                // download catalog and bootstrap() ends in a full library
                // refresh, so stamp the throttle here — otherwise the first
                // .active change after launch rescans downloads and
                // playlists a second time within seconds.
                lastForegroundRefresh = Date()
                wallpaperLoader.refresh()
                // start() and bootstrap() run in parallel: neither depends
                // on the other (bootstrap never touches the download
                // restore; start() is re-entrant through its restoration
                // guard), and the old serial order only lengthened the
                // time until 首页 / 我的 data was ready — the first frame
                // was never blocked by either. Both are @MainActor, so
                // the overlap happens at their I/O suspension points
                // (disk restore vs cookie / profile / library fetches).
                async let downloadStart: Void = DownloadManager.shared.start()
                async let accountBootstrap: Void = account.bootstrap()
                await downloadStart
                await accountBootstrap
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
                SettingsSheet()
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
                // Lazy mount: only the selected tab, plus any tab visited
                // before, is in the hierarchy. A tab's `.task` modifiers
                // therefore only fire once the user actually opens it —
                // launch no longer fires Home + Explore + FM + Search +
                // 我的 loads simultaneously. iOS 26 uses the system
                // TabView's own lazy loading and is untouched.
                if mountedTabs.contains(.home) {
                    page(.home) { tabStack(.home) { HomeView() } }
                }
                if mountedTabs.contains(.explore) {
                    page(.explore) { tabStack(.explore) { ExploreView() } }
                }
                if mountedTabs.contains(.fm) {
                    page(.fm) { tabStack(.fm) { FMView() } }
                }
                if mountedTabs.contains(.search) {
                    page(.search) { tabStack(.search) { SearchView(query: "") } }
                }
                if mountedTabs.contains(.library) {
                    page(.library) { tabStack(.library) { IOSLibraryView(showLogin: $showLogin) } }
                }
            }
            .onChange(of: selectedTab) { tab in
                mountedTabs.insert(tab)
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
            // Tells the page whether its tab is selected: opacity-0 pages
            // stay mounted, so onAppear/onDisappear cannot tell HomeView
            // the tab is hidden — it uses this to skip the 最近播放
            // network refresh while behind another tab.
            .environment(\.isSelectedTab, selectedTab == tab)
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

#endif
