import SwiftUI

/// A music-library page, using the same rows and layout as Recents and Cloud.
/// Only explicitly retained downloads belong here; automatic caches stay private.
struct DownloadedMusicView: View {
    var collectionID: String?
    @ObservedObject private var downloads = DownloadManager.shared
    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var isRemoving = false

    private var collection: DownloadCollection? { downloads.collections.first { $0.id == collectionID } }
    private var tracks: [Track] { downloads.downloadedSongs(in: collectionID) }

    /// The page title, shared by the navigation title and the in-content
    /// PageTitleHeader below: the collection name, or "已下载" at the root.
    private var pageTitle: String { collection?.name ?? String(localized: "已下载") }
    private var pendingCount: Int { downloads.pendingJobs.count }
    /// One empty/loading-state height for this page and DownloadTasksView:
    /// 300pt, the same value ErrorStateView/EmptyStateView use in Cards.
    static let stateMinHeight: CGFloat = 300

    var body: some View {
        let displayed = tracks
        let visible = !downloads.isReady && downloads.errorMessage == nil ? [] : displayed
        TrackListScrollView(trackIDs: visible.map(\.id), spacing: Theme.Layout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader). The 16pt stack spacing + the header
                // row's 10pt top padding = a 26pt gap below it.
                PageTitleHeader(title: pageTitle)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                if isSelecting { selectionHeader(tracks: displayed) } else { header(tracks: displayed) }

                if !downloads.isReady, downloads.errorMessage == nil {
                    // Skeleton rows in the track-row shape (see
                    // SongRowsSkeleton): the bare spinner read as a
                    // stall on a page whose rows are the content.
                    SongRowsSkeleton(rows: 4)
                } else if let error = downloads.errorMessage, displayed.isEmpty {
                    ErrorStateView(message: error) { Task { await downloads.start(); await downloads.refreshLibrary() } }
                        .frame(minHeight: Self.stateMinHeight)
                } else if displayed.isEmpty {
                    EmptyStateView(icon: "arrow.down.circle", title: "还没有下载歌曲",
                                   subtitle: "在歌曲菜单或歌单页面选择下载，即可离线收听")
                        .frame(minHeight: Self.stateMinHeight)
                }
            }
        } rows: { layout in
            TrackListView(tracks: visible, source: .none, selection: isSelecting ? $selectedIDs : nil,
                          layout: layout)
                .disabled(isRemoving)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // NavigationStack keeps its previous page behind this destination.
        // The destination's wallpaper layer (DestinationsModifier) is the
        // surface: transparent scroll content shows the photo, not the
        // previous list. The artwork tint goes on top of it when there is
        // a cover; with no cover the photo shows instead of a flat color.
        .detailArtworkBackground(visible.first?.album.picUrl)
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle(pageTitle)
        #endif
        .task { await downloads.start(); await downloads.refreshLibrary() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                    selectedIDs = []
                    isSelecting.toggle()
                }
                .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                .accessibilityIdentifier("select-downloads")
            }
        }
        .onChange(of: displayed.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
            if ids.isEmpty { isSelecting = false }
        }
        .alert("移除所选的 \(pendingRemoval.count) 首下载？", isPresented: $confirmRemoval) {
            Button("移除下载", role: .destructive) { removeSelection() }
            Button("取消", role: .cancel) {}
        } message: { Text("歌曲仍会保留在歌单中。") }
        // Landscape Cover Flow (Phase 9, N11): the downloads on this
        // page. Only the root page publishes: a collection embedded in
        // an album page leaves that destination to the album's own queue.
        .phoneCoverFlow(title: pageTitle, tracks: visible,
                        isLoading: !downloads.isReady && downloads.errorMessage == nil,
                        cover: visible.first?.album.picUrl,
                        source: .none, context: nil, enabled: collectionID == nil)
    }

    private func selectionHeader(tracks: [Track]) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("已选择 \(selectedIDs.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.small)
            let ids = Set(tracks.map(\.id))
            let allSelected = !ids.isEmpty && ids.isSubset(of: selectedIDs)
            Button(allSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                selectedIDs = allSelected ? [] : ids
            }
            .keyboardShortcut("a", modifiers: .command)
            .accessibilityIdentifier("select-all-downloads")
            Button("移除下载", role: .destructive) {
                pendingRemoval = selectedIDs.intersection(ids)
                confirmRemoval = true
            }
            .foregroundStyle(Theme.destructiveText)
            .disabled(selectedIDs.isEmpty)
            .accessibilityIdentifier("remove-selected-downloads")
        }
        .font(Theme.Typography.caption.weight(.medium))
        .buttonStyle(.borderless)
        .disabled(isRemoving)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Layout.sectionHeaderSpacing)
    }

    private func removeSelection() {
        let ids = pendingRemoval
        guard !ids.isEmpty else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            selectedIDs.subtract(ids)
            pendingRemoval = []
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }

    /// One header layout on every width: count on its own line, actions
    /// below it — the same height in selection and normal mode.
    private func header(tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            songCount(tracks: tracks)
            actionRow(tracks: tracks)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Layout.sectionHeaderSpacing)
    }

    private func songCount(tracks: [Track]) -> some View {
        Text("已下载 \(tracks.count) 首")
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func actionRow(tracks: [Track]) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            downloadQueueButton
            playAllButton(tracks: tracks)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var downloadQueueButton: some View {
        Button {
            openDestination(.downloadTasks)
        } label: {
            HStack(spacing: Theme.Spacing.small) {
                Image(systemName: "arrow.down.circle")
                Text("下载任务")
                if pendingCount > 0 { Text("\(pendingCount)").monospacedDigit() }
            }
            .font(Theme.Typography.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Theme.Spacing.control)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.pressable)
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
}

/// Secondary download controls follow the music pages' spacing and row styling.
struct DownloadTasksView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var confirmCancelAll = false

    private var displayedJobs: [DownloadJob] {
        let jobs = downloads.pendingJobs
        return jobs.filter { $0.status.isWorking } + jobs.filter { !$0.status.isWorking }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the task row below drops its own.
                PageTitleHeader(title: "下载任务")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                HStack(spacing: Theme.Spacing.small) {
                    Text("任务：\(downloads.pendingJobs.count)")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    taskButton("全部暂停", icon: "pause.fill", enabled: downloads.pendingJobs.contains { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
                        Task { await downloads.pauseAll() }
                    }
                    taskButton("继续全部", icon: "play.fill", enabled: downloads.pendingJobs.contains { $0.status.canResume }) {
                        let count = downloads.pendingJobs.filter { $0.status.canResume }.count
                        MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                            Task { await downloads.resumeAll(allowsMetered: metered) }
                        }
                    }
                    Menu {
                        Button("重试失败任务") {
                            let count = downloads.pendingJobs.filter { [.failed, .unavailable].contains($0.status) }.count
                            MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                                Task { await downloads.resumeAll(failedOnly: true, allowsMetered: metered) }
                            }
                        }
                        Button("取消未完成任务", role: .destructive) { confirmCancelAll = true }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                    .fixedSize()
                    .accessibilityLabel("更多下载操作")
                    .disabled(downloads.pendingJobs.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                // iOS drops this: the in-content "下载任务" title header
                // above carries the page-top padding there.
                .padding(.top, Theme.Layout.sectionHeaderSpacing)
                #endif

                if downloads.pendingJobs.isEmpty {
                    EmptyStateView(icon: "arrow.down.circle", title: "暂无下载任务")
                        .frame(minHeight: DownloadedMusicView.stateMinHeight)
                } else {
                    LazyVStack(spacing: Theme.Spacing.small) {
                        ForEach(displayedJobs) { job in
                            DownloadTaskRow(job: job, manager: downloads, progress: downloads.progress)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("下载任务")
        #endif
        .task { await downloads.start() }
        .alert("取消未完成的下载？", isPresented: $confirmCancelAll) {
            Button("取消下载", role: .destructive) {
                Task { await downloads.cancelAll() }
            }
            Button("保留任务", role: .cancel) {}
        } message: { Text("已完成的下载会保留。") }
    }

    private func taskButton(_ title: LocalizedStringKey, icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Theme.Typography.caption.weight(.medium))
                .padding(.horizontal, Theme.Spacing.control).padding(.vertical, 6)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
    }
}

private struct DownloadTaskRow: View {
    let job: DownloadJob
    @ObservedObject var manager: DownloadManager
    @ObservedObject var progress: DownloadProgress
    @State private var isHovering = false
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 42
    private var waitsForWiFi: Bool {
        job.status == .waitingNetwork && manager.network.connected && !manager.network.permits(job)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: job.track.album.picUrl?.resizedImageURL(160), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(job.track.name).font(Theme.Typography.trackTitle).lineLimit(1)
                        if !job.track.artistNames.isEmpty {
                            Text(job.track.artistNames).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: Theme.Spacing.small)
                    if job.status.canResume {
                        control(job.status == .paused ? "play.fill" : "arrow.clockwise", title: "继续下载") {
                            MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: manager.network) { metered in
                                Task { await manager.resume(job.id, allowsMetered: metered) }
                            }
                        }
                    } else if [.queued, .resolving, .downloading].contains(job.status) {
                        control("pause.fill", title: "暂停下载") { Task { await manager.pause(job.id) } }
                    }
                    control("xmark", title: "取消下载") { Task { await manager.cancel(job.id) } }
                }
                let value = progress.values[job.id]
                let received = value?.received ?? job.receivedBytes
                let expected = value?.expected ?? job.expectedBytes
                // One progress rule: indeterminate spinner while queued or
                // resolving (a queued job must not look like a stuck one),
                // bar while downloading/waiting/paused, nothing when done.
                if [.queued, .resolving].contains(job.status) {
                    ProgressView().controlSize(.small)
                } else if [.downloading, .waitingNetwork, .paused].contains(job.status) {
                    if expected > 0 {
                        ProgressView(value: min(1, Double(received) / Double(expected)))
                            .tint(Theme.accent).controlSize(.small)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                HStack {
                    Text(job.errorMessage ?? (waitsForWiFi ? String(localized: "等待 Wi-Fi") : job.status.label))
                    Spacer(minLength: Theme.Spacing.small)
                    if expected > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))")
                            .monospacedDigit()
                    }
                }.font(Theme.Typography.badge).foregroundStyle(.secondary)
                if waitsForWiFi {
                    Button("使用当前网络下载") { Task { await manager.resume(job.id, allowsMetered: true) } }
                        .font(Theme.Typography.badge).buttonStyle(.plain).foregroundStyle(Theme.accentText)
                }
            }
        }
        .padding(Theme.Spacing.small)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
            .fill(isHovering ? Color.primary.opacity(0.06) : .clear))
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
    }

    private func control(_ icon: String, title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.callout.weight(.medium))
                // One 44pt hit area on both platforms (iOS and macOS).
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
    }
}

