import SwiftUI

extension Notification.Name {
    static let showDownloadedMusic = Notification.Name("Kumone.showDownloadedMusic")
}

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenDestinationKey: EnvironmentKey {
    static let defaultValue: (Destination) -> Void = { _ in }
}

private struct ReplaceDestinationKey: EnvironmentKey {
    static let defaultValue: (Destination) -> Void = { _ in }
}

private struct PresentSettingsSheetKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openLogin: () -> Void {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    /// iOS: presents the Settings sheet from the app's root view. A sheet
    /// presented from inside a tab is re-hosted when the tab view updates,
    /// which reset its navigation (a pushed page popped back to the root).
    var presentSettingsSheet: () -> Void {
        get { self[PresentSettingsSheetKey.self] }
        set { self[PresentSettingsSheetKey.self] = newValue }
    }

    var openDestination: (Destination) -> Void {
        get { self[OpenDestinationKey.self] }
        set { self[OpenDestinationKey.self] = newValue }
    }

    /// Replaces the top destination on the current stack, in place:
    /// platform switching (Phase 4, N7) swaps the page without
    /// adding a history entry, so Back returns to where the listener
    /// came from, not to the same page on the old platform. Appends
    /// when the stack is empty.
    var replaceDestination: (Destination) -> Void {
        get { self[ReplaceDestinationKey.self] }
        set { self[ReplaceDestinationKey.self] = newValue }
    }
}

struct PlayerChromeModifier: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    let geometry: MainColumnGeometry

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                MainColumnPlayerBar(geometry: geometry)
            }
            .overlay(alignment: .trailing) {
                rightPanel
            }
            .animation(AppAnimation.spring, value: player.activePanel)
    }

    @ViewBuilder
    private var rightPanel: some View {
        if let panel = player.activePanel {
            Group {
                switch panel {
                case .lyrics:
                    LyricsPanel()
                case .queue:
                    QueuePanel()
                }
            }
            .padding(.top, Theme.Spacing.control)
            .padding(.bottom, Theme.Layout.playerChromeClearance + Theme.Spacing.small)
            .padding(.trailing, Theme.Spacing.component)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }
}

private struct MainColumnPlayerBar: View {
    @ObservedObject var geometry: MainColumnGeometry

    var body: some View {
        PlayerBar().frame(width: geometry.layout.width)
    }
}

enum SidebarItem: Hashable {
    case downloaded
    case home
    case explore
    case fm
    case search
    case likedSongs
    case daily
    case recents
    case collections
    case cloud
    /// Smart playlists (Phase 5): device-local, no login needed.
    case smartPlaylists
    case playlist(Int)
}

enum Destination: Hashable {
    case downloaded, downloadTasks
    /// Detail pages carry their platform (Phase 4, N7; playlist joins
    /// in Phase 5): a page switched to another platform in place loads
    /// that platform's data, not the current account's. Nil = the current
    /// platform (every link that does not switch).
    case playlist(Int, MusicProvider?)
    case radarPlaylist(Int)
    case album(Int, MusicProvider?)
    case artist(Int, MusicProvider?)
    case artistSection(Int, ArtistSection, MusicProvider?)
    case librarySection(LibrarySection)
    case daily
    case likedSongs
    case toplists
    /// Aggregate home section pages (Phase 6, N3).
    case aggregateHomeSection(AggregateHomeSection)
    /// One merged explore category (Phase 6, N5).
    case exploreCategory(String)
    /// All platforms' charts, one section per platform (Phase 6, N5).
    case aggregateToplists
    case trending([Track])
    case recents
    case collections(CollectionTab)
    case cloud
    case localMusic
    case search(String)
    /// Smart playlists (Phase 5): the list, and one playlist's detail.
    case smartPlaylists
    case smartPlaylist(UUID)
}

/// One 我的 page section as a full list page.
enum LibrarySection: String, Hashable {
    case createdPlaylists
    case subscribedPlaylists
}

extension Array where Element == Destination {
    mutating func appendIfNotCurrent(_ destination: Destination) {
        guard last != destination else { return }
        append(destination)
    }
}

/// Registers all shared navigation destinations on a stack.
struct DestinationsModifier: ViewModifier {
    #if os(iOS)
    @ObservedObject private var wallpaperLoader = WallpaperImageLoader.shared
    #endif

