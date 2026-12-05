import SwiftUI

// MARK: - 最近播放

/// 最近播放 lists songs by when they were last played, like the official
/// client; the two ranking tabs are its 听歌排行, ordered by play count.
struct RecentsView: View {
    private enum Mode: Hashable {
        case recent, week, allTime
    }

    /// A row of either list: the song plus what its trailing column shows.
    private struct Record: Hashable {
        let song: Track
        let detail: String?
    }

    @State private var records: [Record] = []
    @State private var mode = Mode.recent
    /// Which tab `records` holds, so a revisit refreshes in place.
    @State private var loadedMode: Mode?
    @State private var isLoading = true
    @State private var loadError: String?
    /// Confirming the local-history clear (local mode, 最近播放 tab).
    @State private var confirmsClear = false
    /// The local recents store the page reads directly in local mode.
    @ObservedObject private var localHistory = LocalPlaybackHistory.shared
    /// Which recents source the page shows (local by default).
    @ObservedObject private var recentsSource = RecentsSource.shared
    /// When the current tab's last network load succeeded. Track changes
    /// do not reorder this list (a local prepend used to move the tapped
    /// song to the head at once — chen 2026-12-02); the network load
    /// runs at most once every 60 seconds per tab.
    @State private var lastLoadedAt: Date?

    @EnvironmentObject private var account: AccountStore
    private let player = PlayerService.shared