struct TrackDownloadActions: View {
    let track: Track
    var showsIcons = false
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @EnvironmentObject private var settings: SettingsManager

    private var job: DownloadJob? { downloads.jobsByTrackID[track.id] }

    /// The fresh-download gate (Phase 10 C): a track with no own
    /// platform download step and no enabled custom source has no path
    /// to an address, so no new download is offered here. Removal of a
    /// finished file and pause/cancel of a live transfer are job
    /// management, not a download offer, and stay ungated; a resumable
    /// job is gated because resume re-resolves, which fails the same
    /// way — the job stays retryable from the downloaded page.
    private var isDownloadOffered: Bool {
        MusicAPI.isDownloadOffered(for: track, hasEnabledCustomSources: customSources.hasEnabledSources)
    }

    var body: some View {
        if let job, job.status == .complete {
            Button(role: .destructive) { Task { await downloads.deleteLocalAudio(trackID: track.id) } } label: {
                actionLabel("移除下载", systemImage: "trash")
            }
        } else if let job, [.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains(job.status) {
            if job.status != .verifying {
                Button { Task { await downloads.pause(job.id) } } label: { actionLabel("暂停下载", systemImage: "pause") }
            }
            Button(role: .destructive) { Task { await downloads.cancel(job.id) } } label: {
                actionLabel("取消下载", systemImage: "xmark")
            }
        } else if let job, job.status.canResume, isDownloadOffered {
            Button { resume(job) } label: { actionLabel("继续下载", systemImage: "play") }
        } else if isDownloadOffered {
            Button { enqueue() } label: { actionLabel("下载", systemImage: "arrow.down.circle") }
                .contextMenu { DownloadQualityMenu { enqueue(quality: $0) } }
        }
    }

    @ViewBuilder
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if showsIcons { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }

    private func resume(_ job: DownloadJob) {
        MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
            Task { await downloads.resume(job.id, allowsMetered: metered) }
        }
    }