    func body(content: Content) -> some View {
        content.navigationDestination(for: Destination.self) { destination in
            Group {
                switch destination {
                case .downloaded:
                    DownloadedMusicView()
                case .downloadTasks:
                    DownloadTasksView()
                case .playlist(let id, let provider):
                    PlaylistDetailView(playlistID: id, pageProvider: provider)
                case .radarPlaylist(let id):
                    PlaylistDetailView(playlistID: id, recommendationContext: .radar)
                case .album(let id, let provider):
                    AlbumDetailView(albumID: id, pageProvider: provider)
                case .artist(let id, let provider):
                    ArtistDetailView(artistID: id, pageProvider: provider)
                case .artistSection(let id, let section, let provider):
                    ArtistSectionView(artistID: id, section: section, pageProvider: provider)
                case .librarySection(let section):
                    LibrarySectionView(section: section)
                case .daily:
                    DailySongsView()
                case .likedSongs:
                    // Merged liked page (Phase 5, N10): every enabled
                    // platform's liked list in one place. The old
                    // single-platform list stays reachable from the
                    // 创建的歌单 rows.
                    if AggregateMode.shared.providers.isEmpty {
                        VStack(spacing: Theme.Spacing.component) {
                            Image(systemName: "heart.circle")
                                .font(.system(size: 40))
                                .foregroundStyle(.tertiary)
                            Text("登录后查看你喜欢的音乐")
                                .font(Theme.Typography.cardTitle)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        LikedSongsView()
                    }
                case .toplists:
                    ToplistsView()
                case .aggregateHomeSection(let section):
                    switch section {
                    case .daily(let provider):
                        AggregateDailyPage(provider: provider)
                    case .songs:
                        AggregateSongsPage(section: section)
                    case .playlists:
                        AggregatePlaylistsPage(section: section)
                    case .albums(let provider):
                        AggregateAlbumsPage(provider: provider)
                    case .artists(let provider):
                        AggregateArtistsPage(provider: provider)
                    }
                case .exploreCategory(let title):
                    AggregateExploreCategoryPage(title: title)
                case .aggregateToplists:
                    AggregateToplistsPage()
                case .trending(let tracks):
                    TrendingSongsView(tracks: tracks)
                case .recents:
                    RecentsView()
                case .collections(let tab):
                    CollectionsView(initialTab: tab)
                case .cloud:
                    CloudView()
                case .localMusic:
                    LocalMusicView()
                case .search(let query):
                    SearchView(query: query)
                case .smartPlaylists:
                    SmartPlaylistListView()
                case .smartPlaylist(let id):
                    SmartPlaylistDetailView(playlistID: id)
                }
            }
            .playerContentInset()
            // The entry this page was pushed as, so it can offer its
            // queue to landscape Cover Flow (Phase 9, N11) under the
            // same destination the row is keyed by.
            .environment(\.coverFlowDestination, destination)
            #if os(iOS)
            // Wallpaper is a background layer only (see tabStack): before
            // this, pushed pages kept the system background, so only the
            // tab roots showed the photo (chen 2026-12-02: some pages had
            // no wallpaper at all). Detail pages keep their own artwork
            // background on top of this layer.
            .background { WallpaperBackgroundView(image: wallpaperLoader.image) }
            #endif
            #if os(macOS)
            // The main window draws navigation beside the detail title
            // (`PageNavigationBand`), keeping the sidebar toggle fixed.
            .navigationBarBackButtonHidden(true)
            #endif
        }
    }
}

extension View {
    func playerChrome(geometry: MainColumnGeometry) -> some View {
        modifier(PlayerChromeModifier(geometry: geometry))
    }

    /// Pages clear the floating player bar with an explicit trailing
    /// `PlayerClearanceSpacer` in their scroll content; safeAreaPadding
    /// proved unreliable inside navigation stacks (#12).
    func playerContentInset() -> some View {
        self
    }

    func appDestinations() -> some View {
        modifier(DestinationsModifier())
    }

    /// iOS 17+ scroll anchoring, gated for the iOS 16 deployment target.
    /// `scrollTargetLayout` marks a scroll view's content as providing
    /// scroll targets; `scrollPosition(id:)` pins the target at the top
    /// of the visible area instead of restoring a stale absolute
    /// contentOffset. Pop-back jump (chen's video, 2026-12-03): after
    /// popping from a detail page, a list first lands ~118pt too far down
    /// and ~0.3s later snaps back to the exact pre-push offset, because
    /// the system restores the offset while the TabView / NavigationStack
    /// chrome is still settling. Anchoring to content (a row id) makes
    /// the offset follow the rows. Below iOS 17 both are no-ops and the
    /// page keeps the system's offset restoration.
    @ViewBuilder
    func scrollTargetLayoutIfAvailable() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            self.scrollTargetLayout()
        } else {
            self
        }
    }

    @ViewBuilder
    func scrollPositionIfAvailable<ID: Hashable>(id: Binding<ID?>) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            self.scrollPosition(id: id)
        } else {
            self
        }
    }
}

/// Trailing spacer for scrollable pages so the last row clears the
/// floating player bar.
struct PlayerClearanceSpacer: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            // On iOS 26+, the native TabView bottom accessory automatically
            // expands the content safe area insets; keep only the breathing margin.
            Color.clear.frame(height: Theme.Layout.scrollBreathingMargin)
        } else {
            // On iOS < 26, customTabInterface floats above content and requires
            // explicit bottom clearance.
            Color.clear.frame(
                height: player.hasCurrentTrack
                    ? Theme.Layout.FloatingChrome.fullChromeClearance
                    : Theme.Layout.FloatingChrome.tabBarClearance
            )
        }
        #else
        Color.clear.frame(
            height: Theme.Layout.playerChromeClearance + Theme.Layout.scrollBreathingMargin
        )
        #endif
    }
}
