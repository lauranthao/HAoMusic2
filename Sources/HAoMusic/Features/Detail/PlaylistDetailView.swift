import SwiftUI

struct PlaylistDetailView: View {
    let playlistID: Int
    var isLikedList = false
    var recommendationContext: RecommendationContext?
    /// Which platform this playlist belongs to (Phase 5): nil = the
    /// current platform (every link that does not switch). A set provider
    /// scopes the detail + track loads to that platform, so a QQ playlist
    /// opened while the base is NetEase loads from QQ, not NetEase.
    var pageProvider: MusicProvider?

    @StateObject private var model: PlaylistContent
    @ObservedObject private var downloads = DownloadManager.shared
    // This page only sends playback commands; individual rows observe playback.
    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showFullDescription = false
    @State private var isSubscribing = false
    @State private var showDeleteConfirm = false
    @Environment(\.dismiss) private var dismiss

    init(playlistID: Int, isLikedList: Bool = false, recommendationContext: RecommendationContext? = nil,
         pageProvider: MusicProvider? = nil) {
        self.playlistID = playlistID
        self.isLikedList = isLikedList
        self.recommendationContext = recommendationContext
        self.pageProvider = pageProvider
        if let pageProvider {
            _model = StateObject(wrappedValue: PlaylistContent(
                playlistID: playlistID,
                accountScope: { "\(pageProvider.rawValue):\(AggregateMode.shared.userID(of: pageProvider) ?? "guest")" },
                detailLoader: { id in
                    try await MusicProviderContext.scope(pageProvider) {
                        if id < 0 { return try await PlatformMusicAPI.shared.playlistDetail(id: id) }
                        return try await MusicAPI.playlistDetail(id: id)
                    }
                },
                tracksLoader: { ids in
                    try await MusicProviderContext.scope(pageProvider) {
                        try await MusicAPI.songDetails(ids: ids)
                    }
                }))
        } else {
            _model = StateObject(wrappedValue: PlaylistContent(playlistID: playlistID))
        }
    }

    private var isOwnPlaylist: Bool {
        model.detail?.creator?.userId == account.profile?.userId
    }

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    /// The in-list search is permanent on iOS (macOS keeps its search field
    /// in the action row).
    private var supportsPlaylistSearch: Bool {
        #if os(iOS)
        return model.detail != nil
        #else
        return false
        #endif
    }

    private var isSearching: Bool { TrackSearch.query(model.filter) != nil }

    var body: some View {
        TrackListScrollView(trackIDs: model.filteredTracks.map(\.id), spacing: Theme.Layout.sectionSpacing) {
            headerContent
        } rows: { layout in
            trackList(model.filteredTracks, layout: layout)
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            // Same bottom breathing as the home page: a section gap
            // above the clearance spacer, contentInset − 8 below it.
            VStack(spacing: Theme.Layout.sectionSpacing) {
                if let detail = model.detail {
                    playlistStatus(detail)
                }
                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        .id("playlistTop")
        #if os(macOS)
        .navigationTitle(model.detail?.name ?? String(localized: "歌单"))
        #else
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .task(id: "\(playlistID):\(account.offlineScope ?? ""):\(downloads.network.isKnown):\(downloads.network.connected)") {
            await loadPlaylist()
        }
        .toolbar {
            if model.errorMessage != nil, downloads.network.connected, model.detail != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await loadPlaylist() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }
        .detailArtworkBackground(heroCoverURL)
        // Landscape Cover Flow (Phase 9, N11): the playable songs, in
        // the order the page shows them.
        .phoneCoverFlow(title: model.detail?.name ?? String(localized: "歌单"), tracks: playable,
                        isLoading: model.isLoading, cover: model.detail?.coverImgUrl,
                        source: .playlist(playlistID),
                        context: .playlist(id: playlistID, name: model.detail?.name ?? String(localized: "歌单")))
    }

    private func loadPlaylist() async {
        await model.load(allowNetwork: !downloads.network.isKnown || downloads.network.connected,
                         summary: account.userPlaylists.first { $0.id == playlistID })
    }

    @ViewBuilder
    private var headerContent: some View {
        if model.loadedScope == account.offlineScope, let detail = model.detail {
            if isCompact {
                compactHeader(detail)
                    .padding(.top, Theme.Layout.pageTopPadding)
            } else {
                regularHeader(detail)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Spacing.component)
            }

            #if os(iOS)
            if supportsPlaylistSearch && TrackSearch.query(model.filter) != nil {
                SongSearchSummary(
                    count: model.filteredTracks.count,
                    isSettled: !model.isLoadingMore && model.errorMessage == nil,
                    onClear: { model.filter = "" },
                    horizontalPadding: Theme.Layout.contentInset
                )
            }
            #endif
        } else if model.isLoading {
            if isCompact {
                PlaylistHeader(filter: $model.filter, placeholder: String(localized: "在歌单中搜索")) {
                    PlaylistDetailHero(coverURL: nil, title: "", subtitle: nil, avatarURL: nil,
                                       metadataText: nil, isLoading: true) { EmptyView() }
                }
                .padding(.top, Theme.Layout.pageTopPadding)
            } else {
                DetailWideHeader(coverURL: nil, isLoading: true, title: "") { EmptyView() }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Spacing.component)
            }
        } else if let message = model.errorMessage {
            ErrorStateView(message: message) {
                Task { await loadPlaylist() }
            }
            .frame(minHeight: 400)
        } else {
            EmptyStateView(icon: "music.note.list", title: "无法载入歌单")
                .frame(minHeight: 400)
        }
    }

