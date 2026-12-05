import SwiftUI

/// Cover-shelf row for 17pt card titles, matching the home shelves
/// (218pt iOS / 226pt macOS).
#if os(iOS)
private let detailCoverShelfHeight: CGFloat = 218
#else
private let detailCoverShelfHeight: CGFloat = 226
#endif

struct ArtistDetailView: View {
    let artistID: Int
    /// The platform this page shows (Phase 4, N7). Nil = the current
    /// platform. Set when the page was switched to another platform
    /// in place (its id is that platform's artist id).
    let pageProvider: MusicProvider? = nil

    /// The platform whose data this page loads: the page provider
    /// when set, the current account's platform otherwise.
    private var effectiveProvider: MusicProvider {
        pageProvider ?? MusicProviderContext.shared.current
    }

    /// Whether the 关注 button is usable on this page: the current
    /// account when this is a current-platform page, a saved account
    /// of the page's platform when switched (the write uses that
    /// platform's stored session — the cookie jar keeps every
    /// platform's cookies, so a switched-platform write works when
    /// the account is saved).
    private var canSaveOnPage: Bool {
        if effectiveProvider == MusicProviderContext.shared.current {
            return account.isLoggedIn
        }
        return MusicAccountManager.shared.accounts.contains { $0.provider == effectiveProvider }
    }

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var epsAndSingles: [AlbumSummary] = []
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isUpdatingFollow = false
    @State private var isLoading = true
    @State private var errorMessage: String?

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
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

