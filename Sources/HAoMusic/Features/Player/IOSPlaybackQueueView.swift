import SwiftUI

#if os(iOS)
struct IOSPlaybackQueueView: View {
    @EnvironmentObject private var player: PlayerService
    let backdrop: ArtworkColors
    @EnvironmentObject private var toasts: ToastCenter

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    PlaybackHandoffList()
                        .padding(.horizontal, Theme.Spacing.small)
                        .padding(.vertical, Theme.Spacing.small)
                    if let current = player.currentTrack {
                        PlaybackQueueSectionLabel("正在播放")
                        PlaybackQueueRow(track: current, isCurrent: true)

                        if !player.upcomingTracks.isEmpty {
                            PlaybackQueueSectionLabel("即将播放")
                                .padding(.top, Theme.Spacing.small)
                            ForEach(
                                Array(player.upcomingTracks.prefix(100).enumerated()),
                                id: \.offset
                            ) { index, track in
                                PlaybackQueueRow(track: track, isCurrent: false, upcomingIndex: index)
                            }
                        }
                    } else {
                        VStack(spacing: Theme.Spacing.small) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 40, weight: .light))
                            Text("继续播放")
                                .font(Theme.Typography.secondary.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 240)
                    }
                }
                .padding(Theme.Spacing.control)
            }
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("\(player.upcomingTracks.count + (player.hasCurrentTrack ? 1 : 0)) 首")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        // One material, following the system: no forced dark, no
        // artwork-gradient scrim of its own.
        .background(.ultraThinMaterial)
        // The sheet drags to dismiss and sits on a half-height detent, so
        // it shows the system grabber like Apple Music's queue sheet.
        .presentationDragIndicator(.visible)
        .overlay(alignment: .top) {
            if let toast = toasts.current {
                ToastView(toast: toast).padding(.top, Theme.Spacing.small)
            }
        }
    }
}

private struct PlaybackQueueSectionLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(Theme.Typography.badge)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tight)
    }
}

private struct PlaybackQueueRow: View {
    let track: Track
    let isCurrent: Bool
    var upcomingIndex: Int? = nil

    @EnvironmentObject private var player: PlayerService

    var body: some View {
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

                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                        .frame(width: 32, alignment: .trailing)
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.badge.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: 32, alignment: .trailing)
                }
            }
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.small)
            // Current row carries a quiet chip as well as the accent title
            // and playing indicator: same fill and radius as the macOS
            // queue row's hover state (Panels.swift QueueRow), one step
            // lighter so it does not outshout the accent.
            .background(
                .primary.opacity(isCurrent ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