    private func enqueue(quality: AudioQuality? = nil) {
        // No login gate: downloads belong to the device, so they work
        // for guests too.
        MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
            Task { await downloads.enqueue(track: track, quality: (quality ?? settings.preferredDownloadQuality).rawValue, allowsMetered: metered) }
        }
    }
}

struct DownloadCollectionButton: View {
    let tracks: [Track]
    let owner: String
    let name: String
    var enabled = true
    var compact = false
    /// Renders as a text row (plus pause/resume/stop/remove rows) for use
    /// inside a Menu, like the more menus elsewhere.
    var menuPresentation = false
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var progress = DownloadManager.shared.progress
    @ObservedObject private var customSources = CustomSourceStore.shared
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.openDestination) private var openDestination
    @State private var isSubmitting = false
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var isRemoving = false

    private var collectionJobs: [DownloadJob] { downloads.jobs.filter { $0.owners.contains(owner) } }
    private var downloadedIDs: Set<Int> {
        downloads.downloadedTrackIDs.intersection(tracks.map(\.id))
    }
    private var isComplete: Bool {
        !tracks.isEmpty && Set(tracks.map(\.id)).count == downloadedIDs.count
    }
    private var removalTitle: String {
        owner.hasPrefix("album:") ? String(localized: "要移除此专辑的所有下载吗？") : String(localized: "要移除此歌单的所有下载吗？")
    }
    private var removalAction: String {
        owner.hasPrefix("album:") ? String(localized: "移除专辑下载") : String(localized: "移除歌单下载")
    }
    private var isActive: Bool { collectionJobs.contains { $0.status.isInProgress } }
    private var canResume: Bool { collectionJobs.contains { $0.status.canResume && $0.status != .waitingNetwork } }
    /// Whether the button is offered at all (Phase 10 C): some track in
    /// the collection has a download path, or an enabled custom source
    /// may serve one. An empty collection is still loading, so it stays
    /// as it is (disabled until `enabled`). A running transfer or
    /// finished files keep the button for pause/cancel/remove even when
    /// nothing new can download; a merely resumable job does not — its
    /// resume re-resolves and fails the same way, and the job stays
    /// retryable from the downloaded page.
    private var showsButton: Bool {
        tracks.isEmpty
            || MusicAPI.isDownloadOffered(for: tracks, hasEnabledCustomSources: customSources.hasEnabledSources)
            || isActive || isComplete
    }
    private var fraction: Double? {
        let ids = Set(tracks.map(\.id))
        guard !ids.isEmpty else { return nil }
        let jobs = Dictionary(collectionJobs.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        let saved = downloadedIDs
        let total = ids.reduce(0.0) { sum, id in
            sum + (jobs[id].flatMap { progress.fraction(for: $0) } ?? (saved.contains(id) ? 1 : 0))
        }
        return total > 0 ? total / Double(ids.count) : nil
    }
    private var title: String {
        if isActive || isSubmitting { return String(localized: "停止下载") }
        if canResume { return String(localized: "继续下载") }
        if isComplete { return removalAction }
        return String(localized: "下载全部")
    }

    /// A fresh download, where a tier can be chosen; stop, resume and remove stay plain actions.
    private var offersQualityChoice: Bool {
        !isActive && !canResume && !isComplete && enabled && !tracks.isEmpty && !isSubmitting && !isRemoving
    }

    var body: some View {
        if showsButton {
            buttonContent
        }
    }

    private var buttonContent: some View {
        Group {
            if menuPresentation && offersQualityChoice {
                DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
                    .accessibilityIdentifier("collection-download-\(owner)")
            } else {
                Button(action: activate) {
                if menuPresentation {
                    Label(title, systemImage: isActive ? "stop.circle"
                        : (isComplete ? "checkmark.circle" : "arrow.down.circle"))
                } else {
                    DownloadButtonIcon(isActive: isActive || isSubmitting, isComplete: isComplete && !canResume && !isActive,
                                       progress: fraction, size: compact ? 21 : 19, symbolSize: compact ? 16 : 14,
                                       completedSymbol: "checkmark")
                        .foregroundStyle(Theme.accentText)
                        .frame(width: compact ? 38 : 34, height: compact ? 38 : 34)
                        .background(.primary.opacity(0.06), in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(title)
            .accessibilityIdentifier("collection-download-\(owner)")
            .help(title)
            .disabled(isSubmitting || isRemoving || (!isActive && !canResume && (!enabled || tracks.isEmpty)))
            .alert(removalTitle, isPresented: $confirmRemoval) {
                Button("移除下载", role: .destructive) { removeDownloads() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("其他歌单中的相同歌曲也会移除下载。")
            }
            .contextMenu {
                if !menuPresentation { auxiliaryActions }
            }
            if menuPresentation { auxiliaryActions }
            }
        }
    }

    @ViewBuilder
    private var auxiliaryActions: some View {
            if !menuPresentation, offersQualityChoice {
                DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
            }
            if collectionJobs.contains(where: { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
                Button("暂停下载") {
                    Task { await downloads.pauseCollection(owner) }
                }
            }
            if canResume {
                Button("继续下载") {
                    let count = collectionJobs.filter { $0.status.canResume }.count
                    MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                        Task { await downloads.resumeCollection(owner, allowsMetered: metered) }
                    }
                }
            }
            if isActive || canResume {
                Button("停止下载") {
                    Task { await downloads.cancelCollection(owner) }
                }
            }
            if !downloadedIDs.isEmpty {
                Button(removalAction, role: .destructive) { requestRemoval() }
            }
            Button("下载任务") { openDestination(.downloadTasks) }
    }

    private func activate() { activate(quality: nil) }

    private func activate(quality: AudioQuality?) {
        guard !isSubmitting, !isRemoving else { return }
        if quality == nil && !isActive && !canResume && isComplete { requestRemoval(); return }
        // No login gate: downloads belong to the device, so they work
        // for guests too.
        if isActive {
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.cancelCollection(owner)
            }
            return
        }
        let level = (quality ?? settings.preferredDownloadQuality).rawValue
        MeteredDownloadCenter.shared.request(bulk: true, count: tracks.count, network: downloads.network) { metered in
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.resumeCollection(owner, allowsMetered: metered)
                await downloads.enqueue(tracks: tracks, owner: owner, name: name,
                                        quality: level, allowsMetered: metered)
            }
        }
    }

    private func requestRemoval() {
        pendingRemoval = downloadedIDs
        guard !pendingRemoval.isEmpty else { return }
        confirmRemoval = true
    }

    private func removeDownloads() {
        let ids = pendingRemoval
        guard !ids.isEmpty, !isRemoving else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            pendingRemoval = []
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }
}
