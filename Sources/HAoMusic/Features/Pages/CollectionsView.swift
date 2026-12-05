import SwiftUI

/// 我的收藏 — collected albums and followed artists, merged across the
/// enabled platforms (Phase 5, N10): the same album or artist on several
/// platforms is one card, linked under its lead provider, with every
/// platform that has it shown in the subtitle.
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
    @State private var providerFilter: MusicProvider?
    /// iPad only: the Cover Flow row above the albums grid (Phase 9, N11).
    @State private var showCoverFlow = false
    /// Scroll position for the root ScrollView (pop-back jump): the
    /// `.scrollPosition` anchor (build 6) did not hold on device, so the
    /// page keeps its offset at the UIKit level instead — see
    /// ScrollOffsetKeeper.
    @StateObject private var offsetKeeper = ScrollOffsetKeeper()
    @StateObject private var collections = AggregateCollections()
    @ObservedObject private var mode = AggregateMode.shared

    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.coverFlowDestination) private var destination

    /// The albums row for Cover Flow: one card per collected album, with
    /// every platform the album is known on (the card plays the first
    /// platform that returns songs). Shared by the iPhone publish below
    /// and the iPad row, so both show the same cards.
    private var albumFlowItems: [CoverFlowItem] {
        filteredAlbums.map { collected in
            let album = collected.item
            return CoverFlowItem(
                id: "album-\(collected.id)",
                cover: album.picUrl,
                title: album.name,
                subtitle: [album.artistName, collected.platforms.map(\.shortName).joined(separator: "/")]
                    .filter { !$0.isEmpty }.joined(separator: " · "),
                providers: collected.platforms,
                target: .album(collected.hits.map { CoverFlowAlbumVersion(provider: $0.provider, id: $0.item.id) }, name: album.name))
        }
    }

    /// Publishes the albums row under this page's destination while the
    /// albums tab is showing; clears it on any other tab (the row only
    /// exists while the albums tab does).
    private func publishAlbums() {
        guard let destination else { return }
        guard tab == .albums else {
            CoverFlowQueueCenter.shared.clearAlbums(for: destination)
            return
        }
        CoverFlowQueueCenter.shared.publishAlbums(albumFlowItems, for: destination)
    }

    private func openAlbumCard(_ item: CoverFlowItem) {
        guard case let .album(ids, _) = item.target, let first = ids.first else { return }
        openDestination(.album(first.id, first.provider))
    }

    /// Platforms that can supply this tab's collections, in the user's order.
    private var filterProviders: [MusicProvider] {
        let feature: MusicServiceFeature = tab == .albums ? .collectionAlbums : .collectionArtists
        return mode.browsingProviders.filter { $0.supports(feature) }
    }

    private var filteredAlbums: [CollectedItem<AlbumSummary>] {
        guard let providerFilter else { return collections.albums }
        return collections.albums.filter { $0.platforms.contains(providerFilter) }
    }

    private var filteredArtists: [CollectedItem<ArtistSummary>] {
        guard let providerFilter else { return collections.artists }
        return collections.artists.filter { $0.platforms.contains(providerFilter) }
    }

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
                HStack {
                    Picker("", selection: $tab) {
                        ForEach(CollectionTab.allCases) { tab in
                            Text(LocalizedStringKey(tab.rawValue)).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 180)
                    if filterProviders.count > 1 {
                        Menu {
                            Button("全部平台") { providerFilter = nil }
                            ForEach(filterProviders, id: \.self) { provider in
                                Button(provider.name) { providerFilter = provider }
                            }
                        } label: {
                            Label(providerFilter?.name ?? String(localized: "全部平台"), systemImage: "chevron.up.chevron.down")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(Theme.accentText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("collectionsProviderFilter")
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                #if os(macOS)
                // iOS drops this: the in-content "我的收藏" title header
                // above carries the page-top padding there.
                .padding(.top, Theme.Spacing.control)
                #endif

                if isLoading, collections.albums.isEmpty, collections.artists.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if !collections.failures.isEmpty,
                          collections.albums.isEmpty, collections.artists.isEmpty {
                    // Every platform failed: whole-page error + retry.
                    // A partial failure keeps the loaded cards and only
                    // footnotes the missing platform below.
                    ErrorStateView(message: collections.failures.values.first ?? "") { Task { await load() } }
                        .frame(minHeight: 300)
                } else {
                    switch tab {
                    case .albums:
                        if filteredAlbums.isEmpty {
                            EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                                .frame(minHeight: 300)
                        } else {
                            #if os(iOS)
                            if UIDevice.current.userInterfaceIdiom == .pad {
                                Toggle("封面流", isOn: $showCoverFlow)
                                    .padding(.horizontal, Theme.Layout.contentInset)
                                if showCoverFlow {
                                    CoverFlowView(items: albumFlowItems,
                                                  initial: CoverFlowQueueCenter.shared.focus[.albums],
                                                  bottomInset: 0,
                                                  onFocus: { CoverFlowQueueCenter.shared.focus[.albums] = $0 },
                                                  onPlay: { CoverFlowPlayback.shared.play($0.target) },
                                                  onOpen: { openAlbumCard($0) })
                                        .frame(height: 340)
                                        .padding(.horizontal, Theme.Layout.contentInset)
                                }
                            }
                            #endif
                            CardGrid(minWidth: Theme.Layout.cardSize) {
                                ForEach(Array(filteredAlbums.enumerated()), id: \.element.id) { index, collected in
                                    let album = collected.item
                                    NavigationLink(value: Destination.album(album.id, collected.hits.first?.provider)) {
                                        CoverCardBody(
                                            coverURL: album.picUrl?.resizedImageURL(512),
                                            title: album.name,
                                            subtitle: [album.artistName, collected.platforms.map(\.shortName).joined(separator: "/")]
                                                .filter { !$0.isEmpty }.joined(separator: " · ")
                                        )
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .staggeredAppearance(index: index, id: "collection-album-\(collected.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    case .artists:
                        if filteredArtists.isEmpty {
                            EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                                .frame(minHeight: 300)
                        } else {
                            CardGrid(minWidth: Theme.Layout.cardSize) {
                                ForEach(Array(filteredArtists.enumerated()), id: \.element.id) { index, collected in
                                    let artist = collected.item
                                    NavigationLink(value: Destination.artist(artist.id, collected.hits.first?.provider)) {
                                        VStack(spacing: 10) {
                                            RetryableArtworkImage(url: artist.picUrl?.resizedImageURL(384))
                                                .frame(width: 128, height: 128)
                                                .clipShape(Circle())
                                                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                                            Text(artist.name)
                                                .font(Theme.Typography.artistName)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(collected.platforms.map(\.shortName).joined(separator: "/"))
                                                .font(Theme.Typography.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        .frame(width: 140)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .staggeredAppearance(index: index, id: "collection-artist-\(collected.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }
                    if !collections.failures.isEmpty {
                        Text(collections.failures.keys.map(\.name).sorted().joined(separator: "、") + "收藏加载失败")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, Theme.Layout.contentInset)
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
        .onChange(of: mode.browsingProviders) { _ in
            Task { await collections.refresh() }
        }
        .onChange(of: filterProviders) { _ in
            if let filter = providerFilter, !filterProviders.contains(filter) {
                providerFilter = nil
            }
        }
        // Landscape Cover Flow (Phase 9, N11): the albums row lives under
        // this page's destination while its albums tab is showing.
        .onAppear { publishAlbums() }
        .onChange(of: tab) { _ in publishAlbums() }
        .onChange(of: filteredAlbums.map(\.id)) { _ in publishAlbums() }
        .onDisappear {
            if let destination { CoverFlowQueueCenter.shared.clearAlbums(for: destination) }
        }
    }

    /// The page's only load path: initial load and error retry share it.
    /// The base platform's own sublists still refresh: other pages read
    /// them when aggregate browsing is off.
    private func load() async {
        isLoading = true
        await account.refreshSublists()
        await collections.refresh()
        isLoading = false
    }
}
