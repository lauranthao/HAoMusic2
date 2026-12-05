import SwiftUI

/// 我的收藏 — liked albums and followed artists.
enum CollectionTab: String, CaseIterable, Identifiable {
    case albums = "专辑"
    case artists = "歌手"

    var id: String { rawValue }
}

struct CollectionsView: View {
    let initialTab: CollectionTab

    init(initialTab: CollectionTab = .albums) {
        self.initialTab = initialTab
        _tab = State(initialValue: initialTab)
    }

    @State private var tab: CollectionTab
    @State private var isLoading = true
    /// Scroll position for the root ScrollView (pop-back jump): the
    /// `.scrollPosition` anchor (build 6) did not hold on device, so the
    /// page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()

    @EnvironmentObject private var account: AccountStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                #if os(iOS)
                // Big title + avatar on the 24pt content edge (see
                // PageTitleHeader); the title header carries the page-top
                // padding now, so the tab picker below drops its own.
                PageTitleHeader(title: "我的收藏")
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, Theme.Layout.pageTopPadding)
                #endif
                Picker("", selection: $tab) {
                    ForEach(CollectionTab.allCases) { tab in
                        Text(LocalizedStringKey(tab.rawValue)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                // iOS drops this: the in-content "我的收藏" title header
                // above carries the page-top padding there.
                .padding(.top, Theme.Spacing.control)
                #endif

                if isLoading, account.likedAlbums.isEmpty, account.likedArtists.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if let sublistsError = account.sublistsErrorMessage,
                          account.likedAlbums.isEmpty, account.likedArtists.isEmpty {
                    // 失败但有旧收藏时保留旧内容（与最近播放页一致）：
                    // 只有两边都空才整页报错 + 重试。
                    ErrorStateView(message: sublistsError) { Task { await load() } }
                        .frame(minHeight: 300)
                } else {
                    switch tab {
                    case .albums:
                        if account.likedAlbums.isEmpty {
                            EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                                .frame(minHeight: 300)
                        } else {
                            CardGrid(minWidth: Theme.Layout.cardSize) {
                                ForEach(Array(account.likedAlbums.enumerated()), id: \.element.id) { index, album in
                                    NavigationLink(value: Destination.album(album.id, nil)) {
                                        CoverCardBody(
                                            coverURL: album.picUrl?.resizedImageURL(512),
                                            title: album.name,
                                            subtitle: album.artistName
                                        )
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .staggeredAppearance(index: index, id: "collection-album-\(album.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    case .artists:
                        if account.likedArtists.isEmpty {
                            EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                                .frame(minHeight: 300)
                        } else {
                            CardGrid(minWidth: Theme.Layout.cardSize) {
                                ForEach(Array(account.likedArtists.enumerated()), id: \.element.id) { index, artist in
                                    NavigationLink(value: Destination.artist(artist.id, nil)) {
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
                                    .staggeredAppearance(index: index, id: "collection-artist-\(artist.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }
                }
                PlayerClearanceSpacer()
                    .padding(.bottom, Theme.Layout.contentInset - 8)
            }
            .scrollOffsetKeeping(keeper: offsetKeeper)
        }
        // No system title on iOS: the big title is the in-content
        // PageTitleHeader above (chen 2026-12-02: a small title next to
        // the big one reads the name twice at rest). macOS keeps the
        // title: the desktop band reads it from the window title.
        #if os(macOS)
        .navigationTitle("我的收藏")
        #endif
        .task {
            await load()
        }
    }

    /// The page's only load path: initial load and error retry share it.
    private func load() async {
        isLoading = true
        await account.refreshSublists()
        isLoading = false
    }
}
