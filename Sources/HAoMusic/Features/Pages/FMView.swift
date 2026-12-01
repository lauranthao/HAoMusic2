import SwiftUI

/// 私人漫游 — immersive personal FM page.
struct FMView: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openLogin) private var openLogin

    private var isPhone: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            // Big title + avatar on the 24pt content edge (see
            // PageTitleHeader): the system large title's frame starts
            // at the nav bar's 16pt margin, ~4pt left of the content.
            PageTitleHeader(title: "漫游")
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Layout.pageTopPadding)
            #endif
            ZStack {
                if account.hasAuthCookie {
                    content
                } else {
                    loginPrompt
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .navigationTitle("漫游")
        #endif
        .compatHiddenToolbarBackground()
    }

    private var track: Track? {
        player.isFMMode ? player.currentTrack : nil
    }

    // MARK: - Content

    private var content: some View {
        GeometryReader { geo in
            let maxDim: CGFloat = isPhone ? 240 : 300
            let coverDimension = max(110, min(maxDim, min(geo.size.width - 48, geo.size.height * 0.38)))
            let spacing: CGFloat = isPhone ? Theme.Spacing.section : Theme.Spacing.group

            VStack(spacing: spacing) {
                Spacer()

                if player.isFMMode, track == nil {
                    fmLoading(coverDimension: coverDimension)
                } else {
                    ZStack {
                        if let cover = track?.album.picUrl?.resizedImageURL(768) {
                            CachedAsyncImage(url: cover)
                                .frame(width: coverDimension, height: coverDimension)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
                                .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
                        } else {
                            RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous)
                                .fill(.quaternary.opacity(0.4))
                                .frame(width: coverDimension, height: coverDimension)
                                .overlay(
                                    Image(systemName: "wave.3.right.circle")
                                        .font(.system(size: 40, weight: .light))
                                        .foregroundStyle(.tertiary)
                                )
                        }
                    }
                    .scaleEffect(player.isPlaying && player.isFMMode ? 1 : 0.94)
                    .animation(AppAnimation.spring, value: player.isPlaying && player.isFMMode)

                    VStack(spacing: Theme.Spacing.tight) {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(track?.name ?? String(localized: "私人漫游"))
                                .font(Theme.Typography.detailTitle)
                                .lineLimit(1)
                            if track?.fee == 1 {
                                VIPBadge()
                            }
                        }
                        if let artistNames = track?.artistNames, !artistNames.isEmpty {
                            Text(artistNames)
                                .font(Theme.Typography.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: 420)

                    if player.isFMMode {
                        controls
                    } else {
                        Button {
                            player.startFM()
                        } label: {
                            Label("开始漫游", systemImage: "wave.3.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, Theme.Spacing.group)
                                .padding(.vertical, Theme.Spacing.control)
                                .background(Theme.accentGradient, in: Capsule())
                                .shadow(color: Theme.Shadow.elevated.color, radius: Theme.Shadow.elevated.radius, x: Theme.Shadow.elevated.x, y: Theme.Shadow.elevated.y)
                        }
                        .buttonStyle(.pressable)
                    }
                }

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func fmLoading(coverDimension: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.component) {
            SkeletonView(cornerRadius: Theme.Radius.detail)
                .frame(width: coverDimension, height: coverDimension)
            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 180, height: 20)
            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 120, height: 14)
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Spacing.group) {
            Button {
                player.fmTrash()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
            .help("不喜欢，换一首")

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Theme.accentGradient)
                        .frame(width: 64, height: 64)
                        .shadow(color: Theme.accent.opacity(0.4), radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.opacity)
                }
            }
            .buttonStyle(.pressable)

            Button {
                player.fmNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
            .help("下一首")

            if let track {
                LikeButton(trackID: track.id, size: 16)
                    .frame(width: 48, height: 48)
            }
        }
    }

    private var loginPrompt: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: "wave.3.right.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text("登录后开启私人漫游")
                .font(Theme.Typography.cardTitle)
            Button("登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
    }
}
