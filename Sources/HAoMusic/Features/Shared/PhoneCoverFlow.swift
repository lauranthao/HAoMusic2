import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// The landscape bar and back button are the main window's, drawn above
/// Cover Flow so they stay put while it is pushed in and out. While a row
/// is up they act through it: the row's owner attaches what a shortcut
/// tap and the back button should do (the row's exit choreography runs
/// first, through the derived-page update the pop triggers), and the bar
/// falls back to plain navigation when nothing is attached.
@MainActor
final class CoverFlowControls {
    static let shared = CoverFlowControls()
    private(set) var select: ((LandscapeShortcut) -> Void)?
    private(set) var back: (() -> Void)?
    private var owner: UUID?

    func attach(_ owner: UUID, select: @escaping (LandscapeShortcut) -> Void, back: (() -> Void)?) {
        self.owner = owner
        self.select = select
        self.back = back
    }

    func detach(_ owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        select = nil
        back = nil
    }
}
#endif

private struct CoverFlowDestinationKey: EnvironmentKey {
    static let defaultValue: Destination? = nil
}

extension EnvironmentValues {
    /// The navigation entry a pushed page belongs to, even after it shows
    /// another platform's page.
    var coverFlowDestination: Destination? {
        get { self[CoverFlowDestinationKey.self] }
        set { self[CoverFlowDestinationKey.self] = newValue }
    }
}

extension View {
    /// Offers a page's songs to Cover Flow, for when the phone is turned.
    /// iPhone only: iPad shows Cover Flow from its own toggle in
    /// collections, so it never publishes here. A page shown outside a
    /// navigation stack (no destination) publishes nothing; a page
    /// embedded in another page passes `enabled: false` and lets the
    /// outer page's own queue govern the destination.
    @ViewBuilder
    func phoneCoverFlow(title: String, tracks: [Track], isLoading: Bool, cover: String?,
                        source: PlaySource, context: PlayContext?, enabled: Bool = true) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            modifier(PhoneFlowPublisher(
                songs: PhoneFlowSongs(title: title, tracks: tracks, isLoading: isLoading,
                                      cover: cover, source: source, context: context),
                enabled: enabled))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Publishes the page's queue under its pushed destination, whenever the
/// queue changes. The center ignores an unchanged value and only rebuilds
/// the cards when the tracks or the cover change.
private struct PhoneFlowPublisher: ViewModifier {
    let songs: PhoneFlowSongs
    let enabled: Bool
    @Environment(\.coverFlowDestination) private var destination

    func body(content: Content) -> some View {
        content
            .onAppear { publish() }
            .onChange(of: songs) { _ in publish() }
    }

    private func publish() {
        guard enabled, let destination else { return }
        CoverFlowQueueCenter.shared.publish(songs, for: destination)
    }
}

/// The phone's landscape layer: the current page's queue as a row of
/// covers, with the chrome bar underneath. It replaces the tab bar and
/// the portrait chrome while the phone is held sideways; rotating back
/// dismisses it and the portrait page is exactly where it was.
///
/// Rows turn into each other with the Core Animation flip
/// (`CoverFlowFlip`): a push opens a new row over the old one, a pop
/// turns back. The flip layer covers the swap, so a page still building
/// underneath never shows as a half-drawn row.
struct PhoneCoverFlow: View {
    enum Page: Hashable {
        /// The library's playlists: 「我喜欢」 first, then created, then saved.
        case playlists
        /// The collections albums row.
        case albums
        /// One song-list page's queue.
        case songs(Destination)

