// Qishui home: listening modes + charts + radios. No PanelResource (plain
// @State + Task), no ListeningModeGrid/Tile/Icons (simple tiles with SF
// Symbols), no pending-scene tracking in PlayerService (local selected
// state only).
import SwiftUI

struct QishuiHomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @StateObject private var charts = HomeViewModel.qishui
    @StateObject private var discovery = HomeDiscoveryModel.shared
    @State private var scenes: [QishuiListeningScene] = []
    @State private var scenesFailed = false
    @State private var selectedMode: String?
    @State private var showingLogin = false

    /// Listening-mode tile size. (Local constants — no Theme token exists
    /// for tile size, same as HomeToplistsSection.maxChartCardWidth.)
    /// W1 enlarges them with the rest of the home cards: 104×76 → 120×88.
    private static let tileWidth: CGFloat = 120
    private static let tileHeight: CGFloat = 88
    /// SF Symbol size for the tile icon; no Theme icon-size token exists.
    private static let tileIconSize: CGFloat = 26

    /// No profile, or an empty nickname, means greeting only.
    private var displayName: String? {
        guard let nickname = account.profile?.nickname, !nickname.isEmpty else { return nil }
        return nickname
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                // Big greeting title + avatar, like home on every other
                // platform: the small nav "推荐" is gone on iOS (same
                // reason as HomeView — it duplicated the big title).
                HomeGreetingHeader(
                    greeting: HomeGreeting.text(),
                    displayName: displayName,
                    avatarURL: account.profile?.avatarUrl.flatMap { URL(string: $0) },
                    onPersonalTap: {
                        if account.isLoggedIn {
                            presentSettingsSheet()
                        } else {
                            showingLogin = true
                        }
                    }
                )
                .padding(.horizontal, Theme.Layout.contentInset)

                // Featured row from Qishui's own featured content: its
                // radios are playlists, so the top row is the radios as
                // featured cards. No Hero — Qishui has no `.playlists`
                // slot. Empty until the radios land: never a placeholder.
                if case .playlists(let lists) = discovery.contents[.radios] {
                    FeaturedCardsRow(playlists: lists,
                                     onPlay: { playPlaylist($0) },
                                     onOpen: { openDestination(.playlist($0)) })
                }

                listeningModes

                if !charts.toplists.isEmpty {
                    HomeToplistsSection(model: charts)
                }

                HomeDiscoverySections(model: discovery, provider: .qishui, isLoggedIn: account.isLoggedIn,
                                      onLogin: { showingLogin = true },
                                      playPlaylist: { playPlaylist($0) })
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.pageTopPadding)
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // No system title on iOS: the 34pt greeting above is the page
        // title (same as home). macOS keeps the title: the desktop band
        // reads it from the window title.
        #if os(macOS)
        .navigationTitle("推荐")
        #endif
        .task(id: account.sessionRevision) {
            await charts.load(loggedIn: account.isLoggedIn)
            await discovery.load(loggedIn: account.isLoggedIn)
            await loadScenes()
        }
        .sheet(isPresented: $showingLogin) {
            PlatformLoginSheet(provider: .qishui)
        }
    }

    /// Listening modes are personal feeds; the server rejects them without a session.
    private var listeningModes: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "听歌模式", largeTitle: true)
                .padding(.horizontal, Theme.Layout.contentInset)
            if !account.isLoggedIn {
                HomeLoginPrompt(title: "听歌模式",
                                message: "登录后使用",
                                onLogin: { showingLogin = true })
            } else if scenesFailed {
                ShelfErrorRow(message: String(localized: "网络连接失败")) { Task { await loadScenes() } }
            } else {
                sceneGrid
            }
        }
    }

    private var sceneGrid: some View {
        let items = scenes.isEmpty ? QishuiListeningScene.preferences : scenes
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.component) {
                ForEach(items) { scene in
                    Button {
                        selectedMode = scene.mode
                        player.playQishuiScene(scene)
                    } label: {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            Image(systemName: icon(for: scene.mode))
                                .font(.system(size: Self.tileIconSize, weight: .medium))
                                .foregroundStyle(selectedMode == scene.mode ? Theme.accent : .primary)
                            Text(scene.title)
                                .font(Theme.Typography.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .frame(width: Self.tileWidth, height: Self.tileHeight, alignment: .leading)
                        .padding(Theme.Spacing.control)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous)
                            .fill(.quaternary.opacity(selectedMode == scene.mode ? 0.9 : 0.5)))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous)
                            .strokeBorder(selectedMode == scene.mode ? Theme.accent.opacity(0.6) : .clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }

    private func icon(for mode: String) -> String {
        switch mode {
        case "familiar": return "heart.fill"
        case "fresh": return "sparkles"
        default: return "waveform"
        }
    }

    private func loadScenes() async {
        guard account.isLoggedIn else { return }
        do {
            scenes = try await QishuiMusicAPI.shared.listeningScenes()
            scenesFailed = false
        } catch {
            scenesFailed = true
        }
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await PlatformMusicAPI.shared.playlistDetail(id: id) else { return }
            let tracks = detail.playlist.tracks
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}
