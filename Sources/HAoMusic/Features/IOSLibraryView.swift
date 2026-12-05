import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
// MARK: - iOS Library View

/// 我的-page section gap comes from the shared
/// `Theme.Layout.sectionSpacing` (28pt iOS / 34pt macOS), like
/// home / Explore.

/// 我的 page: a large glass profile card on top, then quick-access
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
    @ObservedObject private var smartPlaylists = SmartPlaylistStore.shared
    /// Aggregate browsing (Phase 5, N2): the merged library. Off = the
    /// current platform only, exactly as before.
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var collections = AggregateCollections()
    /// The local recents store the shelf reads directly in local mode.
    @ObservedObject private var localHistory = LocalPlaybackHistory.shared
    /// Which recents source the shelf shows (local by default).
    @ObservedObject private var recentsSource = RecentsSource.shared
    @EnvironmentObject private var settings: SettingsManager
    @State private var editingSmartPlaylistDraft: SmartPlaylist?

    /// Scroll position for the root ScrollView (pop-back jump, chen's
    /// video 2026-12-03 20:46): returning from a playlist detail in the
    /// embedded 创建的歌单 section, the whole 我的 page first landed
    /// ~118pt too far down and ~0.3s later snapped back. SwiftUI's
    /// `.scrollPosition` anchor (build 5/6) did not hold it on device,
    /// and Kumone / Coda keep their library position at the UIKit
    /// level instead — Coda with a probe that saves the UIScrollView's
    /// contentOffset and restores it. This keeper does the same for
    /// this page: the probe watches the real scroll view and puts the
    /// offset back (without animation) when the page comes back.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()
    private let player = PlayerService.shared

    /// The liked list first, then the user's own playlists (the
    /// phoneCreatedPlaylists).
    private var phoneCreatedPlaylists: [PlaylistSummary] {
        guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
        return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
    }

    var body: some View {
        ScrollView {
            // One spacing rule, like home / Explore (W4): 28pt between
            // sections, 10pt between a section header and its content
            // (each header + content pair is wrapped in its own VStack).
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                // Big title, no avatar: the profile card below already
                // carries the 72pt avatar (see PageTitleHeader). The
                // title keeps its height — the row top is the title top,
                // avatar or not.
                // The settings gear lives in the title row, not the nav
                // bar: a toolbar item keeps a 44pt navigation bar alive,
                // which held this whole page ~53pt below home / Explore
                // (measured 2026-12-01 on build9: home greeting top 82,
                // 我的 title top 140 — home has no title and no toolbar
                // items, so its bar is gone and its content starts right
                // under the status bar). With nothing in the bar, it
                // collapses the same way here and the title lands at the
                // same height as the other pages; everything below it
                // follows, since it is all one ScrollView. The gear is a
                // 56pt glass circle, the same spot and size as the avatar
                // on the other pages, with the avatar's 0.08 ring.
                HStack(alignment: .top, spacing: Theme.Spacing.component) {
                    PageTitleHeader(title: "我的", showAvatar: false)
                    Button {
                        presentSettingsSheet()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 22))
                            .frame(width: 56, height: 56)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                    }
                    .accessibilityLabel("设置")
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Layout.pageTopPadding)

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

                // Aggregate browsing (Phase 5, N2): one switch for the
                // whole library — merged collections, per-platform
                // playlist groups. Per-platform homes stay as they are.
                if mode.providers.count > 1 {
                    Picker("音乐库", selection: $mode.isAggregateBrowsing) {
                        Text("当前平台").tag(false)
                        Text("全部平台").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, Theme.Layout.contentInset)
                }

                if showsRecentsSection {
                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        // No trailing closure with largeTitle: the action
                        // must be explicit (see the W1 memberwise-init lesson).
                        SectionHeader(title: "最近播放", action: { openDestination(.recents) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)

                        if displayedRecentsLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Theme.Spacing.section)
                        } else if displayedRecents.isEmpty {
                            ShelfEmptyRow(title: "暂无播放记录")
                        } else {
                            recentShelf
                        }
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

                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        HStack {
                            SectionHeader(title: "创建的歌单", action: { openDestination(.librarySection(.createdPlaylists)) }, largeTitle: true)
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

                        if mode.isAggregateBrowsing {
                            ForEach(mode.providers, id: \.self) { provider in
                                let lists = mode.createdPlaylists(of: provider)
                                if !lists.isEmpty {
                                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                                        Text(provider.name)
                                            .font(Theme.Typography.secondary)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, Theme.Layout.contentInset)
                                        createdPlaylistList(lists, provider: provider)
                                    }
                                }
                            }
                            if mode.providers.allSatisfy({ mode.createdPlaylists(of: $0).isEmpty }) {
                                ShelfEmptyRow(title: "还没有创建歌单")
                            }
                        } else if phoneCreatedPlaylists.isEmpty {
                            ShelfEmptyRow(title: "还没有创建歌单")
                        } else {
                            createdPlaylistList(phoneCreatedPlaylists)
                        }
                    }

                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        SectionHeader(title: "收藏的歌单", action: { openDestination(.librarySection(.subscribedPlaylists)) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                        if mode.isAggregateBrowsing {
                            ForEach(mode.providers, id: \.self) { provider in
                                let lists = mode.subscribedPlaylists(of: provider)
                                if !lists.isEmpty {
                                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                                        Text(provider.name)
                                            .font(Theme.Typography.secondary)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, Theme.Layout.contentInset)
                                        playlistShelf(lists, provider: provider)
                                    }
                                }
                            }
                            if mode.providers.allSatisfy({ mode.subscribedPlaylists(of: $0).isEmpty }) {
                                ShelfEmptyRow(title: "暂无收藏歌单")
                            }
                        } else if account.subscribedPlaylists.isEmpty {
                            ShelfEmptyRow(title: "暂无收藏歌单")
                        } else {
                            playlistShelf(account.subscribedPlaylists)
                        }
                    }

                    // Smart playlists (Phase 5): device-local rule sets,
                    // shown whether or not the user is logged in.
                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        HStack {
                            SectionHeader(title: "智能歌单", action: { openDestination(.smartPlaylists) }, largeTitle: true)
                            Spacer()
                            Button {
                                editingSmartPlaylistDraft = SmartPlaylist(name: "", rules: [])
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 17, weight: .semibold))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("新建智能歌单")
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)

                        if smartPlaylists.playlists.isEmpty {
                            ShelfEmptyRow(title: "还没有智能歌单")
                        } else {
                            smartPlaylistList(SmartPlaylist.sorted(smartPlaylists.playlists, by: settings.smartPlaylistSort, matches: smartPlaylists.matches))
                        }
                    }

                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        SectionHeader(title: "收藏的专辑", action: { openDestination(.collections(.albums)) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                        if mode.isAggregateBrowsing {
                            if collections.albums.isEmpty {
                                ShelfEmptyRow(title: "还没有收藏专辑")
                            } else {
                                aggregateAlbumShelf(collections.albums)
                            }
                        } else if account.likedAlbums.isEmpty {
                            ShelfEmptyRow(title: "还没有收藏专辑")
                        } else {
                            albumShelf(account.likedAlbums)
                        }
                    }

                    VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                        SectionHeader(title: "收藏的歌手", action: { openDestination(.collections(.artists)) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                        if mode.isAggregateBrowsing {
                            if collections.artists.isEmpty {
                                ShelfEmptyRow(title: "还没有收藏歌手")
                            } else {
                                aggregateArtistShelf(collections.artists)
                            }
                        } else if account.likedArtists.isEmpty {
                            ShelfEmptyRow(title: "还没有收藏歌手")
                        } else {
                            artistShelf(account.likedArtists)
                        }
                    }
                }

                if account.isLoggedIn {
                    Button(role: .destructive) { logout() } label: {
                        Text("退出登录")
                            .font(Theme.Typography.body.weight(.medium))
                            .foregroundStyle(Theme.destructiveText)
                            .frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, Theme.Layout.contentInset)
                }

                PlayerClearanceSpacer()
            }
            // Same bottom breathing as the home page (contentInset − 8
            // below the clearance spacer).
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        .task(id: "\(account.provider.rawValue)-\(recentsSource.effectiveKind(for: account.provider))") {
            await smartPlaylists.refresh()
            await loadRecents()
        }
        .task(id: mode.isAggregateBrowsing) {
            if mode.isAggregateBrowsing {
                await mode.refresh()
                await collections.refresh()
            }
        }
        .onChange(of: mode.browsingProviders) { _, _ in
            // A platform was enabled/disabled in settings while this page
            // was open: reload the aggregate data.
            if mode.isAggregateBrowsing {
                Task { await mode.refresh(); await collections.refresh() }
            }
        }
        .onReceive(localHistory.$records) { _ in
            // A new local record also refreshes the smart-playlist
            // "最近播放" rule, so it matches the shelf without waiting
            // for the next visit to this page.
            if recentsSource.effectiveKind(for: account.provider) == .local {
                smartPlaylists.applyRecents(localRecentPlays)
            }
        }
        // No system title on iOS: the 34pt in-content title above is the
        // page title (same as home — the small nav title plus the big
        // in-content title showed the name twice at rest). macOS keeps
        // the title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("我的")
        #endif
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
        .sheet(item: $editingSmartPlaylistDraft) { draft in
            SmartPlaylistEditor(playlist: draft, isNew: smartPlaylists.playlist(id: draft.id) == nil) { saved in
                smartPlaylists.savePlaylist(saved)
            } onDelete: {
                if smartPlaylists.playlist(id: draft.id) != nil {
                    smartPlaylists.deletePlaylist(draft)
                }
            }
        }
    }

    private func profileCard(profile: UserProfile) -> some View {
        HStack(spacing: Theme.Spacing.component) {
            Button { presentSettingsSheet() } label: {
                HStack(spacing: Theme.Spacing.component) {
                    if let avatarURL = profile.avatarUrl {
                        CachedAsyncImage(url: avatarURL.resizedImageURL(256))
                            .frame(width: 72, height: 72)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 72))
                            .foregroundStyle(.tertiary)
                    }
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(profile.nickname)
                            .font(Theme.Typography.detailTitle)
                            .lineLimit(1)
                        Text("\(account.provider.name) · \(account.userPlaylists.count) 个歌单")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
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
                    .font(Theme.Typography.sectionTitle)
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
        .padding(.vertical, Theme.Spacing.component)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    private func statCell(icon: String, title: String, count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.tight) {
                Image(systemName: icon)
                    .font(Theme.Typography.body.weight(.medium))
                Text(title)
                    .font(Theme.Typography.body.weight(.medium))
                Text("\(count)")
                    .font(Theme.Typography.body.weight(.bold))
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: 56)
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
            // One icon family: every quick entry uses the outline variant.
            // The grid mixed filled and outline symbols (download / cloud /
            // clock were `.fill`), which read as two different icon sets at
            // 26pt on the same row (review 2026-12-05).
            quickCell(icon: "music.note", title: "本地音乐") { openDestination(.localMusic) }
            quickCell(icon: "arrow.down.circle", title: "我的下载") { openDestination(.downloaded) }
            quickCell(icon: "icloud", title: "云盘") { openDestination(.cloud) }
            quickCell(icon: "calendar", title: "每日推荐") { openDestination(.daily) }
            quickCell(icon: "star", title: "我的收藏") { openDestination(.collections(.albums)) }
            quickCell(icon: "clock", title: "最近播放") { openDestination(.recents) }
        }
    }

    private func quickCell(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.control) {
                Image(systemName: icon)
                    .font(.system(size: 26))
                    .foregroundStyle(.primary)
                    .frame(width: 60, height: 60)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                Text(title)
                    .font(Theme.Typography.body.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 108)
            .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var recentShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(Array(displayedRecents.enumerated()), id: \.offset) { _, play in
                    Button {
                        player.play(tracks: displayedRecents.map(\.song), source: .none, startAt: play.song, context: .recents)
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
                .frame(width: 128, height: 128)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
            Text(track.name)
                .font(Theme.Typography.homeCardTitle)
                .lineLimit(1)
            Text(track.artistNames)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 128, alignment: .leading)
    }

    /// Local mode needs no login and no endpoint, so the section shows
    /// always (signed out and on QQ included); cloud mode keeps the
    /// old gate.
    private var showsRecentsSection: Bool {
        if recentsSource.effectiveKind(for: MusicProviderContext.shared.current) == .local { return true }
        return account.hasAuthCookie && MusicProviderContext.shared.current != .qq
    }

    /// The rows the shelf shows: the local store in local mode, the
    /// cloud fetch in cloud mode.
    private var displayedRecents: [RecentPlay] {
        if recentsSource.effectiveKind(for: MusicProviderContext.shared.current) == .local {
            return Array(localHistory.records.prefix(10).map {
                RecentPlay(song: $0.song, playedAt: $0.playedAt)
            })
        }
        return recentPlays
    }

    /// The local store loads synchronously, so local mode never shows
    /// the spinner.
    private var displayedRecentsLoading: Bool {
        recentsSource.effectiveKind(for: MusicProviderContext.shared.current) == .local ? false : isLoadingRecents
    }

    /// The full local list, for the smart-playlist "最近播放" rule.
    private var localRecentPlays: [RecentPlay] {
        localHistory.records.map { RecentPlay(song: $0.song, playedAt: $0.playedAt) }
    }

    private func loadRecents() async {
        // Local mode: the shelf reads the store directly (see
        // displayedRecents), so there is nothing to fetch. The only
        // work here is feeding the smart-playlist "最近播放" rule the
        // same records the shelf shows.
        if recentsSource.effectiveKind(for: MusicProviderContext.shared.current) == .local {
            smartPlaylists.applyRecents(localRecentPlays)
            isLoadingRecents = false
            return
        }
        // Only show the spinner on the first load (no data yet). On every
        // later return to this page, keep the existing shelf on screen
        // while the list refreshes in the background — tearing it down to
        // a ProgressView and rebuilding it collapsed the section, shifted
        // the whole page, and made every cover visibly reload. A failed
        // fetch keeps the old data instead of clearing it to an empty row.
        let firstLoad = recentPlays.isEmpty
        if firstLoad { isLoadingRecents = true }
        defer { isLoadingRecents = false }
        guard account.hasAuthCookie else { recentPlays = []; return }
        // QQ has no recent-plays endpoint, same as RecentsView: leave the
        // shelf hidden instead of showing an empty one.
        guard MusicProviderContext.shared.current != .qq else { recentPlays = []; return }
        guard let plays = try? await MusicAPI.recentSongs() else { return }
        guard !Task.isCancelled else { return }
        recentPlays = Array(plays.prefix(10))
        // The smart-playlist store merges the full list into its
        // candidates, so "最近播放" rules can match.
        smartPlaylists.applyRecents(plays)
    }

    private func createdPlaylistList(_ playlists: [PlaylistSummary], provider: MusicProvider? = nil) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(playlists.enumerated()), id: \.element.id) { index, playlist in
                NavigationLink(value: Destination.playlist(playlist.id, provider)) {
                    HStack(spacing: Theme.Spacing.small) {
                        CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(playlist.name)
                                .font(Theme.Typography.trackTitle)
                                .lineLimit(1)
                            Text("\(playlist.trackCount) 首")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, Theme.Spacing.control)
                }
                .buttonStyle(.plain)
                if index < playlists.count - 1 {
                    Divider()
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// Smart-playlist rows: same 56pt row shape as `createdPlaylistList`,
    /// but a rule set has no cover art — a 56pt accent-tinted tile with
    /// the smart-playlist glyph instead.
    private func smartPlaylistList(_ playlists: [SmartPlaylist]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(playlists.enumerated()), id: \.element.id) { index, playlist in
                NavigationLink(value: Destination.smartPlaylist(playlist.id)) {
                    HStack(spacing: Theme.Spacing.small) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 24))
                            .foregroundStyle(Theme.accentText)
                            .frame(width: 56, height: 56)
                            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(playlist.name)
                                .font(Theme.Typography.trackTitle)
                                .lineLimit(1)
                            Text("\(playlist.summary) · \(smartPlaylists.matches[playlist.id]?.count ?? 0) 首")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, Theme.Spacing.control)
                }
                .buttonStyle(.plain)
                if index < playlists.count - 1 {
                    Divider()
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func playlistShelf(_ playlists: [PlaylistSummary], provider: MusicProvider? = nil) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(playlists) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id, provider)) {
                        CoverCardBody(
                            coverURL: playlist.coverURL?.resizedImageURL(384),
                            title: playlist.name,
                            playCount: playlist.playCount,
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                            titleFont: Theme.Typography.homeCardTitle
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .frame(height: Theme.Layout.coverShelfHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// Merged album shelf (aggregate browsing): one card per album across
    /// platforms, linked under its lead provider, with every platform that
    /// has it in the subtitle — provenance stays visible.
    private func aggregateAlbumShelf(_ albums: [CollectedItem<AlbumSummary>]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(albums) { collected in
                    let album = collected.item
                    NavigationLink(value: Destination.album(album.id, collected.hits.first?.provider)) {
                        CoverCardBody(
                            coverURL: album.picUrl?.resizedImageURL(384),
                            title: album.name,
                            subtitle: [album.artistName, collected.platforms.map(\.shortName).joined(separator: "/")]
                                .filter { !$0.isEmpty }.joined(separator: " · "),
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                            titleFont: Theme.Typography.homeCardTitle
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .frame(height: Theme.Layout.coverShelfHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// Merged artist shelf (aggregate browsing): same shape as `artistShelf`,
    /// linked under the lead provider, with the platforms under the name.
    private func aggregateArtistShelf(_ artists: [CollectedItem<ArtistSummary>]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(artists) { collected in
                    let artist = collected.item
                    NavigationLink(value: Destination.artist(artist.id, collected.hits.first?.provider)) {
                        VStack(spacing: 10) {
                            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                                .frame(width: 128, height: 128)
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                            Text(artist.name)
                                .font(Theme.Typography.artistName)
                                .lineLimit(1)
                            Text(collected.platforms.map(\.shortName).joined(separator: "/"))
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: 140)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .frame(height: Theme.Layout.artistShelfHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func albumShelf(_ albums: [AlbumSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(albums) { album in
                    NavigationLink(value: Destination.album(album.id, nil)) {
                        CoverCardBody(
                            coverURL: album.picUrl?.resizedImageURL(384),
                            title: album.name,
                            subtitle: album.artistName,
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                            titleFont: Theme.Typography.homeCardTitle
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .frame(height: Theme.Layout.coverShelfHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistShelf(_ artists: [ArtistSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(artists) { artist in
                    NavigationLink(value: Destination.artist(artist.id, nil)) {
                        // Same cell as the search / similar-artist shelves
                        // (128pt circle, 10pt stack gap, 15pt name).
                        VStack(spacing: 10) {
                            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                                .frame(width: 128, height: 128)
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                            Text(artist.name)
                                .font(Theme.Typography.artistName)
                                .lineLimit(1)
                        }
                        .frame(width: 140)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .frame(height: Theme.Layout.artistShelfHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }
}

/// One library section as a full list page (created / subscribed playlists).
struct LibrarySectionView: View {
    let section: LibrarySection

    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared

    /// Scroll position for the root ScrollView (pop-back jump, chen's
    /// video, 2026-12-03): after popping from a playlist detail, the
    /// list first landed ~118pt too far down and ~0.3s later snapped
    /// back. The `.scrollPosition` anchor (build 3) did not hold on
    /// device, so the page keeps its offset at the UIKit level instead
    /// — see ScrollOffsetKeeper. Own keeper; the IOSLibraryView root
    /// above has its own.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()

    private var playlists: [PlaylistSummary] {
        switch section {
        case .createdPlaylists: return account.createdPlaylists
        case .subscribedPlaylists: return account.subscribedPlaylists
        }
    }

    /// Per-provider groups (aggregate browsing), in the user's order.
    private var groupedPlaylists: [(provider: MusicProvider, playlists: [PlaylistSummary])] {
        mode.providers.compactMap { provider in
            let lists = section == .createdPlaylists
                ? mode.createdPlaylists(of: provider)
                : mode.subscribedPlaylists(of: provider)
            return lists.isEmpty ? nil : (provider, lists)
        }
    }

    private var sectionTitle: String {
        section == .createdPlaylists ? String(localized: "创建的歌单") : String(localized: "收藏的歌单")
    }

    var body: some View {
        ScrollView {
            // Same list rows as the embedded created-playlist list
            // (56pt artwork, 12pt vertical padding, dividers between
            // rows), on the same 24pt line as every other page.
            VStack(alignment: .leading, spacing: 0) {
                // Top breathing is a spacer, not padding.
                Color.clear
                    .frame(height: Theme.Layout.pageTopPadding)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader). Bottom 16pt + the first row's 12pt
                // vertical padding = the 28pt section gap; the empty state
                // keeps its own 40pt top breathing below it.
                PageTitleHeader(title: sectionTitle)
                    .padding(.bottom, Theme.Layout.sectionSpacing - Theme.Spacing.control)

                if mode.isAggregateBrowsing {
                    if groupedPlaylists.isEmpty {
                        Text(section == .createdPlaylists ? String(localized: "还没有创建歌单") : String(localized: "暂无收藏歌单"))
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, Theme.Layout.emptyStateInset)
                    } else {
                        ForEach(groupedPlaylists, id: \.provider) { group in
                            Text(group.provider.name)
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .padding(.top, Theme.Spacing.component)
                            ForEach(Array(group.playlists.enumerated()), id: \.element.id) { index, playlist in
                                sectionPlaylistRow(playlist, provider: group.provider)
                                if index < group.playlists.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                } else if playlists.isEmpty {
                    Text(section == .createdPlaylists ? String(localized: "还没有创建歌单") : String(localized: "暂无收藏歌单"))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, Theme.Layout.emptyStateInset)
                } else {
                    ForEach(Array(playlists.enumerated()), id: \.element.id) { index, playlist in
                        NavigationLink(value: Destination.playlist(playlist.id, nil)) {
                            HStack(spacing: Theme.Spacing.small) {
                                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(playlist.name)
                                        .font(Theme.Typography.trackTitle)
                                        .lineLimit(1)
                                    Text("\(playlist.trackCount) 首")
                                        .font(Theme.Typography.secondary)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, Theme.Spacing.control)
                        }
                        .buttonStyle(.plain)
                        if index < playlists.count - 1 {
                            Divider()
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
            .scrollOffsetKeeping(keeper: offsetKeeper)
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle(sectionTitle)
        #endif
        .task {
            if mode.isAggregateBrowsing {
                await mode.refresh()
            }
        }
    }

    /// One playlist row (aggregate browsing): same 56pt row shape as the
    /// single-platform list above, linked under its platform.
    private func sectionPlaylistRow(_ playlist: PlaylistSummary, provider: MusicProvider) -> some View {
        NavigationLink(value: Destination.playlist(playlist.id, provider)) {
            HStack(spacing: Theme.Spacing.small) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 1) {
                    Text(playlist.name)
                        .font(Theme.Typography.trackTitle)
                        .lineLimit(1)
                    Text("\(playlist.trackCount) 首")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.vertical, Theme.Spacing.control)
        }
        .buttonStyle(.plain)
    }
}

#endif