        /// Which row the top of the stack shows, if any. The library root
        /// (empty path on 我的) shows the playlists row; a collections
        /// page shows the albums row only while its albums tab is up
        /// (the center only holds albums for that destination then);
        /// aggregate playlist/album/artist shelves and smart playlists
        /// have no song row. Pure, so tests can drive it directly.
        static func resolve(top: Destination?, tab: IOSTab,
                            hasSongs: Bool, hasAlbums: Bool, hasPlaylists: Bool) -> Page? {
            guard let top else { return tab == .library && hasPlaylists ? .playlists : nil }
            switch top {
            case .collections:
                return hasAlbums ? .albums : nil
            case .playlist, .radarPlaylist, .album, .daily, .recents, .cloud, .downloaded,
                 .likedSongs, .trending:
                return hasSongs ? .songs(top) : nil
            case .aggregateHomeSection(let section):
                return section.hasSongRows && hasSongs ? .songs(top) : nil
            default:
                return nil
            }
        }
    }

    /// Everything one row on screen needs: the page it came from, its
    /// cards, and the queue the track cards play from (nil for the
    /// playlists/albums rows, whose cards play their own target).
    private struct DisplayedRow {
        let page: Page
        let title: String
        let items: [CoverFlowItem]
        let songs: PhoneFlowSongs?
    }

    let selectedTab: IOSTab
    let path: Binding<[Destination]>
    let selectTab: (IOSTab) -> Void
    let openDestination: (Destination) -> Void
    /// Opens a library destination: selects 我的 first, then appends —
    /// one call, so a shortcut never appends to the tab it came from.
    let openLibraryDestination: (Destination) -> Void

    @ObservedObject private var center = CoverFlowQueueCenter.shared
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var player = PlayerService.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var displayed: DisplayedRow?
    @State private var flip = CoverFlowFlip()
    @State private var flipVisible = false
    @State private var transitionTask: Task<Void, Never>?
    @State private var controlsOwner = UUID()

    private var topDestination: Destination? { path.wrappedValue.last }

    /// The row the stack should be showing now, from the center's
    /// published queues and the library's playlists.
    private var derivedPage: Page? {
        let top = topDestination
        let hasSongs = top.map { center.songs[$0]?.tracks.isEmpty == false } ?? false
        let hasAlbums = top.map { center.albums[$0]?.isEmpty == false } ?? false
        return Page.resolve(top: top, tab: selectedTab, hasSongs: hasSongs,
                            hasAlbums: hasAlbums, hasPlaylists: !playlistItems.isEmpty)
    }

    /// The current row's card ids, so a queue loading in refreshes the
    /// row in place without turning it.
    private var rowSignature: String {
        guard let page = derivedPage else { return "" }
        return items(for: page).items.map(\.id).joined(separator: ",")
    }

    /// The playlists row, in the user's platform order: each platform's
    /// 「我喜欢」 first, then its created lists, then its saved ones
    /// (`AggregateMode.playlists(of:)` already orders them that way).
    private var playlistItems: [CoverFlowItem] {
        var items: [CoverFlowItem] = []
        for provider in mode.providers {
            for playlist in mode.playlists(of: provider) {
                items.append(CoverFlowItem(
                    id: "playlist-\(provider.rawValue)-\(playlist.id)",
                    cover: playlist.coverURL, playlistID: playlist.id,
                    title: playlist.name,
                    subtitle: playlist.trackCount > 0
                        ? "\(provider.name) · \(playlist.trackCount) 首" : provider.name,
                    providers: [provider],
                    target: .playlist(provider, playlist.id, name: playlist.name)))
                if items.count >= 40 { return items }
            }
        }
        return items
    }

    private func items(for page: Page) -> (title: String, items: [CoverFlowItem], songs: PhoneFlowSongs?) {
        switch page {
        case .playlists:
            return (String(localized: "歌单"), playlistItems, nil)
        case .albums:
            let items = topDestination.flatMap { center.albums[$0] } ?? []
            return (String(localized: "我的收藏"), items, nil)
        case .songs(let destination):
            let songs = center.songs[destination]
            return (songs?.title ?? "", songs.map { _ in center.cards(of: destination) } ?? [], songs)
        }
    }

