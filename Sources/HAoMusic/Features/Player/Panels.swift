import SwiftUI

// MARK: - Lyrics panel

struct LyricsPanel: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var blurGate = LyricBlurGate.shared

    @State private var activeIndex: Int?
    @State private var isUserScrolling = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Color.primary.opacity(0.08).frame(height: 0.5)
            content
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            Text("歌词")
                .font(Theme.Typography.cardTitle)
            Spacer()
            Button {
                player.activePanel = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.pressable)
            .frame(width: 44, height: 44)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.control)
    }

    @ViewBuilder
    private var content: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                // One inset rule for every lyrics list: half the viewport
                // above and below the lines, so the active line can sit
                // mid-viewport at any window size.
                GeometryReader { geo in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            Color.clear.frame(height: geo.size.height / 2)
                            ForEach(lyrics.lines) { line in
                                lyricLine(line, isActive: line.id == activeIndex,
                                          distance: activeIndex.map { line.id - $0 })
                                    .id(line.id)
                            }
                            Color.clear.frame(height: geo.size.height / 2)
                        }
                        .padding(.horizontal, Theme.Spacing.section)
                    }
                }
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    withAnimation(AppAnimation.spring) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
                .onAppear {
                    adoptCursor(proxy: proxy)
                }
                .onChange(of: player.currentTrack?.id) { _ in
                    activeIndex = nil
                    proxy.scrollTo(0, anchor: .top)
                }
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                    guard let activeIndex else { return }
                    withAnimation(reduceMotion ? nil : AppAnimation.spring) {
                        proxy.scrollTo(activeIndex, anchor: .center)
                    }
                }
            }
        } else if player.lyrics?.isInstrumental == true {
            EmptyStateView(icon: "music.quarternote.3", title: "纯音乐", subtitle: "请欣赏")
        } else if player.lyrics == nil, player.hasCurrentTrack {
            VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                SkeletonView().frame(height: 20)
                SkeletonView().frame(width: 220, height: 20)
                SkeletonView().frame(width: 160, height: 20)
                Text("歌词加载中…")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.section)
        } else {
            // No lyrics matched this song: show nothing.
            EmptyView()
        }
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(index, anchor: .center)
        }
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool, distance: Int?) -> some View {
        let visualDistance = LyricRowTreatment.clampedDistance(distance)
        let rowBlur = LyricRowTreatment.blur(
            distance: visualDistance, isBrowsing: isUserScrolling, reduceMotion: reduceMotion,
            increasedContrast: contrast == .increased, gateSuppressed: blurGate.suppressed
        )
        let rowOpacity = LyricRowTreatment.opacity(
            distance: visualDistance, isActive: isActive, isBrowsing: isUserScrolling,
            increasedContrast: contrast == .increased
        )
        return Button {
            player.seek(to: line.time)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: isActive ? 12 : 11))
                        .foregroundStyle(.secondary)
                }
                LyricText(
                    line: line,
                    size: isActive ? 16 : 14,
                    weight: isActive ? .bold : .medium,
                    // Core Text needs a resolved colour, so the hierarchical
                    // styles the other rows use are spelled out here. The row
                    // opacity below is the only dimming — the text itself
                    // renders at full strength.
                    color: .primary
                )
                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: isActive ? 12 : 11))
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(rowOpacity)
            .scaleEffect(LyricRowTreatment.scale(isActive: isActive, isBrowsing: isUserScrolling), anchor: .leading)
            .shadow(color: .white.opacity(isActive ? 0.14 : 0), radius: isActive ? 12 : 0)
            .animation(reduceMotion ? nil : AppAnimation.spring, value: rowOpacity)
            .blur(radius: rowBlur)
            .animation(reduceMotion || blurGate.suppressed ? nil : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.12), value: rowBlur)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: isUserScrolling)
    }
}

// MARK: - Queue panel

struct QueuePanel: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        VStack(spacing: 0) {
            header
            Color.primary.opacity(0.08).frame(height: 0.5)
            if let current = player.currentTrack {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        PlaybackHandoffList()
                            .padding(.bottom, Theme.Spacing.tight)
                        sectionLabel("正在播放")
                        QueueRow(track: current, isCurrent: true)

                        if !player.upcomingTracks.isEmpty {
                            sectionLabel("即将播放")
                                .padding(.top, Theme.Spacing.small)
                            ForEach(Array(player.upcomingTracks.prefix(100).enumerated()),
                                    id: \.offset) { index, track in
                                QueueRow(track: track, isCurrent: false, upcomingIndex: index)
                            }
                        }
                    }
                    .padding(Theme.Spacing.control)
                }
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: Theme.Spacing.control) {
                        PlaybackHandoffList()
                        EmptyStateView(icon: "list.bullet", title: "继续播放")
                    }
                    .padding(Theme.Spacing.control)
                }
            }
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            Text("播放队列")
                .font(Theme.Typography.cardTitle)
            Text("\(player.upcomingTracks.count + (player.hasCurrentTrack ? 1 : 0)) 首")
                .font(Theme.Typography.badge)
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                player.activePanel = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.pressable)
            .frame(width: 44, height: 44)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.control)
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Theme.Typography.badge)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tight)
    }
}

private struct QueueRow: View {
    let track: Track
    let isCurrent: Bool
    var upcomingIndex: Int? = nil

    @EnvironmentObject private var player: PlayerService
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Button {
                guard !isCurrent else { return }
                if let upcomingIndex { player.jumpToUpcoming(at: upcomingIndex, matching: track.id) }
                else { player.jumpTo(track) }
            } label: {
                HStack(spacing: Theme.Spacing.small) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(track.name)
                            .font(Theme.Typography.trackTitle)
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            #if os(macOS)
            TrackDownloadButton(track: track, isVisible: isHovering)
            #endif

            ZStack {
                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                } else if isHovering {
                    Button {
                        if let upcomingIndex { player.removeUpcoming(at: upcomingIndex, matching: track.id) }
                        else { player.removeFromUpcoming(track) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("移除")
                    .help("移除")
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.badge.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 32)
        }
        .padding(.horizontal, Theme.Spacing.small)
        .padding(.vertical, Theme.Spacing.tight)
        // Current row keeps a quiet chip even without hover, one step
        // lighter than the hover fill so the accent title and playing
        // indicator stay the loudest signal; hover behaviour is unchanged.
        .background(
            .primary.opacity(isCurrent ? 0.06 : isHovering ? 0.08 : 0),
            in: RoundedRectangle(cornerRadius: Theme.Radius.standard)
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}
