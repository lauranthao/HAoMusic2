import SwiftUI

/// Cover-shelf row for 17pt card titles, matching the home shelves
/// (218pt iOS / 226pt macOS).
#if os(iOS)
private let detailCoverShelfHeight: CGFloat = 218
#else
private let detailCoverShelfHeight: CGFloat = 226
#endif

struct AlbumDetailView: View {
    let albumID: Int
    /// The platform this page shows (Phase 4, N7). Nil = the current
    /// platform. Set when the page was switched to another platform
    /// in place (its id is that platform's album id).
    var pageProvider: MusicProvider? = nil

    /// The platform whose data this page loads: the page provider
    /// when set, the current account's platform otherwise.
    private var effectiveProvider: MusicProvider {
        pageProvider ?? MusicProviderContext.shared.current
    }

    /// Whether the 收藏 button is usable on this page: the current
    /// account when this is a current-platform page, a saved account
    /// of the page's platform when switched (the write uses that
    /// platform's stored session — the cookie jar keeps every
    /// platform's cookies, so a switched-platform write works when
    /// the account is saved). Kugou has no album-subscribe endpoint,
    /// so its star stays off.
    private var canSaveOnPage: Bool {
        guard effectiveProvider != .kugou else { return false }
        if effectiveProvider == MusicProviderContext.shared.current {
            return account.isLoggedIn
        }
        return MusicAccountManager.shared.accounts.contains { $0.provider == effectiveProvider }
    }

