import SwiftUI

struct DailySongsView: View {
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// The platform the visible tracks belong to, so a switch reloads them.
    @State private var loadedProvider: MusicProvider?

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        let displayed = isLoading || errorMessage != nil ? [] : tracks
        TrackListScrollView(trackIDs: displayed.map(\.id)) {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the date header below drops its own.
                PageTitleHeader(title: "每日推荐")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                header
                    .padding(.horizontal, Theme.Layout.contentInset)
                    #if os(macOS)
                    .padding(.top, Theme.Layout.pageTopPadding)
                    #endif
                if isLoading {
                    // Skeleton rows in the track-row shape (see
                    // SongRowsSkeleton): the bare spinner read as a
                    // stall on a page whose rows are the content.
                    SongRowsSkeleton(rows: 8)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(minHeight: 300)
                } else if tracks.isEmpty {
                    EmptyStateView(icon: "calendar.badge.clock", title: "暂无每日推荐",
                                   subtitle: account.provider == .netease ? "多听几首歌培养口味，每天 6:00 更新" : "每天更新")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            TrackListView(
                tracks: displayed,
                source: .daily,
                context: .daily,
                recommendationContext: .daily,
                onRecommendationReplaced: { rejected, replacement in
                    tracks.replaceRecommendation(rejected, with: replacement)
                },
                layout: layout
            )
            .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
                .padding(.bottom, Theme.Layout.contentInset - 8)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("每日推荐")
        #endif
        // Plain background: cover bleed lives only behind the player and
        // detail headers; this page's banner already carries the cover.
        .task(id: account.provider) {
            if tracks.isEmpty || loadedProvider != account.provider {
                loadedProvider = account.provider
                await load()
            }
        }
        // Landscape Cover Flow (Phase 9, N11): today's mix.
        .phoneCoverFlow(title: String(localized: "每日推荐"), tracks: tracks,
                        isLoading: isLoading, cover: tracks.first?.album.picUrl,
                        source: .daily, context: .daily)
    }

    @ViewBuilder
    private var header: some View {
        #if os(iOS)
        plainHeader
        #else
        // The banner is built from the first track's cover: with no tracks
        // it would be a grey placeholder block above the empty state.
        if tracks.isEmpty {
            plainHeader
        } else {
            bannerHeader
        }
        #endif
    }

    /// On a phone the banner art took a third of the screen before the first
    /// song; the page keeps its date, title and 播放全部 without it.
    private var plainHeader: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: Theme.Spacing.small) {
                    Image(systemName: "calendar")
                        .font(.system(size: 13, weight: .semibold))
                    Text(dateString)
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.secondary)
                Text(dailyUpdateNote)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            playAllButton
        }
    }

    private var bannerHeader: some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: tracks.first?.album.picUrl?.resizedImageURL(1024))
                .frame(height: 220)
                .frame(maxWidth: .infinity)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    HStack(spacing: Theme.Spacing.small) {
                        Image(systemName: "calendar")
                            .font(.system(size: 26, weight: .medium))
                        Text(dateString)
                            .font(.system(size: 14, weight: .medium))
                            .opacity(0.85)
                    }
                    Text(dailyUpdateNote)
                        .font(Theme.Typography.caption)
                        .opacity(0.7)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)

                Spacer()

                playAllButton
            }
            .padding(Theme.Spacing.section)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    /// The one primary play action: a solid accentDeep capsule with white
    /// text (~5.5:1, the same fill/text pair as VIPBadge/QualityTag).
    /// The old hardcoded black/white capsule switched on colorScheme was a
    /// second play style for the same action and a hardcoded color.
    private var playAllButton: some View {
        Button {
            player.play(tracks: tracks, source: .daily, context: .daily)
        } label: {
            Label("播放全部", systemImage: "play.fill")
                .font(.system(size: 15, weight: .semibold))
                .frame(minWidth: 116)
                .frame(height: 56)
                .foregroundStyle(.white)
                .background(Theme.accentDeep, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(tracks.isEmpty)
        .opacity(tracks.isEmpty ? 0.4 : 1)
    }

    /// One shared string for the plain header and the banner header —
    /// it was duplicated word for word in both.
    private var dailyUpdateNote: String {
        String(localized: "根据你的音乐口味 · 每天 6:00 更新")
    }

    /// Cached: building a DateFormatter on every body evaluation was
    /// wasted work on every scroll frame.
    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt
    }()

    private var dateString: String {
        Self.dateFormatter.string(from: .now)
    }

    private func load() async {
        guard account.isLoggedIn else {
            isLoading = false
            errorMessage = String(localized: "登录后才能查看每日推荐")
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            if account.provider == .netease {
                tracks = try await MusicAPI.dailyRecommendSongs()
            } else {
                tracks = try await PlatformMusicAPI.shared.dailySongs()
            }
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }
}