    var body: some View {
        TrackListScrollView(trackIDs: hotSongs.map(\.id), style: .compact, spacing: Theme.Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if let artist {
                    if isCompact {
                        compactHeader(artist)
                            .padding(.top, Theme.Layout.pageTopPadding)
                    } else {
                        regularHeader(artist)
                            .padding(.horizontal, Theme.Layout.contentInset)
                            .padding(.top, Theme.Spacing.component)
                    }
                    if !hotSongs.isEmpty {
                        // No trailing closure with largeTitle: the action
                        // must be explicit (see the W1 memberwise-init lesson).
                        SectionHeader(title: "热门单曲", action: { openDestination(.artistSection(artistID, .songs, pageProvider)) }, largeTitle: true)
                            .padding(.horizontal, Theme.Layout.contentInset)
                    }
                } else if isLoading {
                    if isCompact {
                        PlaylistDetailHero(coverURL: nil, title: "", subtitle: nil, avatarURL: nil,
                                           metadataText: nil, circularArtwork: true, showsAvatar: false,
                                           isLoading: true) { EmptyView() }
                            .padding(.top, Theme.Layout.pageTopPadding)
                    } else {
                        DetailWideHeader(coverURL: nil, circularArtwork: true, isLoading: true, title: "") { EmptyView() }
                            .padding(.horizontal, Theme.Layout.contentInset)
                            .padding(.top, Theme.Spacing.component)
                    }
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(minHeight: 400)
                }
            }
        } rows: { layout in
            TrackListView(tracks: hotSongs, style: .compact, source: .artist(artistID),
                          context: artist.map { .artist(id: artistID, name: $0.name) }, layout: layout)
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            // Both gaps are the 28pt section gap, like home / Explore.
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                    if !albums.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                            SectionHeader(title: "专辑", action: { openDestination(.artistSection(artistID, .albums, pageProvider)) }, largeTitle: true)
                                .padding(.horizontal, Theme.Layout.contentInset)

                            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                               rowHeight: detailCoverShelfHeight) {
                                ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                                    albumCard(album)
                                        .staggeredAppearance(index: index, id: "artist-album-\(album.id)")
                                }
                            }
                        }
                    }

                    if !epsAndSingles.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                            SectionHeader(title: "EP 与单曲", action: { openDestination(.artistSection(artistID, .singles, pageProvider)) }, largeTitle: true)
                                .padding(.horizontal, Theme.Layout.contentInset)

                            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                               rowHeight: detailCoverShelfHeight) {
                                ForEach(Array(epsAndSingles.enumerated()), id: \.element.id) { index, album in
                                    albumCard(album)
                                        .staggeredAppearance(index: index, id: "artist-single-\(album.id)")
                                }
                            }
                        }
                    }

                    if !similar.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                            SectionHeader(title: "相似歌手", action: { openDestination(.artistSection(artistID, .similar, pageProvider)) }, largeTitle: true)
                                .padding(.horizontal, Theme.Layout.contentInset)

                            SectionShelfScroll(edgeInset: Theme.Layout.contentInset,
                                               rowHeight: Theme.Layout.artistShelfHeight) {
                                ForEach(Array(similar.enumerated()), id: \.element.id) { index, sim in
                                    SimilarArtistCell(artist: sim, pageProvider: pageProvider)
                                        .staggeredAppearance(index: index, id: "artist-similar-\(sim.id)")
                                }
                            }
                        }
                    }

                    if artist != nil, hotSongs.isEmpty, albums.isEmpty, epsAndSingles.isEmpty, similar.isEmpty {
                        EmptyStateView(icon: "music.microphone", title: "暂无相关内容")
                            .frame(minHeight: 200)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        #if os(macOS)
        .navigationTitle(artist?.name ?? String(localized: "歌手"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: artistID) {
            await load()
        }
        .task(id: artist?.id ?? 0) {
            // Platform matches are prepared 1 s after the page content
            // lands (not on appear): a fast push/pop never fires a
            // lookup, and the identity needs the loaded artist.
            guard artist != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            preparePlatforms()
        }
        .detailArtworkBackground(artist?.picUrl)
    }

    /// Prepares the 「切换平台」 matches for this artist, from the
    /// loaded artist summary. No-op until the artist has loaded.
    private func preparePlatforms() {
        guard let artist else { return }
        PlatformPages.shared.prepare(kind: .artist, id: artistID, provider: effectiveProvider,
                                     identity: SearchIdentity.artist(artist), name: artist.name)
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            let response = try await MusicAPI.artist(provider: effectiveProvider, id: artistID)
            artist = response.artist
            hotSongs = response.hotSongs
            isFollowed = response.artist.followed
            if effectiveProvider == MusicProviderContext.shared.current {
                isFollowed = isFollowed || account.likedArtists.contains { $0.id == artistID }
            }
            isLoading = false

            if effectiveProvider == .qq, canSaveOnPage {
                if let followed = try? await PlatformMusicAPI.shared.qqArtistFollowed(id: artistID) {
                    isFollowed = followed
                }
            } else if effectiveProvider == MusicProviderContext.shared.current, account.isLoggedIn {
                await account.refreshSublists()
                isFollowed = account.likedArtists.contains {
                    $0.id == artistID || (account.provider == .kugou && $0.name == response.artist.name)
                } || response.artist.followed
            }

            if let result = try? await MusicAPI.artistAlbums(provider: effectiveProvider, id: artistID, limit: 60) {
                albums = result.hotAlbums.filter { $0.size > 1 }
                epsAndSingles = result.hotAlbums.filter { $0.size <= 1 }
            }
            if canSaveOnPage && effectiveProvider.supports(.similarArtists) {
                similar = (try? await MusicAPI.similarArtists(provider: effectiveProvider, id: artistID)) ?? []
            } else { similar = [] }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Compact Header

    // Hero: large circular photo, alias, counts, then the
    // follow / 播放 / more row.
    private func compactHeader(_ artist: ArtistSummary) -> some View {
        PlaylistDetailHero(
            coverURL: artist.picUrl,
            title: artist.name,
            subtitle: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
            avatarURL: nil,
            metadataText: artist.musicSize == 0 && artist.albumSize == 0
                ? nil : "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑",
            circularArtwork: true,
            showsAvatar: false
        ) {
            PlaylistPrimaryActions(
                isSaved: isFollowed,
                canSave: canSaveOnPage && !isLoading,
                canPlay: !hotSongs.isEmpty,
                isSaving: isUpdatingFollow,
                onToggleSaved: toggleFollow,
                onPlayAll: {
                    player.play(tracks: hotSongs, source: .artist(artistID),
                                context: .artist(id: artistID, name: artist.name))
                },
                onShuffle: { playShuffled() },
                canShuffle: !hotSongs.isEmpty,
                shareText: artistShareText,
                showsSaveButton: canSaveOnPage,
                saveAccessibilityLabel: isFollowed ? String(localized: "取消关注歌手") : String(localized: "关注歌手")
            ) {
                Menu {
                    DownloadCollectionButton(tracks: hotSongs, owner: "artist:\(artistID)",
                                             name: "\(artist.name) · 热门单曲", menuPresentation: true)
                    if effectiveProvider == .netease, account.authenticatedAccountID != nil, artistID > 0 {
                        MusicBlacklistButton(target: .artist(artistID), title: "减少推荐")
                    }
                    PlatformPageMenuContent(kind: .artist, currentProvider: effectiveProvider) { page in
                        replaceDestination(.artist(page.id, page.provider))
                    }
                } label: {
                    PlaylistMoreLabel()
                }
                .accessibilityLabel("更多操作")
            }
        }
    }

    // MARK: - Regular Header

    private func regularHeader(_ artist: ArtistSummary) -> some View {
        DetailWideHeader(
            coverURL: artist.picUrl,
            circularArtwork: true,
            eyebrow: String(localized: "歌手"),
            title: artist.name,
            alias: artist.alias.isEmpty ? nil : artist.alias.joined(separator: " / "),
            metadataText: artist.musicSize == 0 && artist.albumSize == 0
                ? nil : "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑"
        ) {
            HStack(spacing: Theme.Spacing.control) {
                DetailPlayButton(disabled: hotSongs.isEmpty) {
                    player.play(tracks: hotSongs, source: .artist(artistID),
                                context: .artist(id: artistID, name: artist.name))
                }

                DetailSecondaryButton(title: String(localized: "随机播放"), systemImage: "shuffle",
                                      disabled: hotSongs.isEmpty) {
                    playShuffled()
                }

                if canSaveOnPage {
                    DetailSecondaryButton(
                        title: isFollowed ? String(localized: "已关注") : String(localized: "关注"),
                        systemImage: isFollowed ? "checkmark" : "plus"
                    ) {
                        toggleFollow()
                    }
                    blacklistMenu
                }

                DetailShareButton(shareText: artistShareText)
            }
        }
    }

    /// 随机播放：开随机队列（若未开），从一首随机热门单曲起播，之后
    /// 按随机顺序走。只用 PlayerService 已有的 toggleShuffle / play，不碰 Core。
    private func playShuffled() {
        guard !hotSongs.isEmpty else { return }
        if !player.shuffleEnabled { player.toggleShuffle() }
        player.play(tracks: hotSongs, source: .artist(artistID),
                    startAt: hotSongs.randomElement(),
                    context: artist.map { .artist(id: artistID, name: $0.name) })
    }

    /// 分享文案：真实歌手名、曲数、专辑数（为 0 的一项不写）；链接只
    /// 在网易平台时附网易歌手页，其他平台的 id 在网易站上无对应页，不附。
    private var artistShareText: String {
        guard let artist else { return String(localized: "歌手") }
        var text = artist.name
        var parts: [String] = []
        if artist.musicSize > 0 { parts.append("\(artist.musicSize) 首歌曲") }
        if artist.albumSize > 0 { parts.append("\(artist.albumSize) 张专辑") }
        if !parts.isEmpty { text += " · " + parts.joined(separator: " · ") }
        if effectiveProvider == .netease, artistID > 0,
           let url = Upstream.webURL("/#/artist?id=\(artistID)") {
            text += "\n\(url.absoluteString)"
        }
        return text
    }

    @ViewBuilder
    private var blacklistMenu: some View {
        // The blacklist is NetEase-only (MusicAPI.addToMusicBlacklist
        // posts to the NetEase client): a foreign platform's artist id
        // would pollute it with a meaningless id, so the button only
        // appears on NetEase pages.
        if effectiveProvider == .netease, account.authenticatedAccountID != nil, artistID > 0 {
            Menu {
                MusicBlacklistButton(target: .artist(artistID), title: "减少推荐")
            } label: {
                PlaylistMoreLabel()
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .accessibilityLabel("更多操作")
        }
    }

    private func albumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id, pageProvider)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(512),
                title: album.name,
                subtitle: album.publishYear,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                titleFont: Theme.Typography.homeCardTitle
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private func toggleFollow() {
        guard !isUpdatingFollow, canSaveOnPage else { return }
        isUpdatingFollow = true
        Task {
            defer { isUpdatingFollow = false }
            do {
                try await MusicAPI.subscribeArtist(provider: effectiveProvider, id: artistID, subscribe: !isFollowed)
                isFollowed.toggle()
                // The 我的 page reads the followed artists from the account:
                // refresh them now so the shelf shows this artist without
                // opening 收藏 first. Only when this page IS the current
                // account's page — a switched page's follow belongs to
                // another platform's account, not this one.
                if effectiveProvider == MusicProviderContext.shared.current {
                    await account.refreshSublists()
                }
                ToastCenter.shared.show(isFollowed ? String(localized: "已关注歌手") : String(localized: "已取消关注"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

}

enum ArtistSection: String, Hashable {
    case songs, albums, singles, similar

    var title: String {
        switch self {
        case .songs: return String(localized: "热门单曲")
        case .albums: return String(localized: "专辑")
        case .singles: return String(localized: "EP 与单曲")
        case .similar: return String(localized: "相似歌手")
        }
    }
}

/// One artist section, full page: songs list, album/single grids or a
/// similar-artists grid, with load-more for albums and singles.
/// (ArtistSectionView, same structure.)
struct ArtistSectionView: View {
    let artistID: Int
    let section: ArtistSection
    /// The platform this section shows (Phase 6 build #9 fix): nil =
    /// the current platform. Passed down from the artist page that
    /// opened this section, so a switched-platform page's sections
    /// load and link on the same platform instead of the current one.
    let pageProvider: MusicProvider? = nil

    /// The platform whose data this section loads: the page provider
    /// when set, the current account's platform otherwise — the same
    /// rule as ArtistDetailView.effectiveProvider above.
    private var effectiveProvider: MusicProvider {
        pageProvider ?? MusicProviderContext.shared.current
    }

    @State private var artistName: String?
    @State private var songs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var artists: [ArtistSummary] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var didLoad = false
    @State private var error: String?

    /// The empty state names what is missing, per section.
    private var emptyState: (icon: String, title: LocalizedStringKey) {
        switch section {
        case .songs: return ("music.note", "暂无热门单曲")
        case .albums: return ("square.stack", "暂无专辑")
        case .singles: return ("square.stack", "暂无 EP 与单曲")
        case .similar: return ("music.microphone", "暂无相似歌手")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the stack's own top padding is the
                // title header's page-top breathing.
                PageTitleHeader(title: section.title)
                    .padding(.horizontal, Theme.Layout.contentInset)
                #endif
                if section == .songs {
                    TrackListView(tracks: songs, style: .compact, source: .artist(artistID),
                                  context: artistName.map { .artist(id: artistID, name: $0) })
                        .padding(.horizontal, Theme.Layout.trackListInset)
                } else {
                    CardGrid(minWidth: Theme.Layout.cardSize) {
                        if section == .similar {
                            ForEach(Array(artists.enumerated()), id: \.element.id) { index, artist in
                                SimilarArtistCell(artist: artist, pageProvider: pageProvider)
                                    .staggeredAppearance(index: index, id: "artist-section-similar-\(artist.id)")
                            }
                        } else {
                            ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                                NavigationLink(value: Destination.album(album.id, pageProvider)) {
                                    CoverCardBody(
                                        coverURL: album.picUrl?.resizedImageURL(512),
                                        title: album.name,
                                        subtitle: album.publishYear,
                                        titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                                        titleFont: Theme.Typography.homeCardTitle
                                    )
                                }
                                .buttonStyle(.interactiveCard)
                                .staggeredAppearance(index: index, id: "artist-section-album-\(album.id)")
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else if let error {
                    ErrorStateView(message: error) { Task { await loadMore() } }
                } else if hasMore {
                    Button("加载更多") { Task { await loadMore() } }
                        .font(Theme.Typography.body)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if songs.isEmpty && albums.isEmpty && artists.isEmpty {
                    EmptyStateView(icon: emptyState.icon, title: emptyState.title)
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.pageTopPadding)
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle(section.title)
        #endif
        .task { if !didLoad { await loadMore() } }
    }

    private func loadMore() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            switch section {
            case .songs:
                if effectiveProvider == .qishui {
                    let page = try await PlatformMusicAPI.shared.qishuiArtistTracks(id: artistID, limit: 50, offset: offset)
                    try Task.checkCancellation()
                    artistName = page.name
                    songs += page.tracks
                    offset += page.tracks.count
                    hasMore = page.hasMore && !page.tracks.isEmpty
                } else {
                    let result = try await MusicAPI.artist(provider: effectiveProvider, id: artistID)
                    try Task.checkCancellation()
                    artistName = result.artist.name
                    songs = result.hotSongs
                    hasMore = false
                }
            case .similar:
                let result = try await MusicAPI.similarArtists(provider: effectiveProvider, id: artistID)
                try Task.checkCancellation()
                artists = result
                hasMore = false
            case .albums, .singles:
                let result = try await MusicAPI.artistAlbums(provider: effectiveProvider, id: artistID, limit: 60, offset: offset)
                try Task.checkCancellation()
                let existing = Set(albums.map(\.id))
                albums += result.hotAlbums.filter {
                    !existing.contains($0.id) && (section == .albums ? $0.size > 1 : $0.size <= 1)
                }
                offset += result.hotAlbums.count
                hasMore = !result.hotAlbums.isEmpty && (result.more ?? (result.hotAlbums.count == 60))
            }
            didLoad = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// One similar-artist cell everywhere (ArtistCard metrics: 128pt circle,
/// 10pt stack gap, 15pt medium name, hairline stroke).
private struct SimilarArtistCell: View {
    let artist: ArtistSummary
    /// The platform the artist link opens on (Phase 6 build #9 fix):
    /// nil = the current platform. Passed down from the page or
    /// section that shows this cell.
    let pageProvider: MusicProvider? = nil

    var body: some View {
        NavigationLink(value: Destination.artist(artist.id, pageProvider)) {
            VStack(spacing: 10) {
                RetryableArtworkImage(url: artist.picUrl?.resizedImageURL(384))
                    .frame(width: 128, height: 128)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(Theme.Typography.artistName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}
