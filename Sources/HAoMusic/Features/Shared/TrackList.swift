import Combine
import SwiftUI

enum TrackRowStyle {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact

    /// One row height for every style:
    /// 68pt compact, 56pt desktop. Album rows used to be shorter (50 / 46)
    /// for the same two-line content.
    /// Mirrored by HomeToplistsSection.chartRowHeight and SongRowsSkeleton:
    /// change those in the same commit, or the home chart cards (reserved
    /// height) and the song-row skeletons drift from real rows.
    var desktopRowHeight: CGFloat { 56 }
}

enum RecommendationContext {
    case daily
    case radar
}

/// One row's slice of playback / like state.
///
/// TrackRow used to observe the whole PlayerService + AccountStore, so
/// every queue edit, pause, like or library load re-evaluated every
/// visible row. This subscribes only to the three values a row reads —
/// whether this track is current, whether the playing indicator should
/// animate, whether this track is liked — each deduplicated, so unrelated
/// changes never reach the row. Actions (play next, toggle like) go
/// through the shared stores directly and need no observation.
/// Rebound rows (macOS native-table cell reuse rebinds the row graph to
/// a new song without recreating it) re-point the subscriptions via
/// `retarget(to:)`; see the `onChange(of: track.id)` in TrackRow.
@MainActor
private final class TrackRowPlaybackState: ObservableObject {
    @Published private(set) var isCurrent = false
    @Published private(set) var indicatorAnimating = false
    @Published private(set) var isLiked = false

    private var cancellables: Set<AnyCancellable> = []

    init(trackID: Int) {
        retarget(to: trackID)
    }

    func retarget(to trackID: Int) {
        cancellables.removeAll()
        let player = PlayerService.shared
        // NOTE: `assign(to: &$isCurrent)` returns Void, not an
        // AnyCancellable — it cannot be stored or cancelled, so a
        // retarget could never drop the old subscriptions. sink +
        // [weak self] keeps the subscription cancellable (and avoids
        // the self -> cancellables -> subscriber -> self retain cycle
        // that `assign(to:on:)` would build); the Task hop keeps the
        // write on the main actor.
        player.$currentTrack
            .map { $0?.id == trackID }
            .removeDuplicates()
            .sink { [weak self] value in
                Task { @MainActor in self?.isCurrent = value }
            }
            .store(in: &cancellables)
        player.$isPlaying
            .combineLatest(player.$showNowPlaying)
            .map { isPlaying, showNowPlaying in isPlaying && !showNowPlaying }
            .removeDuplicates()
            .sink { [weak self] value in
                Task { @MainActor in self?.indicatorAnimating = value }
            }
            .store(in: &cancellables)
        AccountStore.shared.$likedTrackIDs
            .map { $0.contains(trackID) }
            .removeDuplicates()
            .sink { [weak self] value in
                Task { @MainActor in self?.isLiked = value }
            }
            .store(in: &cancellables)
    }
}

// MARK: - Row

struct TrackRow: View {
    /// Shared with the home chart header to keep its disclosure on the rank centerline.
    static let chartRankColumnWidth: CGFloat = 52

    let track: Track
    let index: Int
    var style: TrackRowStyle = .full
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReplaced: ((Track) -> Void)?
    /// Set when the row offers a remove action of its own (local songs):
    /// the long-press menu shows "移除" only when this is provided.
    var onRemove: (() -> Void)?
    /// Chart rank (1-based). Set on ranking rows: the leading index hides and
    /// the trailing column shows the rank + movement instead of the duration.
    var chartRank: Int?
    var chartGrowthRatio: Double?
    var previousChartRank: Int?
    /// Other platforms' copies of this track (merged search): the
    /// long-press menu offers each as "在{平台}播放". Empty outside
    /// merged search — the menu section only appears with versions.
    var versions: [AggregateHit<Track>] = []
    /// Plays one of `versions` in the shown track's queue place.
    var onPlayVersion: ((Track) -> Void)?
    let onPlay: () -> Void