    private func trackList(_ tracks: [Track], layout: TrackListView.Layout = .stack) -> some View {
        TrackListView(
            tracks: tracks,
            privileges: model.privileges,
            source: .playlist(playlistID),
            context: model.detail.map { .playlist(id: playlistID, name: $0.name) },
            removableFromPlaylistID: isOwnPlaylist ? playlistID : nil,
            onRemoved: { track in Task { await model.remove(track) } },
            recommendationContext: recommendationContext,
            onRecommendationReplaced: { model.replaceRecommendation($0, with: $1) },
            layout: layout,
            // A search result plays the whole playlist from that song.
            queue: model.orderedTracks
        )
    }

    /// One status line, whatever the state: loading, empty or partially
    /// loaded. The toolbar retry covers a failed load; there is no second
    /// status block.
    @ViewBuilder
    private func playlistStatus(_ detail: PlaylistDetail) -> some View {
        if model.isLoading || model.isLoadingMore {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Text(isSearching ? String(localized: "正在加载歌单，搜索结果会继续更新…")
                                 : String(localized: "正在加载歌单…"))
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.vertical, Theme.Spacing.control)
        } else if model.tracks.isEmpty {
            Text(detail.trackCount == 0 ? String(localized: "歌单暂无歌曲") : String(localized: "联网后载入歌曲"))
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Layout.emptyStateInset)
        } else if model.tracks.count < detail.trackCount {
            Text("已载入 \(model.tracks.count)/\(detail.trackCount) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// The cover the page shows. The liked list's server cover is NetEase's
    /// white-heart art, so the page uses the first song's album cover
    /// instead (precedent: HomeViewModel.dailyFirstCover).
    private var heroCoverURL: String? {
        guard isLikedList, let first = playable.first?.album.picUrl else {
            return model.detail?.coverImgUrl
        }
        return first
    }

    // MARK: - Compact (Mobile) Header

    // Hero: search bar above a large centred cover, creator row,
    // counts, then the star / 播放 / more row.
    private func compactHeader(_ detail: PlaylistDetail) -> some View {
        PlaylistHeader(filter: $model.filter, placeholder: String(localized: "在歌单中搜索")) {
            PlaylistDetailHero(
                coverURL: heroCoverURL,
                title: isLikedList ? String(localized: "我喜欢的音乐") : detail.name,
                subtitle: creatorName(for: detail),
                avatarURL: detail.creator?.avatarUrl,
                metadataText: "\(detail.trackCount) 首歌曲 · \(Formatters.playCount(detail.playCount)) 次播放",
                showsAvatar: detail.creator != nil
            ) {
                PlaylistPrimaryActions(
                    isSaved: detail.subscribed,
                    canSave: account.isLoggedIn && !isOwnPlaylist,
                    canPlay: !playable.isEmpty,
                    isSaving: isSubscribing,
                    onToggleSaved: { toggleSubscribe(detail) },
                    onPlayAll: {
                        player.play(tracks: playable, source: .playlist(playlistID),
                                    context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
                    },
                    onShuffle: { playShuffled() },
                    canShuffle: !playable.isEmpty,
                    shareText: detailShareText,
                    showsSaveButton: !isOwnPlaylist && account.isLoggedIn,
                    saveAccessibilityLabel: detail.subscribed ? String(localized: "取消收藏歌单") : String(localized: "收藏歌单")
                ) {
                    Menu {
                        if let description = detail.description, !description.isEmpty {
                            Button { showFullDescription = true } label: {
                                Label("歌单简介", systemImage: "text.alignleft")
                            }
                        }
                        if isLikedList {
                            Button(action: startHeartbeat) {
                                Label("心动模式", systemImage: "heart.circle")
                            }
                            .disabled(playable.isEmpty)
                        }
                        if isOwnPlaylist, !isLikedList {
                            Button("删除歌单", role: .destructive) { showDeleteConfirm = true }
                        }
                        Menu {
                            Picker("排序方式", selection: $model.sortOrder) {
                                ForEach(PlaylistTrackSort.allCases, id: \.self) { order in
                                    Text(LocalizedStringKey(order.rawValue)).tag(order)
                                }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        } label: {
                            Label("排序方式", systemImage: "arrow.up.arrow.down")
                        }
                        DownloadCollectionButton(tracks: model.tracks, owner: "playlist:\(playlistID)",
                                                 name: detail.name, enabled: model.canDownloadAll,
                                                 menuPresentation: true)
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
                    Text(detail.description ?? "")
                        .font(Theme.Typography.secondary)
                        .padding(Theme.Spacing.section)
                }
                .navigationTitle("歌单简介")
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
        .alert("删除歌单", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) { deletePlaylist() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("确定要删除“\(detail.name)”吗？")
        }
    }

    /// Creator display name, or nil when the service gives no creator:
    /// the hero hides the subtitle row instead of inventing one (the old
    /// fallback claimed every creator-less playlist was "网易云音乐",
    /// which is wrong on QQ / 酷狗 / 汽水 / 波点).
    private func creatorName(for detail: PlaylistDetail) -> String? {
        guard let nickname = detail.creator?.nickname, !nickname.isEmpty else { return nil }
        return nickname
    }

    private func deletePlaylist() {
        Task {
            do {
                try await MusicAPI.deletePlaylist(id: playlistID)
                await account.refreshLibrary()
                ToastCenter.shared.show(String(localized: "歌单已删除"))
                dismiss()
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Regular (Desktop / iPad) Header

    private func regularHeader(_ detail: PlaylistDetail) -> some View {
        DetailWideHeader(
            coverURL: heroCoverURL,
            eyebrow: String(localized: "歌单"),
            title: detail.name,
            creatorName: creatorName(for: detail),
            creatorAvatarURL: detail.creator?.avatarUrl,
            metadataText: "\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放 · 更新于 \(Formatters.date(fromMS: detail.updateTime))",
            description: detail.description
        ) {
            actionRow(detail)
        }
    }

    private func actionRow(_ detail: PlaylistDetail) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            DetailPlayButton(disabled: playable.isEmpty) {
                player.play(tracks: playable, source: .playlist(playlistID),
                            context: .playlist(id: playlistID, name: detail.name))
            }

            DetailSecondaryButton(title: String(localized: "随机播放"), systemImage: "shuffle",
                                  disabled: playable.isEmpty) {
                playShuffled()
            }

            if isLikedList {
                DetailSecondaryButton(title: String(localized: "心动模式"), systemImage: "heart.circle") {
                    startHeartbeat()
                }
            } else if !isOwnPlaylist, account.isLoggedIn {
                DetailSecondaryButton(
                    title: detail.subscribed ? String(localized: "已收藏") : String(localized: "收藏"),
                    systemImage: detail.subscribed ? "checkmark" : "plus"
                ) {
                    toggleSubscribe(detail)
                }
            }

            downloadButton(detail)

            DetailShareButton(shareText: detailShareText)

            #if os(macOS)
            Spacer()

            ListFilterField(placeholder: "搜索歌单内歌曲", text: $model.filter)
            #endif
        }
    }

    /// 随机播放：开随机队列（若未开），从一首随机歌起播，之后按随机
    /// 顺序走。只用 PlayerService 已有的 toggleShuffle / play，不碰 Core。
    private func playShuffled() {
        guard !playable.isEmpty else { return }
        if !player.shuffleEnabled { player.toggleShuffle() }
        player.play(tracks: playable, source: .playlist(playlistID),
                    startAt: playable.randomElement(),
                    context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
    }

    /// 分享文案：真实标题、曲数、创作者（有才写）；链接只在网易
    /// 平台时附网易歌单页，其他平台的 id 在网易站上无对应页，不附。
    private var detailShareText: String {
        let title = isLikedList ? String(localized: "我喜欢的音乐") : (model.detail?.name ?? String(localized: "歌单"))
        var text = title
        if let detail = model.detail {
            text += " · \(detail.trackCount) 首歌曲"
            if let creator = creatorName(for: detail) { text += " · \(creator)" }
        }
        if account.provider == .netease, playlistID > 0,
           let url = Upstream.webURL("/#/playlist?id=\(playlistID)") {
            text += "\n\(url.absoluteString)"
        }
        return text
    }

    private var playable: [Track] {
        let tracks = model.orderedTracks
        if SettingsManager.shared.canResolveUnblockedTracks { return tracks }
        return tracks.filter { track in
            downloads.offlineTracksByID[track.id] != nil || track.playability(privilege: model.privileges[track.id],
                           isLoggedIn: account.isLoggedIn,
                           vipType: account.vipType) == .playable
        }
    }

    private func startHeartbeat() {
        Task {
            guard let seed = playable.randomElement() else { return }
            do {
                let tracks = try await MusicAPI.intelligenceList(songID: seed.id, playlistID: playlistID)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(playlistID), context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func toggleSubscribe(_ detail: PlaylistDetail) {
        guard !isSubscribing else { return }
        isSubscribing = true
        Task {
            defer { isSubscribing = false }
            do {
                try await MusicAPI.subscribePlaylist(id: detail.id, subscribe: !detail.subscribed)
                model.detail?.subscribed.toggle()
                await account.refreshLibrary()
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func downloadButton(_ detail: PlaylistDetail, compact: Bool = false) -> some View {
        DownloadCollectionButton(tracks: model.tracks, owner: "playlist:\(playlistID)", name: detail.name,
                                 enabled: model.canDownloadAll, compact: compact)
            .accessibilityHint("等待歌单完整加载后下载全部歌曲")
    }
}