    /// The centered card's index, from focus memory when this row was
    /// shown before, else the first card.
    private func index(ofFocusFor page: Page, in items: [CoverFlowItem]) -> Int {
        guard let focus = center.focus[page],
              let index = items.firstIndex(where: { $0.id == focus }) else { return 0 }
        return index
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                if let row = displayed {
                    CoverFlowView(items: row.items,
                                  initial: center.focus[row.page],
                                  bottomInset: LandscapeChromeBar.height + LandscapeChromeBar.bottomInset,
                                  onFocus: { center.focus[row.page] = $0 },
                                  onPlay: { play($0, in: row) },
                                  onOpen: { open($0) })
                        .id(row.page)
                }
                if flipVisible {
                    CoverFlowFlipHost(flip: flip)
                        .ignoresSafeArea()
                }
                VStack(spacing: 0) {
                    titleBar
                    Spacer(minLength: 0)
                    LandscapeChromeBar(
                        selectedTab: selectedTab,
                        topDestination: topDestination,
                        hasCurrentTrack: player.hasCurrentTrack,
                        onSelect: { select($0) })
                }
            }
            .onAppear {
                attachControls()
                updateRow(to: derivedPage, size: size)
            }
            .onDisappear {
                detachControls()
                transitionTask?.cancel()
                transitionTask = nil
                flip.end()
                flipVisible = false
                CoverFlowPush.drawnByLayer = nil
            }
            .onChange(of: derivedPage) { page in updateRow(to: page, size: size) }
            .onChange(of: rowSignature) { _ in updateRow(to: derivedPage, size: size) }
        }
        .statusBar(hidden: true)
        .transition(.modifier(active: CoverFlowPush(phase: 1, leaving: false),
                              identity: CoverFlowPush(phase: 0, leaving: false)))
    }

    /// Back, top-leading, only while the stack has somewhere to go back
    /// to. It acts through the row: popping the path drives the row's
    /// exit (or its turn into the next row) through the derived-page
    /// update, so the turn covers the pop instead of the page vanishing.
    private var titleBar: some View {
        ZStack(alignment: .top) {
            if let title = displayed?.title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: 420)
                    .padding(.top, 14)
            }
            HStack {
                if !path.wrappedValue.isEmpty {
                    Button {
                        CoverFlowControls.shared.back?() ?? pop()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
        }
    }

    private func attachControls() {
        CoverFlowControls.shared.attach(
            controlsOwner,
            select: { handleShortcut($0) },
            back: { pop() })
    }

    private func detachControls() {
        CoverFlowControls.shared.detach(controlsOwner)
    }

    private func select(_ shortcut: LandscapeShortcut) {
        CoverFlowControls.shared.select?(shortcut) ?? handleShortcut(shortcut)
    }

    private func handleShortcut(_ shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab):
            if tab == selectedTab {
                // Re-tapping the current tab pops to its root.
                path.wrappedValue = []
            } else {
                selectTab(tab)
            }
        case .destination(let destination):
            openLibraryDestination(destination)
        }
    }

    private func pop() {
        guard !path.wrappedValue.isEmpty else { return }
        path.wrappedValue.removeLast()
    }

    private func play(_ item: CoverFlowItem, in row: DisplayedRow) {
        switch item.target {
        case .track:
            guard let songs = row.songs else { return }
            playTrackCard(item, in: songs)
        case .album, .playlist:
            CoverFlowPlayback.shared.play(item.target)
        }
    }

    /// Plays the row's queue from the tapped card's place in it. A song
    /// listed twice keeps two cards, so the repeat suffix picks which
    /// occurrence starts.
    private func playTrackCard(_ item: CoverFlowItem, in songs: PhoneFlowSongs) {
        let parts = item.id.split(separator: "#")
        guard let id = Int(parts.first ?? "") else { return }
        let occurrence = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        let matches = songs.tracks.enumerated().filter { $0.element.id == id }
        guard matches.indices.contains(occurrence) else { return }
        PlayerService.shared.play(tracks: songs.tracks, source: songs.source,
                                  startAt: matches[occurrence].element, context: songs.context)
    }

    /// A song card has no detail page of its own: opening it plays from
    /// its place in the row. An album or playlist card opens its page.
    private func open(_ item: CoverFlowItem) {
        switch item.target {
        case .track:
            guard let row = displayed else { return }
            play(item, in: row)
        case .album(let ids, _):
            guard let first = ids.first else { return }
            openDestination(.album(first.id, first.provider))
        case .playlist(let provider, let id, _):
            openDestination(.playlist(id, provider))
        }
    }

    /// Turns the row into `page`: the same row only refreshes its cards
    /// (a queue loading in) — that never cancels a turn already running,
    /// so a load landing mid-turn cannot strand the flip layer on screen;
    /// a new row turns over with the flip; the last row is pushed off.
    /// A newer row change cancels the running turn's delayed `end` — the
    /// flip's begin/enter/holdOut reset the layer, so a cancelled turn
    /// never leaves a stale picture behind.
    private func updateRow(to page: Page?, size: CGSize) {
        if page == displayed?.page {
            if let page {
                let built = items(for: page)
                displayed = DisplayedRow(page: page, title: built.title, items: built.items, songs: built.songs)
            }
            return
        }
        transitionTask?.cancel()
        transitionTask = nil
        let scale = UIScreen.main.scale
        let floor = CoverFlowReflection.floor(colorScheme)
        let bottomInset = LandscapeChromeBar.height + LandscapeChromeBar.bottomInset
        if let old = displayed, let page {
            let built = items(for: page)
            guard !built.items.isEmpty else { displayed = nil; return }
            let focusIndex = index(ofFocusFor: page, in: built.items)
            let back = built.items[focusIndex]
            let oldIndex = index(ofFocusFor: old.page, in: old.items)
            let token = UUID()
            CoverFlowPush.drawnByLayer = token
            flip.begin(row: old.items, index: oldIndex, back: back, forward: true,
                       size: size, bottomInset: bottomInset, scale: scale, floor: floor)
            flipVisible = true
            dismissKeyboard()
            displayed = DisplayedRow(page: page, title: built.title, items: built.items, songs: built.songs)
            flip.arrive(row: built.items, index: focusIndex)
            transitionTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(520))
                guard !Task.isCancelled else { return }
                flip.end()
                flipVisible = false
                CoverFlowPush.drawnByLayer = nil
            }
        } else if let page {
            let built = items(for: page)
            guard !built.items.isEmpty else { return }
            let focusIndex = index(ofFocusFor: page, in: built.items)
            let token = UUID()
            CoverFlowPush.drawnByLayer = token
            flip.enter(row: built.items, index: focusIndex, forward: true,
                       size: size, bottomInset: bottomInset, scale: scale, floor: floor)
            flipVisible = true
            dismissKeyboard()
            displayed = DisplayedRow(page: page, title: built.title, items: built.items, songs: built.songs)
            flip.fadeOut(duration: CoverFlowFlip.Timing.blend)
            transitionTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(340))
                guard !Task.isCancelled else { return }
                flip.end()
                flipVisible = false
                CoverFlowPush.drawnByLayer = nil
            }
        } else if let old = displayed {
            let oldIndex = index(ofFocusFor: old.page, in: old.items)
            let token = UUID()
            CoverFlowPush.drawnByLayer = token
            flip.holdOut(row: old.items, index: oldIndex, forward: false,
                         size: size, bottomInset: bottomInset, scale: scale, floor: floor)
            flipVisible = true
            displayed = nil
            flip.pushOut(fades: true)
            transitionTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(420))
                guard !Task.isCancelled else { return }
                flip.end()
                flipVisible = false
                CoverFlowPush.drawnByLayer = nil
            }
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }
}
#endif