    /// Narrow playback/like state (see TrackRowPlaybackState): the row
    /// no longer observes the whole PlayerService + AccountStore.
    @StateObject private var rowState: TrackRowPlaybackState
    @Environment(\.openDestination) private var openDestination
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .body) private var trackArtworkSize: CGFloat = 52
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = 68
    // Native cells retain this view graph when rebound to another song. Scope
    // transient state and asynchronous completions to the song they belong to.
    @State private var hoveredTrackID: Int?
    @State private var addToPlaylistTrack: Track?
    @State private var commentsTrack: Track?
    @State private var replacingRecommendationIDs: Set<Int> = []
    /// Only this track's download state, so another row's transfer cannot
    /// re-evaluate this body four times a second.
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, index: Int, style: TrackRowStyle = .full, playability: TrackPlayability = .playable,
         trailingText: String? = nil, removableFromPlaylistID: Int? = nil, onRemoved: (() -> Void)? = nil,
         onRecommendationReplaced: ((Track) -> Void)? = nil,
         chartRank: Int? = nil, previousChartRank: Int? = nil, chartGrowthRatio: Double? = nil,
         onRemove: (() -> Void)? = nil,
         versions: [AggregateHit<Track>] = [],
         onPlayVersion: ((Track) -> Void)? = nil,
         onPlay: @escaping () -> Void) {
        self.track = track
        self.index = index
        self.style = style
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onRecommendationReplaced = onRecommendationReplaced
        self.onRemove = onRemove
        self.chartRank = chartRank
        self.previousChartRank = previousChartRank
        self.chartGrowthRatio = chartGrowthRatio
        self.versions = versions
        self.onPlayVersion = onPlayVersion
        self.onPlay = onPlay
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
        _rowState = StateObject(wrappedValue: TrackRowPlaybackState(trackID: track.id))
    }

    private var isCurrent: Bool { rowState.isCurrent }
    /// A song imported on this device: no download, like, playlist or
    /// share affordances apply to it (see likeAndDuration, contextMenuItems).
    private var isLocal: Bool { LocalMusicStore.shared.isLocal(track.id) }
    private var isHovering: Bool { hoveredTrackID == track.id }
    private var isReplacingRecommendation: Bool { replacingRecommendationIDs.contains(track.id) }
    private var isOffline: Bool { downloadState.isOffline }
    private var isPlayable: Bool { playability == .playable || isOffline }
    private var needsNetwork: Bool { downloadState.needsNetwork }
    private var showsArtwork: Bool { style != .albumTrack }

    private var hidesLeadingIndex: Bool {
        // Chart rows show the rank in the trailing column, not up front.
        if chartRank != nil { return true }
        #if os(iOS)
        return isCompact && showsArtwork
        #else
        return false
        #endif
    }

    private var isCompact: Bool {
        #if os(iOS)
        return LayoutSizeClass.isCompact(horizontal: horizontalSizeClass, vertical: verticalSizeClass,
                                         fallback: UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return false
        #endif
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            if !hidesLeadingIndex {
                leadingIndicator
            }

            if showsArtwork {
                artwork
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                HStack(spacing: 6) {
                    Text(track.name)
                        .font(Theme.Typography.trackTitle)
                        .foregroundStyle(isCurrent ? Theme.accentText : .primary)
                        .lineLimit(1)
                    if let subtitle = track.subtitle, !isCompact {
                        Text("(\(subtitle))")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if track.fee == 1 {
                        VIPBadge()
                    }
                }
                if chartRank != nil, !track.album.name.isEmpty {
                    // Chart rows read "artist - album".
                    Text("\(track.artistNames) - \(track.album.name)")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    artistLinks
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                if track.album.id != 0, !track.album.name.isEmpty {
                    Button {
                        openDestination(.album(track.album.id, nil))
                    } label: {
                        Text(track.album.name)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑：\(track.album.name)")
                    .frame(maxWidth: 220, alignment: .leading)
                } else if !track.album.name.isEmpty {
                    Text(track.album.name)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                } else {
                    // No album name: keep the column's width so rows stay
                    // aligned, but show nothing instead of an empty label.
                    Color.clear
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if let reason = playability.reason, !isOffline {
                Text(reason)
                    .font(Theme.Typography.badge)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, Theme.Spacing.tight)
                    .padding(.vertical, Theme.Spacing.micro)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.badge))
            }

            if let trailingText {
                Text(trailingText)
                    .font(Theme.Typography.badge.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            likeAndDuration
                .padding(.leading, isCompact ? Theme.Spacing.control : 0)
        }
        .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
        .padding(.vertical, isCompact ? 6 : Theme.Spacing.tight)
        // Keep the row and its virtual scroll extent in agreement (#3).
        .frame(height: rowHeight)
        .opacity(isPlayable && !needsNetwork ? 1 : 0.45)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.06) : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            // Scrolling moves many rows beneath the pointer. Avoid starting a
            // new implicit animation for every row crossed during a scroll.
            hoveredTrackID = hovering ? track.id : nil
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            playSelectedTrack()
        }
        #else
        .onTapGesture {
            playSelectedTrack()
        }
        #endif
        .contextMenu { contextMenuItems }
        .sheet(item: $addToPlaylistTrack) { selectedTrack in
            AddToPlaylistSheet(track: selectedTrack)
        }
        .sheet(item: $commentsTrack) { selectedTrack in
            SongCommentsView(track: selectedTrack)
        }
        .onChange(of: track.id) { _ in
            hoveredTrackID = nil
            addToPlaylistTrack = nil
            commentsTrack = nil
            rowState.retarget(to: track.id)
        }
    }

    private func playSelectedTrack() {
        if needsNetwork { ToastCenter.shared.show(String(localized: "此歌曲需要联网播放")) }
        else if isPlayable { onPlay() }
    }

    @ViewBuilder
    private var artwork: some View {
        #if os(iOS)
        Button(action: onPlay) {
            artworkImage
        }
        .buttonStyle(.plain)
        .disabled(!isPlayable)
        .accessibilityLabel("播放：\(track.name)")
        #else
        if track.album.id != 0, !track.album.name.isEmpty {
            Button {
                openDestination(.album(track.album.id, nil))
            } label: {
                artworkImage
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        } else {
            artworkImage
        }
        #endif
    }

    @ViewBuilder
    private var artworkImage: some View {
        if isCompact {
            RetryableArtworkImage(url: track.album.picUrl?.resizedImageURL(160), compact: true)
                .frame(width: trackArtworkSize, height: trackArtworkSize)
                .overlay(alignment: .bottomTrailing) {
                    if hidesLeadingIndex, isCurrent {
                        PlayingIndicator(animating: rowState.indicatorAnimating)
                            .padding(Theme.Spacing.tight)
                            .background(
                                .ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: Theme.Spacing.tight, style: .continuous)
                            )
                            .padding(Theme.Spacing.tight)
                    }
                }
                .compositingGroup()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else {
            RetryableArtworkImage(url: track.album.picUrl?.resizedImageURL(160), compact: true)
                .frame(width: trackArtworkSize, height: trackArtworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
    }

    @ViewBuilder
    private var artistLinks: some View {
        #if os(iOS)
        if !track.artistNames.isEmpty {
            Text(track.artistNames)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        #else
        let artists = track.artists.filter { $0.id != 0 && !$0.name.isEmpty }
        if artists.isEmpty {
            if !track.artistNames.isEmpty {
                Text(track.artistNames)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            HStack(spacing: 0) {
                ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                    if index > 0 {
                        Text(" / ")
                    }
                    Button {
                        openDestination(.artist(artist.id, nil))
                    } label: {
                        Text(artist.name)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
            }
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        #endif
    }

    private var rowHeight: CGFloat {
        isCompact ? compactRowHeight : style.desktopRowHeight
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        ZStack {
            if isCurrent {
                PlayingIndicator(animating: rowState.indicatorAnimating)
            } else if isHovering, isPlayable {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else {
                Text(String(index))
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 28)
    }

    private var likeAndDuration: some View {
        HStack(spacing: Theme.Spacing.small) {
            // Local songs are already on this device: no download button.
            if !isLocal {
                #if os(macOS)
                // A saved track already keeps the button visible through its own state.
                TrackDownloadButton(track: track, isVisible: isHovering)
                    // Keep download confirmation and in-flight button state bound
                    // to their original song without replacing the whole row.
                    .id(track.id)
                #else
                // No hover on touch: the playing row shows its download
                // affordance; every other row keeps it for a download in
                // progress or a downloaded track (via the button's own state),
                // and the context menu. The heart next to it is always visible.
                TrackDownloadButton(track: track, isVisible: isCurrent)
                #endif
            }
            if let chartRank {
                chartRankColumn(rank: chartRank)
            } else {
                // Local songs have no platform identity to like.
                if !isLocal {
                    let liked = rowState.isLiked
                    Button {
                        Task { await AccountStore.shared.toggleLike(trackID: track.id) }
                    } label: {
                        Image(systemName: liked ? "heart.fill" : "heart")
                            .font(.system(size: 12))
                            .foregroundStyle(liked ? AnyShapeStyle(Theme.accentText) : AnyShapeStyle(.secondary))
                    }
                    .buttonStyle(.pressable)
                    .frame(width: 28, height: 28)
                    #if os(iOS)
                    // No hover on touch: an unliked track still shows its heart,
                    // quieter, so the affordance is discoverable.
                    .opacity(liked ? 1 : 0.45)
                    #else
                    .opacity(liked || isHovering ? 1 : 0)
                    #endif
                }

                Text(Formatters.duration(track.duration))
                    .font(Theme.Typography.badge.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 36, alignment: .trailing)
            }
        }
    }

    /// Ranking column: the rank number (red for the top 3, gray after) with
    /// the movement underneath — growth %, NEW, rank change, or —.
    private func chartRankColumn(rank: Int) -> some View {
        ZStack(alignment: .center) {
            if isCurrent {
                PlayingIndicator(animating: rowState.indicatorAnimating)
            } else {
                VStack(alignment: .center, spacing: Theme.Spacing.micro) {
                    Text(String(rank))
                        .font(Theme.Typography.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(rank <= 3 ? Theme.accentText : Color.secondary)
                    chartMovement(rank: rank)
                }
            }
        }
        .frame(width: Self.chartRankColumnWidth, alignment: .center)
    }

    @ViewBuilder
    private func chartMovement(rank: Int) -> some View {
        if let ratio = chartGrowthRatio, ratio.isFinite {
            HStack(spacing: Theme.Spacing.micro) {
                if ratio != 0 {
                    Image(systemName: ratio > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                        .font(.system(size: 7))
                }
                Text("\(abs(ratio).formatted(.number.precision(.fractionLength(0...1))))%")
                    .font(Theme.Typography.badge.monospacedDigit())
            }
            .foregroundStyle(ratio > 0 ? Theme.accentText : ratio < 0 ? Color.green : Color.secondary)
            .accessibilityLabel("涨跌幅 \(ratio.formatted())%")
        } else if let previousChartRank {
            if previousChartRank <= 0 {
                Text("NEW")
                    .font(Theme.Typography.badge.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .accessibilityLabel("新上榜")
            } else {
                let change = previousChartRank - rank
                HStack(spacing: Theme.Spacing.micro) {
                    if change != 0 {
                        Image(systemName: change > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                            .font(.system(size: 7))
                    }
                    Text(change == 0 ? "—" : String(abs(change)))
                        .font(Theme.Typography.badge.monospacedDigit())
                }
                .foregroundStyle(change > 0 ? Theme.accentText : change < 0 ? Color.green : Color.secondary)
                .accessibilityLabel(change == 0 ? "排名不变" : "\(change > 0 ? "上升" : "下降") \(abs(change)) 名")
            }
        } else {
            Text("—")
                .font(Theme.Typography.badge)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("暂无排名变化数据")
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if isLocal {
            // A song imported on this device: only play, play next, and
            // remove. Download / like / add-to-playlist / share have no
            // meaning for it; the remaining entries below are already
            // excluded for it by their own guards (negative id, album id 0,
            // artist id 0), so they are not listed here either.
            Button("播放") { onPlay() }
            Button("下一首播放") {
                PlayerService.shared.addToPlayNext(track)
            }
            if let onRemove {
                Button("移除", role: .destructive) { onRemove() }
            }
        } else {
        Button("播放") { onPlay() }
        TrackDownloadActions(track: track)
        Button("下一首播放") {
            PlayerService.shared.addToPlayNext(track)
        }
        // Other platforms' copies of this recording (merged search):
        // one entry per platform that has it, never the shown copy.
        // No section when this is the only copy — a version menu with
        // a single entry would only restate the row itself.
        let otherVersions = versions.filter { $0.item.id != track.id }
        if !otherVersions.isEmpty, let onPlayVersion {
            Divider()
            ForEach(otherVersions, id: \.item.id) { hit in
                Button("在\(hit.provider.name)播放") {
                    onPlayVersion(hit.item)
                }
            }
        }
        Divider()
        let liked = rowState.isLiked
        Button(liked ? String(localized: "从「我喜欢」中移除") : String(localized: "添加到「我喜欢」")) {
            Task { await AccountStore.shared.toggleLike(trackID: track.id) }
        }
        Button("收藏到歌单…") {
            addToPlaylistTrack = track
        }
        if let pid = removableFromPlaylistID {
            Button("从歌单中删除", role: .destructive) {
                Task {
                    do {
                        try await MusicAPI.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
        }
        if !rowState.isLiked, let onRecommendationReplaced {
            Button(String(localized: "不感兴趣")) {
                guard !isReplacingRecommendation else { return }
                let trackID = track.id
                replacingRecommendationIDs.insert(trackID)
                Task {
                    defer { replacingRecommendationIDs.remove(trackID) }
                    do {
                        let replacement = try await MusicAPI.dislikeRecommendedSong(id: track.id)
                        onRecommendationReplaced(replacement)
                        ToastCenter.shared.show(String(localized: "已减少推荐"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            .disabled(isReplacingRecommendation)
        }
        TrackBlacklistMenu(track: track)
        SongCommentsMenuButton(track: track) {
            commentsTrack = track
        }
        Divider()
        if track.album.id != 0 {
            Button("查看专辑") {
                openDestination(.album(track.album.id, nil))
            }
        }
        ForEach(track.artists.filter { $0.id != 0 && !$0.name.isEmpty }.prefix(3)) { artist in
            Button("查看歌手：\(artist.name)") {
                openDestination(.artist(artist.id, nil))
            }
        }
        Divider()
        // The copied link is a NetEase song page: platform tracks carry
        // stable negative ids, for which that URL is a dead link, so the
        // entry only appears for NetEase ids.
        if track.id > 0 {
            Button("复制链接") {
                Platform.copyToPasteboard(string: Upstream.songPageURL(id: track.id)?.absoluteString ?? "")
                ToastCenter.shared.show(String(localized: "链接已复制"))
            }
        }
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool

    var body: some View {
        SpectrumBars(animating: animating)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            animating ? start() : stop()
        }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        #endif
        buildBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { timer?.invalidate() }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars() {
        guard let host = hostLayer else { return }
        let color = PlatformColor(Theme.accent).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        startedAt = CACurrentMediaTime()
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold still through that rather than animating,
            // which reads as a glitch right as a song starts.
            live = spectrum.isLive
            guard live else {
                apply(scaleForAll: Self.minHeight / Self.maxHeight)
                return
            }
        case .untappable:
            live = false
        case .idle, .preparing:
            // Not yet known whether this source can be tapped.
            apply(scaleForAll: Self.minHeight / Self.maxHeight)
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    private func apply(scaleForAll scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

struct TrackListView: View {
    enum Layout {
        case stack
        #if os(macOS)
        /// One reusable native table cell, retaining the complete playback queue.
        case singleRow(Int)
        #endif
    }

    private let rowSpacing: CGFloat = 1

    let tracks: [Track]
    var style: TrackRowStyle = .full
    var privileges: [Int: TrackPrivilege] = [:]
    var source: PlaySource = .none
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    /// Row-level remove action for local songs (long-press menu "移除").
    var onRemove: ((Track) -> Void)?
    var recommendationContext: RecommendationContext?
    var onRecommendationReplaced: ((Track, Track) -> Void)?
    var selection: Binding<Set<Int>>?
    var layout: Layout = .stack
    /// What a row tap plays, starting at that row; defaults to `tracks`. A
    /// search shows a subset but passes the whole list, so a result plays in
    /// its place in the playlist rather than as a queue of matches.
    var queue: [Track]?
    /// Other platforms' copies of each track, keyed by every copy's id
    /// (merged search): the row's long-press menu offers them as
    /// "在{平台}播放". Empty everywhere else — no menu section appears.
    var versions: [Int: [AggregateHit<Track>]] = [:]
    /// Trailing badge per track id (e.g. the platform a merged row came
    /// from — Phase 5 aggregate pages). Empty everywhere else.
    var rowTrailingText: [Int: String] = [:]

    // Playback state belongs to TrackRow; the list only starts playback.
    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore

    @ViewBuilder
    var body: some View {
        switch layout {
        case .stack:
            LazyVStack(spacing: rowSpacing) { rows(in: tracks.indices) }
        #if os(macOS)
        case .singleRow(let index):
            // The native table already provides one reusable cell. A keyed
            // ForEach here would discard the entire row graph on every reuse.
            row(at: index)
        #endif
        }
    }

    private func rows(in range: Range<Int>) -> some View {
        ForEach(range.map { (index: $0, track: tracks[$0]) }, id: \.track.id) { index, _ in
            row(at: index)
        }
    }

    private func row(at index: Int) -> some View {
        let track = tracks[index]
        let recommendationHandler = onRecommendationReplaced
        let row = TrackRow(
            track: track,
            index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
            style: style,
            playability: playability(of: track),
            trailingText: rowTrailingText[track.id],
            removableFromPlaylistID: removableFromPlaylistID,
            onRemoved: { onRemoved?(track) },
            onRecommendationReplaced: recommendationContext == nil || recommendationHandler == nil
                ? nil
                : { replacement in recommendationHandler?(track, replacement) },
            onRemove: onRemove == nil ? nil : { onRemove?(track) },
            versions: versions[track.id] ?? [],
            onPlayVersion: { version in self.playVersion(shown: track, version: version) }
        ) {
            player.play(tracks: playableTracks, source: source, startAt: track,
                        context: context)
        }
        return VStack(spacing: 0) {
            if let selection {
                let selected = selection.wrappedValue.contains(track.id)
                Button {
                    if selected { selection.wrappedValue.remove(track.id) }
                    else { selection.wrappedValue.insert(track.id) }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? Theme.accentText : Color.secondary)
                            .frame(width: 32)
                        row.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                    .background(Theme.accent.opacity(selected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: Theme.Radius.standard))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(track.artistNames.isEmpty ? Text(track.name) : Text("\(track.name), \(track.artistNames)"))
                .accessibilityValue(selected ? Text("已选择") : Text("未选择"))
                .accessibilityIdentifier("select-download-\(track.id)")
            } else { row }
        }
    }

    private var playableTracks: [Track] {
        (queue ?? tracks).filter { playability(of: $0) == .playable }
    }

    /// Play another platform's copy of the shown track: the copy takes
    /// the shown track's place in the queue, so the rest of the queue
    /// is untouched and playback starts at the copy. When the shown
    /// track is not in the playable queue (a VIP-locked row, or a
    /// search subset), the copy plays on its own.
    private func playVersion(shown: Track, version: Track) {
        var queue = playableTracks
        if let index = queue.firstIndex(of: shown) {
            queue[index] = version
            player.play(tracks: queue, source: source, startAt: version, context: context)
        } else {
            player.play(tracks: [version], source: source, startAt: version, context: context)
        }
    }

    private func playability(of track: Track) -> TrackPlayability {
        // Read, not observed: each row watches its own download state, so a
        // transfer elsewhere must not rebuild the whole list.
        if DownloadManager.shared.offlineTracksByID[track.id] != nil { return .playable }
        // With unblock enabled, gray tracks resolve from third-party sources.
        if SettingsManager.shared.canResolveUnblockedTracks { return .playable }
        return track.playability(
            privilege: privileges[track.id],
            isLoggedIn: account.isLoggedIn,
            vipType: account.vipType
        )
    }
}

// MARK: - Add to playlist

struct AddToPlaylistSheet: View {
    let track: Track

    @EnvironmentObject private var account: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var creating = false
    @State private var busyPlaylistID: Int?
    @State private var statusMessage: String?
    @State private var showRefreshPlaylists = false

    private var isBusy: Bool { creating || busyPlaylistID != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("收藏到歌单")
                .font(Theme.Typography.cardTitle)
                .padding(Theme.Spacing.component)
            if let statusMessage {
                Text(statusMessage)
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.component)
                    .padding(.bottom, Theme.Spacing.control)
                    .accessibilityIdentifier("addToPlaylistStatus")
            }
            if showRefreshPlaylists {
                Button("刷新歌单列表") {
                    showRefreshPlaylists = false
                    Task { await account.refreshLibrary() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.horizontal, Theme.Spacing.component)
                .padding(.bottom, Theme.Spacing.control)
            }
            Divider().opacity(0.4)
            if account.createdPlaylists.isEmpty {
                // 空列表分两种：真没歌单，还是曲库没加载出来。后者显示
                // 错误文案 + 重试，而不是一句“还没有创建歌单”。
                if let libraryError = account.libraryErrorMessage {
                    VStack(spacing: Theme.Spacing.control) {
                        Text(libraryError)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Spacing.component)
                        Button("刷新歌单列表") {
                            Task { await account.refreshLibrary() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 200)
                } else {
                    EmptyStateView(icon: "music.note.list", title: "还没有创建歌单")
                        .frame(height: 200)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(account.createdPlaylists) { playlist in
                            Button {
                                add(to: playlist)
                            } label: {
                                HStack(spacing: 10) {
                                    CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                                        .frame(width: 36, height: 36)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                                        Text(playlist.name)
                                            .font(Theme.Typography.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) 首")
                                            .font(Theme.Typography.badge)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if busyPlaylistID == playlist.id {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.interactiveRow)
                            // The sheet hands first responder to this row on
                            // open, and macOS 27 draws its blue focus ring
                            // there before a key has been pressed (#97).
                            .noFocusRing()
                            .disabled(isBusy)
                        }
                    }
                    .padding(Theme.Spacing.small)
                }
                .frame(height: 280)
            }
            Divider().opacity(0.4)
            HStack {
                TextField("新建歌单", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Button("创建并收藏") {
                    createAndAdd()
                }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || isBusy)
            }
            .padding(Theme.Spacing.control)
        }
        .frame(width: 340)
    }

    private func add(to playlist: PlaylistSummary) {
        guard !isBusy else { return }
        statusMessage = nil
        showRefreshPlaylists = false
        busyPlaylistID = playlist.id
        Task {
            defer { busyPlaylistID = nil }
            do {
                try await MusicAPI.playlistTracks(op: "add", playlistID: playlist.id, trackIDs: [track.id])
                await finishSuccess(playlistName: playlist.name)
            } catch {
                await finishFailure(error)
            }
        }
    }

    private func createAndAdd() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !isBusy else { return }
        statusMessage = nil
        showRefreshPlaylists = false
        creating = true
        Task {
            defer { creating = false }
            do {
                if let id = try await MusicAPI.createPlaylist(name: name, isPrivate: false) {
                    try await MusicAPI.playlistTracks(op: "add", playlistID: id, trackIDs: [track.id])
                    await finishSuccess(playlistName: name)
                }
            } catch {
                // 歌单可能其实已建（服务端已确认、只是回读慢）：给一个
                // “刷新歌单列表”按钮，别让用户直接再建一个重名的。
                await finishFailure(error, offersRefresh: true)
            }
        }
    }

    @MainActor
    private func finishSuccess(playlistName: String) async {
        let message = String(localized: "已收藏到「\(playlistName)」")
        // Dismiss first so the toast is not trapped behind this sheet or the
        // Now Playing cover (see #182).
        dismiss()
        ToastCenter.shared.show(message)
        await account.refreshLibrary()
    }

    @MainActor
    private func finishFailure(_ error: Error, offersRefresh: Bool = false) async {
        if PlaylistAddError.isAlreadyInPlaylist(error) {
            let message = String(localized: "歌单中已有此歌曲")
            dismiss()
            ToastCenter.shared.show(message)
            return
        }
        let message = error.localizedDescription
        statusMessage = message
        showRefreshPlaylists = offersRefresh
        ToastCenter.shared.show(message)
    }
}

enum PlaylistAddError {
    /// NetEase (and mirrored clients) report an already-present track with a
    /// business code or a Chinese/English "already exists" message.
    static func isAlreadyInPlaylist(_ error: Error) -> Bool {
        if case MusicAPIError.business(_, let message) = error,
           let message, looksLikeDuplicate(message) {
            return true
        }
        return looksLikeDuplicate(error.localizedDescription)
    }

    private static func looksLikeDuplicate(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return text.contains("重复")
            || text.contains("已存在")
            || text.contains("已在歌单")
            || lowered.contains("already")
            || lowered.contains("duplicate")
    }
}