    @State private var album: AlbumDetail?
    @State private var tracks: [Track] = []
    @State private var otherAlbums: [AlbumSummary] = []
    @State private var isSubscribed = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showFullDescription = false
    @State private var isSubscribing = false
    @State private var searchText = ""
    @State private var loadGeneration = 0
    @ObservedObject private var downloads = DownloadManager.shared

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.replaceDestination) private var replaceDestination
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isCompact: Bool {
        #if os(iOS)
        return LayoutSizeClass.isCompact(horizontal: horizontalSizeClass, vertical: verticalSizeClass,
                                         fallback: UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return false
        #endif
    }

    /// Only a collection with songs to show may replace the online page,
    /// otherwise an empty list would hide the error and its retry button.
    private var savedCollectionID: String? {
        let id = "album:\(albumID)"
        return downloads.downloadedSongs(in: id).isEmpty ? nil : id
    }

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else { onlineContent }
        }
        .task(id: "\(albumID):\(downloads.network.connected)") {
            if downloads.network.connected || savedCollectionID == nil { await load() }
        }
        .task(id: album?.id ?? 0) {
            // Platform matches are prepared 1 s after the page content
            // lands (not on appear): a fast push/pop never fires a
            // lookup, and the identity needs the loaded album.
            guard album != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            preparePlatforms()
        }
        .toolbar {
            if errorMessage != nil, downloads.network.connected, album != nil || savedCollectionID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }
        // Landscape Cover Flow (Phase 9, N11): the album's songs, in
        // the order the page shows them.
        .phoneCoverFlow(title: album?.name ?? String(localized: "专辑"), tracks: displayedTracks,
                        isLoading: isLoading, cover: album?.picUrl,
                        source: .album(albumID),
                        context: .album(id: albumID, name: album?.name ?? String(localized: "专辑")))
    }

    /// Songs shown in the list (and played by 播放): the in-album search
    /// filters by song, artist or album name; empty query shows everything.
    private var displayedTracks: [Track] {
        guard let query = TrackSearch.query(searchText) else { return tracks }
        return tracks.filter { TrackSearch.matches($0, query: query) }
    }

    private var onlineContent: some View {
        TrackListScrollView(trackIDs: displayedTracks.map(\.id), spacing: Theme.Layout.sectionSpacing) {
            if let album {
                if isCompact {
                    compactHeader(album)
                        .padding(.top, Theme.Layout.pageTopPadding)
                } else {
                    regularHeader(album)
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, Theme.Spacing.component)
                }
            } else if isLoading {
                if isCompact {
                    PlaylistHeader(filter: $searchText, placeholder: String(localized: "在专辑中搜索")) {
                        PlaylistDetailHero(coverURL: nil, title: "", subtitle: nil, avatarURL: nil,
                                           metadataText: nil, isLoading: true) { EmptyView() }
                    }
                    .padding(.top, Theme.Layout.pageTopPadding)
                } else {
                    DetailWideHeader(coverURL: nil, isLoading: true, title: "") { EmptyView() }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .padding(.top, Theme.Spacing.component)
                }
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) { Task { await load() } }
                    .frame(minHeight: 400)
            } else {
                EmptyStateView(icon: "square.stack", title: "无法载入专辑")
                    .frame(minHeight: 400)
            }
        } rows: { layout in
            TrackListView(tracks: displayedTracks, style: .albumTrack, source: .album(albumID),
                          context: album.map { .album(id: albumID, name: $0.name) }, layout: layout)
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            // Both gaps are the 28pt section gap, like home / Explore.
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                    if !isLoading, errorMessage == nil {
                        if tracks.isEmpty {
                            Text("专辑暂无歌曲")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Theme.Layout.emptyStateInset)
                        } else if displayedTracks.isEmpty {
                            Text("没有匹配的歌曲")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Theme.Layout.emptyStateInset)
                        }
                    }
                    if !otherAlbums.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                            SectionHeader(title: "该歌手的其他专辑", largeTitle: true)
                                .padding(.horizontal, Theme.Layout.contentInset)

                            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                               rowHeight: detailCoverShelfHeight) {
                                ForEach(Array(otherAlbums.enumerated()), id: \.element.id) { index, item in
                                    NavigationLink(value: Destination.album(item.id, pageProvider)) {
                                        CoverCardBody(
                                            coverURL: item.picUrl?.resizedImageURL(512),
                                            title: item.name,
                                            subtitle: Formatters.date(fromMS: item.publishTime),
                                            titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                            titleFont: Theme.Typography.homeCardTitle
                                        )
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .staggeredAppearance(index: index, id: "album-other-\(item.id)")
                                }
                            }
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(album?.name ?? String(localized: "专辑"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .detailArtworkBackground(album?.picUrl)
    }

    /// Prepares the 「切换平台」 matches for this album, from the
    /// loaded album + its artist + the track count. No-op until the
    /// album has loaded (the identity needs its name and artist).
    private func preparePlatforms() {
        guard let album else { return }
        let identity = SearchIdentity.album(named: album.name, artist: headerArtist?.name ?? "", trackCount: tracks.count)
        PlatformPages.shared.prepare(kind: .album, id: albumID, provider: effectiveProvider, identity: identity, name: album.name)
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let response = try await MusicAPI.album(provider: effectiveProvider, id: albumID)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            album = response.album
            tracks = response.songs
            isLoading = false
            if let dynamic = try? await MusicAPI.albumDynamic(provider: effectiveProvider, id: albumID) {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                isSubscribed = dynamic.isSub ?? false
            }
            let headerArtist = Self.resolvedHeaderArtist(album: response.album, tracks: response.songs)
            if let artistID = headerArtist.flatMap({ $0.id }),
               let albums = try? await MusicAPI.artistAlbums(provider: effectiveProvider, id: artistID, limit: 12) {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                otherAlbums = albums.hotAlbums.filter { $0.id != albumID }
            }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Compact Header

    // Hero: search bar above a large centred cover, title,
    // artist row, metadata, then the star / 播放 / more row.
    private func compactHeader(_ album: AlbumDetail) -> some View {
        PlaylistHeader(filter: $searchText, placeholder: String(localized: "在专辑中搜索")) {
            PlaylistDetailHero(
                coverURL: album.picUrl,
                title: album.name,
                subtitle: headerArtist?.name,
                avatarURL: headerArtist?.picUrl,
                metadataText: album.publishTime > 0
                    ? "\(tracks.count) 首歌曲 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))"
                    : "\(tracks.count) 首歌曲 · \(totalDuration)",
                subtitleDestination: headerArtist.flatMap { $0.id }.map { Destination.artist($0, pageProvider) }
            ) {
                PlaylistPrimaryActions(
                    isSaved: isSubscribed,
                    canSave: canSaveOnPage && !isLoading,
                    canPlay: !displayedTracks.isEmpty,
                    isSaving: isSubscribing,
                    onToggleSaved: toggleSubscribe,
                    onPlayAll: {
                        player.play(tracks: displayedTracks, source: .album(albumID),
                                    context: .album(id: albumID, name: album.name))
                    },
                    onShuffle: { playShuffled() },
                    canShuffle: !displayedTracks.isEmpty,
                    shareText: albumShareText,
                    saveAccessibilityLabel: isSubscribed ? String(localized: "取消收藏专辑") : String(localized: "收藏专辑")
                ) {
                    Menu {
                        if let description = album.description, !description.isEmpty {
                            Button { showFullDescription = true } label: {
                                Label("专辑简介", systemImage: "text.alignleft")
                            }
                        }
                        DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)",
                                                 name: album.name, menuPresentation: true)
                        PlatformPageMenuContent(kind: .album, currentProvider: effectiveProvider) { page in
                            replaceDestination(.album(page.id, page.provider))
                        }
                    } label: {
                        PlaylistMoreLabel()
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        }
        .sheet(isPresented: $showFullDescription) {
            NavigationStack {
                ScrollView {
                    Text(album.description ?? "")
                        .font(Theme.Typography.secondary)
                        .padding(Theme.Spacing.section)
                }
                .navigationTitle("专辑简介")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("完成") { showFullDescription = false }
                    }
                }
            }
        }
    }

    // MARK: - Regular Header

    private func regularHeader(_ album: AlbumDetail) -> some View {
        DetailWideHeader(
            coverURL: album.picUrl,
            eyebrow: album.subType?.isEmpty == false ? album.subType! : String(localized: "专辑"),
            title: album.name,
            artistName: headerArtist?.name,
            artistDestination: headerArtist.flatMap { $0.id }.map { Destination.artist($0, pageProvider) },
            metadataText: album.publishTime > 0
                ? "\(tracks.count) 首 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))"
                : "\(tracks.count) 首 · \(totalDuration)",
            description: album.description
        ) {
            HStack(spacing: Theme.Spacing.control) {
                DetailPlayButton(disabled: tracks.isEmpty) {
                    player.play(tracks: tracks, source: .album(albumID),
                                context: .album(id: albumID, name: album.name))
                }

                DetailSecondaryButton(title: String(localized: "随机播放"), systemImage: "shuffle",
                                      disabled: tracks.isEmpty) {
                    playShuffled()
                }

                DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)", name: album.name)

                if canSaveOnPage {
                    DetailSecondaryButton(
                        title: isSubscribed ? String(localized: "已收藏") : String(localized: "收藏"),
                        systemImage: isSubscribed ? "checkmark" : "plus"
                    ) {
                        toggleSubscribe()
                    }
                }

                DetailShareButton(shareText: albumShareText)
            }
        }
    }

    /// 随机播放：开随机队列（若未开），从一首随机歌起播，之后按随机
    /// 顺序走。只用 PlayerService 已有的 toggleShuffle / play，不碰 Core。
    /// 搜歌过滤后只随机播过滤出的歌，与全部播放保持一致。
    private func playShuffled() {
        guard !displayedTracks.isEmpty else { return }
        if !player.shuffleEnabled { player.toggleShuffle() }
        player.play(tracks: displayedTracks, source: .album(albumID),
                    startAt: displayedTracks.randomElement(),
                    context: album.map { .album(id: albumID, name: $0.name) })
    }

    /// 分享文案：真实专辑名、歌手、曲数；链接只在网易平台时附网易
    /// 专辑页，其他平台的 id 在网易站上无对应页，不附。
    private var albumShareText: String {
        guard let album else { return String(localized: "专辑") }
        var text = album.name
        if let artist = headerArtist?.name { text += " · \(artist)" }
        text += " · \(tracks.count) 首歌曲"
        if effectiveProvider == .netease, albumID > 0,
           let url = Upstream.webURL("/#/album?id=\(albumID)") {
            text += "\n\(url.absoluteString)"
        }
        return text
    }

    private var totalDuration: String {
        let totalMS = tracks.reduce(into: 0) { $0 += $1.durationMS }
        return Formatters.longDuration(TimeInterval(totalMS) / 1000)
    }

    /// The artist row the headers show. `id` is nil when the name is
    /// display-only (no detail page can resolve it), never a dead link.
    private struct HeaderArtist {
        let id: Int?
        let name: String
        let picUrl: String?
    }

    private var headerArtist: HeaderArtist? {
        return Self.resolvedHeaderArtist(album: album, tracks: tracks)
    }

    /// Album artist first when it has a usable id; else the most-credited
    /// track artist when that one resolves; else the album artist's bare
    /// name; else the most-credited track artist's bare name. A nil id
    /// means "show the name, do not link it".
    private static func resolvedHeaderArtist(album: AlbumDetail?, tracks: [Track]) -> HeaderArtist? {
        if let artist = album?.artist, !artist.name.isEmpty, artist.id != 0 {
            return HeaderArtist(id: artist.id, name: artist.name, picUrl: artist.picUrl)
        }
        if let ref = commonArtist(in: tracks), ref.id != 0 {
            return HeaderArtist(id: ref.id, name: ref.name, picUrl: nil)
        }
        if let artist = album?.artist, !artist.name.isEmpty {
            return HeaderArtist(id: nil, name: artist.name, picUrl: artist.picUrl)
        }
        if let ref = commonArtist(in: tracks) {
            return HeaderArtist(id: nil, name: ref.name, picUrl: nil)
        }
        return nil
    }

    /// Most-credited artist across the tracks; ties keep first-seen order.
    /// Only used when the album itself carries no usable artist.
    private static func commonArtist(in tracks: [Track]) -> ArtistRef? {
        var counts: [String: Int] = [:]
        var first: [String: ArtistRef] = [:]
        var order: [String] = []
        for track in tracks {
            for artist in track.artists where !artist.name.isEmpty {
                if first[artist.name] == nil {
                    first[artist.name] = artist
                    order.append(artist.name)
                }
                counts[artist.name, default: 0] += 1
            }
        }
        var best: ArtistRef?
        var bestCount = 0
        for name in order {
            let count = counts[name, default: 0]
            if count > bestCount {
                bestCount = count
                best = first[name]
            }
        }
        return best
    }

    private func toggleSubscribe() {
        guard !isSubscribing else { return }
        isSubscribing = true
        Task {
            defer { isSubscribing = false }
            do {
                try await MusicAPI.subscribeAlbum(provider: effectiveProvider, id: albumID, subscribe: !isSubscribed)
                isSubscribed.toggle()
                // The 我的 page reads the collected albums from the account:
                // refresh them now so the shelf shows this album without
                // opening 收藏 first. Only when this page IS the current
                // account's page — a switched page's collection belongs
                // to another platform's account, not this one.
                if effectiveProvider == MusicProviderContext.shared.current {
                    await account.refreshSublists()
                }
                ToastCenter.shared.show(isSubscribed ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

}
