import SwiftUI
import UniformTypeIdentifiers

/// 本地音乐：已拷进 Documents/LocalMusic 的音频文件，不用登录、不用联网就能听。
/// 只播 iPhone 原生能解的格式；行上不挂下载、喜欢按钮，长按菜单只留播放、下一首播放、移除。
struct LocalMusicView: View {
    @ObservedObject private var store = LocalMusicStore.shared
    private let player = PlayerService.shared
    @StateObject private var filePicker = FilePicker()

    @State private var tab: LocalMusicTab = .songs
    @State private var sort: LocalMusicSort = .recentlyAdded
    @State private var searchText = ""
    @State private var isSearchFocused = false
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var confirmClearAll = false
    @State private var importTask: Task<Void, Never>?

    private var query: String? { TrackSearch.query(searchText) }
    private var isSearching: Bool { query != nil }

    private var sortedTracks: [Track] {
        switch sort {
        case .recentlyAdded:
            return store.tracks
        case .songName:
            return store.tracks.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .albumName:
            return store.tracks.sorted { $0.album.name.localizedCaseInsensitiveCompare($1.album.name) == .orderedAscending }
        case .artistName:
            return store.tracks.sorted { $0.artistNames.localizedCaseInsensitiveCompare($1.artistNames) == .orderedAscending }
        }
    }