    var body: some View {
        TrackListScrollView(trackIDs: records.map { $0.song.id }, style: .compact, spacing: Theme.Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader). The 16pt stack spacing + the picker
                // row's 12pt top padding = the 28pt section gap below it.
                PageTitleHeader(title: "最近播放")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                HStack {
                    Picker("", selection: $mode) {
                        Text("最近播放").tag(Mode.recent)
                        Text("本周排行").tag(Mode.week)
                        Text("总排行").tag(Mode.allTime)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    // Gives way on a narrow phone rather than pushing 播放 out.
                    .frame(maxWidth: 270)

                    Spacer(minLength: Theme.Spacing.control)

                    // Source toggle, left of the play button (Coda N8):
                    // this device's records, or the current platform's
                    // cloud records. QQ has no cloud list, so there is
                    // nothing to toggle to and it stays hidden.
                    if mode == .recent, recentsSource.showsToggle(for: account.provider) {
                        Menu {
                            Picker("播放记录来源", selection: $recentsSource.kind) {
                                Text("本地").tag(RecentsSource.Kind.local)
                                Text(account.provider.name).tag(RecentsSource.Kind.cloud)
                            }
                        } label: {
                            HStack(spacing: Theme.Spacing.small) {
                                Text(recentsSource.effectiveKind(for: account.provider) == .local
                                     ? "本地" : account.provider.name)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(Theme.Typography.caption)
                            }
                            .font(Theme.Typography.secondary.weight(.medium))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityIdentifier("recentsSourceMenu")
                    }

                    DetailPlayButton(disabled: records.isEmpty) {
                        player.play(tracks: records.map(\.song), source: .none, context: .recents)
                    }

                    // Local records clear from the "…" menu, with a
                    // confirm alert (cloud records are the platform's
                    // own, so there is nothing to clear here).
                    if mode == .recent,
                       recentsSource.effectiveKind(for: account.provider) == .local,
                       !records.isEmpty {
                        Menu {
                            Button("清空本地播放记录", role: .destructive) { confirmsClear = true }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(Theme.Typography.body.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("recentsClearMenu")
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Spacing.control)

                if isLoading {
                    // Skeleton rows in the track-row shape (see
                    // SongRowsSkeleton): the bare spinner read as a
                    // stall on a page whose rows are the content.
                    SongRowsSkeleton(rows: 4)
                } else if let loadError, records.isEmpty {
                    ErrorStateView(message: loadError) { Task { await load(force: true) } }
                        .frame(minHeight: 300)
                } else if records.isEmpty {
                    EmptyStateView(icon: "clock", title: "暂无播放记录")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            recordList(layout: layout)
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("最近播放")
        #endif
        .task(id: "\(account.provider.rawValue)-\(mode)-\(recentsSource.effectiveKind(for: account.provider))") {
            await load()
        }
        // A play or a cut only refreshes from the network (throttled to
        // once every 60 seconds): the played song used to be prepended to
        // the head of this list at once, so tapping a song deep in the
        // list made it jump to the top of the page (chen 2026-12-02).
        // The home shelf keeps its own instant prepend — it is
        // horizontal, so nothing jumps vertically there.
        .onReceive(player.$currentTrack) { _ in
            Task { await load() }
        }
        // A new local record lands ~0.4s after the song is heard, not
        // on the track change, so the list also follows the store
        // directly in local mode.
        .onReceive(localHistory.$records) { _ in
            if mode == .recent, recentsSource.effectiveKind(for: account.provider) == .local {
                applyLocalRecords()
            }
        }
        .alert("清空本地播放记录？", isPresented: $confirmsClear) {
            Button("清空", role: .destructive) { localHistory.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("各音乐平台账号中的播放记录不受影响")
        }
        // Landscape Cover Flow (Phase 9, N11): the records in view order.
        .phoneCoverFlow(title: String(localized: "最近播放"), tracks: records.map(\.song),
                        isLoading: isLoading, cover: records.first?.song.album.picUrl,
                        source: .none, context: .recents)
    }

    @ViewBuilder
    private func recordList(layout: TrackListView.Layout) -> some View {
        switch layout {
        case .stack:
            LazyVStack(spacing: 1) {
                ForEach(Array(records.enumerated()), id: \.element.song.id) { index, _ in recordRow(at: index) }
            }
        #if os(macOS)
        case .singleRow(let index):
            recordRow(at: index)
        #endif
        }
    }

    private func recordRow(at index: Int) -> some View {
        let record = records[index]
        return TrackRow(
            track: record.song,
            index: index + 1,
            style: .compact,
            trailingText: record.detail
        ) {
            player.play(tracks: records.map(\.song), source: .none, startAt: record.song,
                        context: .recents)
        }
    }

    /// Maps the local store onto the list. The store loads
    /// synchronously, so there is no loading state here.
    private func applyLocalRecords() {
        records = localHistory.records.map { Record(song: $0.song, detail: Self.relativeTime($0.playedAt)) }
        loadedMode = .recent
        loadError = nil
        isLoading = false
    }

    private func load(force: Bool = false) async {
        // Switching tabs shows the skeleton instead of the other tab's rows.
        let requested = mode
        let provider = MusicProviderContext.shared.current
        loadError = nil
        // Local mode (the default): this device's own records — no
        // network, no throttle, QQ included (QQ has no server
        // endpoint, which is why its cloud list is empty).
        if requested == .recent, recentsSource.effectiveKind(for: provider) == .local {
            applyLocalRecords()
            return
        }
        // Which provider × tab combinations have a read endpoint
        // (MusicServiceCatalog .recentPlays / .playRanking): 最近播放 has
        // no QQ endpoint, and the ranking tabs have no qishui / bodian
        // endpoint — those combinations show the empty state instead of
        // another account's records. Do not invent an endpoint for them.
        let noEndpoint = (provider == .qq && requested == .recent)
            || ((provider == .qishui || provider == .bodian) && requested != .recent)
        if noEndpoint {
            records = []
            loadedMode = requested
            isLoading = false
            return
        }
        // Throttle: the same tab's network load runs at most once every
        // 60 seconds — track changes already prepend locally, so the
        // throttle never leaves the list stale. A tab switch
        // (loadedMode != requested) always loads, and the explicit retry
        // passes force: true.
        if !force, loadedMode == requested, let last = lastLoadedAt,
           Date().timeIntervalSince(last) < 60 {
            isLoading = false
            return
        }
        if provider == .qq && requested != .recent {
            if loadedMode != requested {
                records = []
                loadedMode = nil
            }
            isLoading = records.isEmpty
            // 本周 period 2，总排行 period 4（Coda NeteaseAPI.playRecords）。
            do {
                let ranking = try await PlatformMusicAPI.shared.qqListeningRank(period: requested == .week ? 2 : 4)
                let loaded = ranking.map { Record(song: $0.song, detail: String(localized: "\($0.playCount) 次")) }
                guard !Task.isCancelled, requested == mode else { return }
                records = loaded
                loadedMode = requested
                lastLoadedAt = Date()
                isLoading = false
            } catch {
                guard !Task.isCancelled, requested == mode else { return }
                loadError = error.localizedDescription
                isLoading = false
            }
            return
        }
        // Only the NetEase ranking path needs a NetEase uid. 最近播放 and
        // the kugou ranking read from the current platform's session, so a
        // kugou / qishui / bodian login with no NetEase uid must not be
        // blocked here. For kugou the uid argument is ignored by the
        // MusicAPI.playRecords dispatch; 0 stands in when the profile
        // carries no uid at all.
        let rankingUID = account.profile?.userId
        if provider == .netease && requested != .recent && rankingUID == nil {
            isLoading = false
            return
        }
        if loadedMode != requested {
            records = []
            loadedMode = nil
        }
        isLoading = records.isEmpty
        do {
            let loaded: [Record]
            switch requested {
            case .recent:
                let plays = try await MusicAPI.recentSongs()
                loaded = plays.map { Record(song: $0.song, detail: Self.relativeTime($0.playedAt)) }
            case .week, .allTime:
                let ranking = try await MusicAPI.playRecords(uid: rankingUID ?? 0, week: requested == .week)
                loaded = ranking.map { Record(song: $0.song, detail: String(localized: "\($0.playCount) 次")) }
            }
            guard !Task.isCancelled, requested == mode else { return }
            records = loaded
            loadedMode = requested
            lastLoadedAt = Date()
            isLoading = false
        } catch {
            guard !Task.isCancelled, requested == mode else { return }
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private static func relativeTime(_ date: Date?) -> String? {
        guard let date else { return nil }
        return min(date, Date()).formatted(.relative(presentation: .named))
    }
}

// MARK: - 音乐云盘

struct CloudView: View {
    // Aggregated cloud drives (Phase 5, N9): NetEase + QQ 微云 + Kugou,
    // loaded per platform in parallel. No upload UI anywhere.
    @StateObject private var model = CloudLibraryContent()
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var account: AccountStore
    #if os(iOS)
    @State private var showSearch = false
    @State private var searchFocused = false
    #endif

    private let player = PlayerService.shared

    private var isSearchActive: Bool {
        #if os(iOS)
        return showSearch
        #else
        return false
        #endif
    }

    /// The page title, shared by the navigation title and the in-content
    /// PageTitleHeader below: "搜索云盘歌曲" while the in-list search is
    /// open, "音乐云盘" otherwise.
    private var pageTitle: String {
        isSearchActive ? String(localized: "搜索云盘歌曲") : String(localized: "音乐云盘")
    }

    private var isFiltering: Bool { TrackSearch.query(model.filter) != nil }

    var body: some View {
        ScrollViewReader { proxy in
            list
                // No system title on iOS: the big title is the in-content
                // PageTitleHeader in list (chen 2026-12-02: a small title
                // next to the big one reads the name twice at rest).
                // macOS keeps the title: the desktop band reads it from
                // the window title.
                #if os(macOS)
                .navigationTitle(pageTitle)
                #endif
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                .toolbar {
                    if !isSearchActive && !model.items.isEmpty {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button {
                                withAnimation(AppAnimation.spring) {
                                    showSearch = true
                                    proxy.scrollTo("cloudTop", anchor: .top)
                                }
                                searchFocused = true
                            } label: {
                                Label("在云盘内查找", systemImage: "magnifyingglass")
                            }
                            .accessibilityIdentifier("cloudSearchButton")
                        }
                    }
                }
                #endif
        }
        .task(id: account.provider) {
            if !model.isComplete {
                await model.load()
            }
        }
        .onChange(of: mode.browsingProviders) { _ in
            // A platform was enabled/disabled in settings: reload the drive set.
            Task { await model.load() }
        }
        .onChange(of: model.providers) { _ in
            if let filter = model.providerFilter, !model.providers.contains(filter) {
                model.providerFilter = nil
            }
        }
        // Landscape Cover Flow (Phase 9, N11): the drive in the
        // provider filter's scope, the same queue 播放全部 starts.
        .phoneCoverFlow(title: String(localized: "音乐云盘"),
                        tracks: model.tracks(for: model.providerFilter),
                        isLoading: model.isLoading,
                        cover: model.tracks(for: model.providerFilter).first?.album.picUrl,
                        source: .cloud, context: .cloud)
    }

    private var list: some View {
        let displayed = model.filteredTracks
        return TrackListScrollView(trackIDs: displayed.map(\.id), style: .compact, spacing: Theme.Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader). The 16pt stack spacing + the action
                // row's 12pt top padding = the 28pt section gap below it
                // (24pt while the search bar is open: its top padding is 8).
                PageTitleHeader(title: pageTitle)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                header(matchCount: displayed.count)
            }
            .id("cloudTop")
            #if os(iOS)
            .background {
                if !model.items.isEmpty {
                    PlaylistSearchScrollGesture(isSearchActive: showSearch, onPullDown: {
                        withAnimation(AppAnimation.spring) { showSearch = true }
                        searchFocused = true
                    }, onScrollUp: {
                        searchFocused = false
                        withAnimation(AppAnimation.spring) { showSearch = false }
                    })
                }
            }
            #endif
        } rows: { layout in
            // A search result plays the whole cloud list from that song.
            TrackListView(tracks: displayed, style: .compact, source: .cloud, context: .cloud,
                          layout: layout, queue: model.tracks(for: model.providerFilter),
                          rowTrailingText: model.providerFilter == nil ? model.providerMarks : [:])
                .padding(.horizontal, Theme.Layout.trackListInset)
        } footer: {
            VStack(spacing: Theme.Spacing.control) {
                status
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
    }

    @ViewBuilder
    private func header(matchCount: Int) -> some View {
        #if os(iOS)
        if isSearchActive {
            ListSearchBar(text: $model.filter, isFocused: $searchFocused,
                          placeholder: String(localized: "搜索云盘歌曲"),
                          identifier: "cloudSearch") {
                model.filter = ""
                searchFocused = false
                withAnimation(AppAnimation.spring) { showSearch = false }
            }
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.top, Theme.Spacing.small)
            .transition(.opacity)
        } else {
            actionRow
        }
        #else
        actionRow
        #endif

        if model.isLoading {
            // Skeleton rows in the track-row shape (see
            // SongRowsSkeleton): the bare spinner read as a stall on a
            // page whose rows are the content.
            SongRowsSkeleton(rows: 4)
        } else if model.items.isEmpty, let message = model.errorMessage {
            ErrorStateView(message: message) {
                Task { await model.load() }
            }
            .frame(minHeight: 300)
        } else if model.filteredTracks.isEmpty {
            // A selected platform can be empty while the others have songs.
            EmptyStateView(icon: "icloud",
                           title: model.providerFilter == nil ? "云盘还没有歌曲" : "该平台云盘还没有歌曲",
                           subtitle: "在官方客户端上传的歌曲会出现在这里")
                .frame(minHeight: 300)
        } else if isFiltering {
            SongSearchSummary(
                count: matchCount,
                isSettled: !model.isLoadingMore && model.errorMessage == nil,
                onClear: isSearchActive ? nil : { model.filter = "" },
                horizontalPadding: Theme.Layout.contentInset
            )
        }
    }

    private var actionRow: some View {
        HStack {
            if let sizeInfo {
                Text(sizeInfo)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            if model.providers.count > 1 {
                Menu {
                    Button("全部云盘") { model.providerFilter = nil }
                    ForEach(model.providers, id: \.self) { provider in
                        Button(provider.name) { model.providerFilter = provider }
                    }
                } label: {
                    Label(model.providerFilter?.name ?? String(localized: "全部云盘"), systemImage: "chevron.up.chevron.down")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(Theme.accentText)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("cloudProviderFilter")
            }
            Spacer()
            DetailPlayButton(disabled: model.filteredTracks.isEmpty) {
                player.play(tracks: model.tracks(for: model.providerFilter), source: .cloud, context: .cloud)
            }
            #if os(macOS)
            ListFilterField(placeholder: "搜索云盘歌曲", text: $model.filter)
            #endif
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.control)
    }

    /// Paging progress and a partial load's retry, so a search's results are
    /// never mistaken for the whole cloud.
    @ViewBuilder
    private var status: some View {
        if !model.items.isEmpty {
            if model.isLoadingMore {
                HStack(spacing: Theme.Spacing.small) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text(isFiltering ? String(localized: "正在加载云盘，搜索结果会继续更新…")
                                     : String(localized: "正在加载云盘…"))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, Theme.Spacing.control)
            } else if !model.isComplete, let message = model.errorMessage {
                VStack(spacing: Theme.Spacing.small) {
                    Text("云盘未完整加载，搜索结果可能不完整")
                        .font(Theme.Typography.secondary)
                    Text(message)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Button("重试") { Task { await model.load() } }
                        .buttonStyle(.bordered)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.Layout.contentInset)
            } else if !model.providerErrors.isEmpty {
                // Some platforms failed while the others loaded: footnote,
                // not an error screen — their songs stay on screen.
                VStack(spacing: Theme.Spacing.small) {
                    Text(model.providerErrors.keys.map(\.name).sorted().joined(separator: "、") + "云盘加载失败")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Button("重试") { Task { await model.load() } }
                        .buttonStyle(.bordered)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private var sizeInfo: String? {
        guard let size = model.usedBytes, let max = model.maxBytes, max > 0 else { return nil }
        let used = String(format: "%.1f", Double(size) / 1_073_741_824)
        let total = String(format: "%.0f", Double(max) / 1_073_741_824)
        return String(localized: "已使用 \(used) GB / \(total) GB")
    }
}