    private var searchedTracks: [Track] {
        guard let query else { return sortedTracks }
        return sortedTracks.filter { TrackSearch.matches($0, query: query) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the header rows below drop their own.
                PageTitleHeader(title: "本地音乐")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if isSelecting { selectionHeader } else { header }

                searchField
                    .padding(.horizontal, Theme.Layout.contentInset)

                Picker("", selection: $tab) {
                    ForEach(LocalMusicTab.allCases) { tab in
                        Text(LocalizedStringKey(tab.rawValue)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, Theme.Layout.contentInset)

                if isSearching {
                    SongSearchSummary(count: searchedTracks.count, isSettled: true, onClear: { searchText = "" }, horizontalPadding: Theme.Layout.contentInset)
                }

                if store.tracks.isEmpty {
                    EmptyStateView(icon: "music.note", title: "还没有本地歌曲",
                                   subtitle: "点上面的导入选音频文件，或把文件放进“文件 App > 我的 iPhone > HAo Music > LocalMusic”文件夹")
                        .frame(minHeight: DownloadedMusicView.stateMinHeight)
                } else if isSearching {
                    trackRows(searchedTracks)
                } else {
                    switch tab {
                    case .songs:
                        songsTab
                    case .albums:
                        albumsTab
                    case .artists:
                        artistsTab
                    }
                }

                folderHint
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
        .background(Platform.windowBackgroundColor)
        .navigationTitle("本地音乐")
        #if os(iOS)
        // The big title is the in-content PageTitleHeader above (on the
        // 24pt content edge); the system large title's frame starts at the
        // nav bar's 16pt margin, ~4pt left of the content. Inline keeps the
        // small "本地音乐" in the collapsed bar.
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .filePickerHost(filePicker)
        .onAppear { store.refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                    selectedIDs = []
                    isSelecting.toggle()
                }
                .disabled(!isSelecting && store.tracks.isEmpty)
                .accessibilityIdentifier("select-local-music")
            }
        }
        .onChange(of: store.tracks.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
            if ids.isEmpty { isSelecting = false }
        }
        .alert("移除所选的 \(pendingRemoval.count) 首本地歌曲？", isPresented: $confirmRemoval) {
            Button("移除", role: .destructive) { removePending() }
            Button("取消", role: .cancel) { pendingRemoval = [] }
        } message: {
            Text(removalMessage(for: pendingRemoval))
        }
        .alert("清空全部本地歌曲？", isPresented: $confirmClearAll) {
            Button("全部移除", role: .destructive) { clearAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text((store.importProgress != nil ? "正在导入，将取消剩余导入。\n" : "")
                 + removalMessage(for: Set(store.tracks.map(\.id))))
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("本地 \(store.tracks.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            HStack(spacing: Theme.Spacing.small) {
                importButton
                if store.importProgress != nil {
                    Button(action: { importTask?.cancel() }) {
                        HStack(spacing: Theme.Spacing.small) {
                            Image(systemName: "xmark")
                            Text("取消")
                        }
                        .font(Theme.Typography.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, Theme.Spacing.control)
                        .padding(.vertical, 6)
                        .background(.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityIdentifier("cancel-local-music-import")
                }
                NavigationLink(destination: LocalMusicRecentView()) {
                    HStack(spacing: Theme.Spacing.small) {
                        Image(systemName: "clock")
                        Text("最近播放")
                    }
                    .font(Theme.Typography.caption.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Theme.Spacing.control)
                    .padding(.vertical, 6)
                    .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                playAllButton(tracks: sortedTracks)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Layout.contentInset)
        #if os(macOS)
        // iOS drops this: the in-content "本地音乐" title header above
        // carries the page-top padding there.
        .padding(.top, Theme.Layout.sectionHeaderSpacing)
        #endif
    }

    private var importButton: some View {
        Button(action: startImport) {
            HStack(spacing: Theme.Spacing.small) {
                Image(systemName: "square.and.arrow.down")
                if let progress = store.importProgress {
                    Text("正在导入 \(progress.done)/\(progress.total)")
                        .monospacedDigit()
                } else {
                    Text("导入")
                }
            }
            .font(Theme.Typography.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Theme.Spacing.control)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.pressable)
        .accessibilityIdentifier("import-local-music")
    }

    private func playAllButton(tracks: [Track]) -> some View {
        Button {
            player.play(tracks: tracks, source: .none)
        } label: {
            Label("播放全部", systemImage: "play.fill")
                .font(Theme.Typography.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, Theme.Spacing.control)
                .padding(.vertical, 6)
                .background(Theme.accentGradient, in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(tracks.isEmpty)
    }

    /// The tracks "全选" operates on: exactly the rows on screen right now.
    /// Searching shows `searchedTracks` while the old code still selected
    /// `sortedTracks` (the whole library), so a search for two songs and
    /// "全选 → 移除" deleted everything. The albums/artists tabs show group
    /// cards, not song rows, so there is no visible list to select there
    /// and 全选 stays empty rather than silently taking the whole library.
    private var selectionVisibleTracks: [Track] {
        if isSearching { return searchedTracks }
        guard tab == .songs else { return [] }
        return sortedTracks
    }

    private var selectionHeader: some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("已选择 \(selectedIDs.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.small)
            let ids = Set(selectionVisibleTracks.map(\.id))
            let allSelected = !ids.isEmpty && ids.isSubset(of: selectedIDs)
            Button(allSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                selectedIDs = allSelected ? [] : ids
            }
            .keyboardShortcut("a", modifiers: .command)
            .accessibilityIdentifier("select-all-local-music")
            .disabled(ids.isEmpty)
            Button("移除", role: .destructive) {
                pendingRemoval = selectedIDs.intersection(Set(store.tracks.map(\.id)))
                confirmRemoval = true
            }
            .disabled(selectedIDs.isEmpty)
            .accessibilityIdentifier("remove-selected-local-music")
            Button("清空全部", role: .destructive) {
                confirmClearAll = true
            }
            .disabled(store.tracks.isEmpty)
        }
        .font(Theme.Typography.caption.weight(.medium))
        .buttonStyle(.borderless)
        .padding(.horizontal, Theme.Layout.contentInset)
        #if os(macOS)
        // iOS drops this: the in-content "本地音乐" title header above
        // carries the page-top padding there.
        .padding(.top, Theme.Layout.sectionHeaderSpacing)
        #endif
    }

    // MARK: - Search

    @ViewBuilder
    private var searchField: some View {
        #if os(iOS)
        ListSearchBar(text: $searchText, isFocused: $isSearchFocused,
                      placeholder: String(localized: "搜索本地歌曲"),
                      hint: String(localized: "按歌名、歌手或专辑搜索"),
                      identifier: "localMusicSearch") {
            searchText = ""
            isSearchFocused = false
        }
        #else
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("搜索本地歌曲", text: $searchText)
                .textFieldStyle(.plain)
                .font(Theme.Typography.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.primary.opacity(0.05), in: Capsule())
        #endif
    }

    // MARK: - Tabs

    private var songsTab: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            sortMenu
                .padding(.horizontal, Theme.Layout.contentInset)
            trackRows(sortedTracks)
        }
    }

    private var albumsTab: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ForEach(store.albums, id: \.name) { group in
                NavigationLink(destination: LocalMusicGroupView(kind: .album, initialTitle: group.name, trackIDs: group.tracks.map(\.id))) {
                    groupCard(name: group.name, count: group.tracks.count, icon: "square.stack")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var artistsTab: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ForEach(store.artists, id: \.name) { group in
                NavigationLink(destination: LocalMusicGroupView(kind: .artist, initialTitle: group.name, trackIDs: group.tracks.map(\.id))) {
                    groupCard(name: group.name, count: group.tracks.count, icon: "music.microphone")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func groupCard(name: String, count: Int, icon: String) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(name)
                    .font(Theme.Typography.trackTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(count) 首")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: Theme.Spacing.small)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, Theme.Spacing.small)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)，\(count) 首")
    }

    private var sortMenu: some View {
        Menu {
            ForEach(LocalMusicSort.allCases) { option in
                Button {
                    sort = option
                } label: {
                    Label(option.rawValue, systemImage: sort == option ? "checkmark" : "")
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.micro) {
                Image(systemName: "arrow.up.arrow.down")
                Text(sort.rawValue)
            }
            .font(Theme.Typography.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, Theme.Spacing.control)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("排序方式")
    }

    // MARK: - Rows

    private func trackRows(_ tracks: [Track]) -> some View {
        LazyVStack(spacing: 1) {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                LocalTrackRow(
                    track: track,
                    index: index + 1,
                    queue: tracks,
                    isSelecting: isSelecting,
                    isSelected: selectedIDs.contains(track.id),
                    onToggleSelect: { toggleSelect(track) },
                    onRemove: { requestRemoval($0) }
                )
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset - 10)
    }

    private var folderHint: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text("歌放在 文件 App > 我的 iPhone > HAo Music > LocalMusic，放进去打开就有")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.small)
    }

    // MARK: - Actions

    private func toggleSelect(_ track: Track) {
        if selectedIDs.contains(track.id) { selectedIDs.remove(track.id) }
        else { selectedIDs.insert(track.id) }
    }

    private func requestRemoval(_ track: Track) {
        pendingRemoval = [track.id]
        confirmRemoval = true
    }

    private func removePending() {
        let ids = pendingRemoval
        guard !ids.isEmpty else { return }
        let note = movePlaybackOffDeletedTracks(ids)
        let failed = store.delete(ids: ids)
        selectedIDs.subtract(ids)
        pendingRemoval = []
        if !failed.isEmpty {
            ToastCenter.shared.show("\(failed.count) 首未能删除，已保留在曲库")
        } else if let note {
            ToastCenter.shared.show(note)
        }
    }

    private func clearAll() {
        // An import still running would write the just-cleared songs back:
        // stop the batch first (its in-flight copy drops its file instead
        // of appending), then delete. The confirm alert's message already
        // says the import will be cancelled when one is running.
        if store.importProgress != nil {
            importTask?.cancel()
            store.cancelImport()
        }
        // Every track in the queue is being deleted, so there is no next
        // track to advance to: stop playback outright instead.
        var note: String? = nil
        if let current = player.currentTrack, LocalMusicStore.shared.isLocal(current.id) {
            player.pause()
            note = String(localized: "正在播放的歌曲已停止")
        }
        let failed = store.delete(ids: Set(store.tracks.map(\.id)))
        selectedIDs = []
        isSelecting = false
        if !failed.isEmpty {
            ToastCenter.shared.show("\(failed.count) 首未能删除，已保留在曲库")
        } else if let note {
            ToastCenter.shared.show(note)
        }
    }

    private func startImport() {
        if store.importProgress != nil {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        filePicker.present(contentTypes: [.audio, .data], asCopy: true, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                // Kept so the header's 取消 button can stop the batch: the
                // store checks Task.isCancelled between files and inside the
                // copy loop, and reports the partial result.
                importTask = Task {
                    let report = await store.importFiles(urls)
                    reportImport(report)
                    importTask = nil
                }
            case .failure(let error):
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func reportImport(_ report: ImportResult) {
        var parts: [String] = []
        if report.imported > 0 {
            parts.append("已导入 \(report.imported) 首")
        }
        if report.duplicates > 0 {
            if report.duplicateNames.isEmpty {
                parts.append("\(report.duplicates) 首已存在")
            } else {
                let shown = report.duplicateNames.prefix(3).joined(separator: "、")
                let extra = report.duplicateNames.count > 3 ? "等 \(report.duplicateNames.count) 首" : ""
                parts.append("已存在：\(shown)\(extra)")
            }
        }
        if !report.unsupported.isEmpty {
            parts.append("不支持：\(report.unsupported.joined(separator: "、"))")
        }
        if !report.unreadable.isEmpty {
            parts.append("无法读取：\(report.unreadable.joined(separator: "、"))")
        }
        if parts.isEmpty {
            ToastCenter.shared.show(String(localized: "没有导入任何歌曲"))
        } else {
            ToastCenter.shared.show(parts.joined(separator: "；"))
        }
    }
}

/// If the track now playing is among the ids about to be deleted, move
/// playback off it before the file goes: advance to the next track when
/// that lands on a different song, otherwise pause. The file is deleted
/// immediately afterwards, so a paused item must not be resumed onto a
/// missing file — the caller toasts the returned note so the user knows
/// playback moved or stopped. Returns nil when playback was untouched.
/// (No lease like the download side exists for local files; whether an
/// already-open AVPlayer item would have survived to the end of the song
/// is a real-device question — see the W4 report.)
/// Free function outside the @MainActor View, so it needs the annotation
/// itself: it reads PlayerService.currentTrack and calls next()/pause().
@MainActor
private func movePlaybackOffDeletedTracks(_ ids: Set<Int>) -> String? {
    let player = PlayerService.shared
    guard let current = player.currentTrack,
          ids.contains(current.id),
          LocalMusicStore.shared.isLocal(current.id) else { return nil }
    let before = current.id
    player.next()
    if player.currentTrack?.id != before {
        return String(localized: "正在播放的歌曲已切到下一首")
    }
    player.pause()
    return String(localized: "正在播放的歌曲已停止")
}

/// Confirm-dialog body for a deletion: the first few song names, so the
/// user can see the scope instead of only a count, plus the warning that
/// the files leave the phone.
/// Free function outside the @MainActor View: annotated for the same
/// reason (it reads LocalMusicStore.tracks).
@MainActor
private func removalMessage(for ids: Set<Int>) -> String {
    let names = LocalMusicStore.shared.tracks.filter { ids.contains($0.id) }.map(\.name)
    guard !names.isEmpty else { return "文件会从手机上删除。" }
    let shown = names.prefix(3).joined(separator: "、")
    let extra = names.count > 3 ? "等 \(names.count) 首" : ""
    return "\(shown)\(extra)\n文件会从手机上删除。"
}

private enum LocalMusicTab: String, CaseIterable, Identifiable {
    case songs = "歌曲"
    case albums = "专辑"
    case artists = "歌手"

    var id: String { rawValue }
}

private enum LocalMusicSort: String, CaseIterable, Identifiable {
    case recentlyAdded = "最近添加"
    case songName = "歌名"
    case albumName = "专辑名"
    case artistName = "歌手名"

    var id: String { rawValue }
}

/// One local track row: tap plays from its list, long-press only offers
/// play / play-next / remove. No download or like affordance lives here.
private struct LocalTrackRow: View {
    let track: Track
    let index: Int
    let queue: [Track]
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var onToggleSelect: (() -> Void)? = nil
    var onRemove: ((Track) -> Void)? = nil

    private let player = PlayerService.shared
    private let store = LocalMusicStore.shared

    private var isCurrent: Bool { player.currentTrack?.id == track.id }

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? Theme.accent : Color.secondary)
                    .frame(width: 32)
            } else if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28)
            } else {
                Text(String(index))
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 28)
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(track.name)
                    .font(Theme.Typography.trackTitle)
                    .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                if !track.artistNames.isEmpty {
                    Text(track.artistNames)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: Theme.Spacing.small)

            if track.durationMS > 0 {
                Text(Formatters.duration(track.duration))
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Theme.Spacing.small)
        .padding(.horizontal, Theme.Spacing.small)
        .contentShape(Rectangle())
        .background(isSelected ? Theme.accent.opacity(0.07) : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.standard))
        .onTapGesture {
            if isSelecting {
                onToggleSelect?()
            } else {
                player.play(tracks: queue, source: .none, startAt: track)
            }
        }
        .contextMenu {
            Button("播放") {
                player.play(tracks: queue, source: .none, startAt: track)
            }
            Button("下一首播放") {
                player.addToPlayNext(track)
            }
            if track.durationMS == 0 {
                Button("重新读取信息") {
                    Task { await store.retryMetadata(for: track.id) }
                }
            }
            Button("移除", role: .destructive) {
                onRemove?(track)
            }
        }
        .accessibilityLabel(track.artistNames.isEmpty ? Text(track.name) : Text("\(track.name), \(track.artistNames)"))
    }
}

/// Local recent plays as their own page, opened from the button next to
/// 导入. The songs tab no longer shows recents above the list.
private struct LocalMusicRecentView: View {
    @ObservedObject private var store = LocalMusicStore.shared
    private let player = PlayerService.shared
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the count row below drops its own.
                PageTitleHeader(title: "最近播放")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                HStack(spacing: Theme.Spacing.small) {
                    Text("最近播放 \(store.recentlyPlayed.count) 首")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer(minLength: Theme.Spacing.small)
                    Button {
                        player.play(tracks: store.recentlyPlayed, source: .none)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(Theme.Typography.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.control)
                            .padding(.vertical, 6)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .disabled(store.recentlyPlayed.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                // iOS drops this: the in-content "最近播放" title header
                // above carries the page-top padding there.
                .padding(.top, Theme.Layout.sectionHeaderSpacing)
                #endif

                if store.recentlyPlayed.isEmpty {
                    EmptyStateView(icon: "clock", title: "还没有最近播放",
                                   subtitle: "播过的本地歌曲会显示在这里")
                        .frame(minHeight: DownloadedMusicView.stateMinHeight)
                } else {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(store.recentlyPlayed.enumerated()), id: \.element.id) { index, track in
                            LocalTrackRow(
                                track: track,
                                index: index + 1,
                                queue: store.recentlyPlayed,
                                onRemove: { pendingRemoval = [$0.id]; confirmRemoval = true }
                            )
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
                }

                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
        .background(Platform.windowBackgroundColor)
        .navigationTitle("最近播放")
        #if os(iOS)
        // The big title is the in-content PageTitleHeader above (on the
        // 24pt content edge); the system large title's frame starts at the
        // nav bar's 16pt margin, ~4pt left of the content. Inline keeps the
        // small "最近播放" in the collapsed bar.
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert("移除这首本地歌曲？", isPresented: $confirmRemoval) {
            Button("移除", role: .destructive) {
                let note = movePlaybackOffDeletedTracks(pendingRemoval)
                let failed = store.delete(ids: pendingRemoval)
                pendingRemoval = []
                if !failed.isEmpty {
                    ToastCenter.shared.show("\(failed.count) 首未能删除，已保留在曲库")
                } else if let note {
                    ToastCenter.shared.show(note)
                }
            }
            Button("取消", role: .cancel) { pendingRemoval = [] }
        } message: {
            Text(removalMessage(for: pendingRemoval))
        }
    }
}

/// One album / artist group as its own list page: header, play-all, rows.
///
/// The page keeps only the group's identity (kind + the track ids it had
/// when opened), never a `[Track]` snapshot: rows and title are derived
/// live from the store on every render, so metadata filled in after the
/// page opened (title/artist/album/duration) shows up here. The title
/// follows the album/artist the member tracks currently share (most common
/// value wins) and falls back to the title the page opened with when the
/// group is empty, so the title can never be orphaned from its rows.
/// (Anchored on member ids rather than the opening group name on purpose:
/// deriving strictly by name would empty the page the moment metadata
/// renames the group — "未知专辑" becoming the real album name is the most
/// common case, and it happens while the user is looking at the page.)
private struct LocalMusicGroupView: View {
    enum Kind { case album, artist }

    let kind: Kind
    let initialTitle: String
    let trackIDs: [Int]

    @ObservedObject private var store = LocalMusicStore.shared
    private let player = PlayerService.shared
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []

    private var tracks: [Track] {
        let ids = Set(trackIDs)
        return store.tracks.filter { ids.contains($0.id) }
    }

    private var liveTitle: String {
        let names = trackIDs.compactMap { id in
            store.entries.first(where: { $0.id == id }).map {
                kind == .album ? $0.displayAlbum : $0.displayArtist
            }
        }
        guard !names.isEmpty else { return initialTitle }
        var counts: [String: Int] = [:]
        var best = initialTitle
        var bestCount = 0
        for name in names {
            counts[name, default: 0] += 1
            if counts[name, default: 0] > bestCount {
                bestCount = counts[name, default: 0]
                best = name
            }
        }
        return best
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the count row below drops its own.
                PageTitleHeader(title: liveTitle)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                HStack(spacing: Theme.Spacing.small) {
                    Text("\(tracks.count) 首")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer(minLength: Theme.Spacing.small)
                    Button {
                        player.play(tracks: tracks, source: .none)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(Theme.Typography.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.control)
                            .padding(.vertical, 6)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .disabled(tracks.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                // iOS drops this: the in-content title header above carries
                // the page-top padding there.
                .padding(.top, Theme.Layout.sectionHeaderSpacing)
                #endif

                LazyVStack(spacing: 1) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        LocalTrackRow(
                            track: track,
                            index: index + 1,
                            queue: tracks,
                            onRemove: { pendingRemoval = [$0.id]; confirmRemoval = true }
                        )
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset - 10)

                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
        .background(Platform.windowBackgroundColor)
        .navigationTitle(liveTitle)
        #if os(iOS)
        // The big title is the in-content PageTitleHeader above (on the
        // 24pt content edge); the system large title's frame starts at the
        // nav bar's 16pt margin, ~4pt left of the content. Inline keeps the
        // small title in the collapsed bar.
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert("移除这首本地歌曲？", isPresented: $confirmRemoval) {
            Button("移除", role: .destructive) {
                let note = movePlaybackOffDeletedTracks(pendingRemoval)
                let failed = store.delete(ids: pendingRemoval)
                pendingRemoval = []
                if !failed.isEmpty {
                    ToastCenter.shared.show("\(failed.count) 首未能删除，已保留在曲库")
                } else if let note {
                    ToastCenter.shared.show(note)
                }
            }
            Button("取消", role: .cancel) { pendingRemoval = [] }
        } message: {
            Text(removalMessage(for: pendingRemoval))
        }
    }
}
