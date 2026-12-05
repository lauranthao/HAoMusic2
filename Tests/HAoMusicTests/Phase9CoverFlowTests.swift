import Foundation
import XCTest

@testable import HAoMusic

/// Phase 9 (Coda 0.1.5 N11): landscape Cover Flow — geometry, the row's
/// card building, page resolution, the queue center, and the flip's
/// easing. Pure logic only: no network, no audio. @MainActor: the center
/// and the flip are MainActor-isolated; awaited calls never sit inside
/// an XCTAssert (see the DownloadPhase2Tests lesson — pull the value out
/// first, then assert on the plain value).
@MainActor
final class Phase9CoverFlowTests: XCTestCase {

    // MARK: - Builders

    private func makeTrack(id: Int, name: String, artists: [String], album: String,
                           cover: String? = nil, seconds: TimeInterval = 240) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artists.joined(separator: " / "),
                                album: album, coverURL: cover, duration: seconds, source: .netease)
        return Track(id: id, song: song, artists: artists.map { ArtistRef(id: 0, name: $0) },
                     album: AlbumRef(id: 0, name: album, picUrl: cover))
    }

    private func makeSongs(_ tracks: [Track], cover: String? = "page-cover") -> PhoneFlowSongs {
        PhoneFlowSongs(title: "专辑", tracks: tracks, isLoading: false, cover: cover,
                       source: .album(1), context: .album(id: 1, name: "专辑"))
    }

    // MARK: - Geometry

    func testGeometryValues() {
        let geometry = CoverFlowGeometry(size: CGSize(width: 800, height: 400))
        XCTAssertEqual(geometry.side, 264, accuracy: 0.001)
        XCTAssertEqual(geometry.center.x, 400, accuracy: 0.001)
        XCTAssertEqual(geometry.center.y, 184, accuracy: 0.001)
        XCTAssertEqual(geometry.reach, 6)
        XCTAssertEqual(geometry.dragStep, 264 * 0.42, accuracy: 0.001)
        XCTAssertEqual(CoverFlowGeometry.reflectionRatio, 0.42, accuracy: 0.001)
    }

    func testGeometryVisibleAndDimming() {
        let geometry = CoverFlowGeometry(size: CGSize(width: 800, height: 400))
        let visible = geometry.visible(around: 0, count: 10)
        XCTAssertEqual(visible, 0..<7)
        XCTAssertEqual(geometry.dimming(0), 0, accuracy: 0.001)
        XCTAssertEqual(geometry.dimming(1), 0.16, accuracy: 0.001)
        XCTAssertEqual(geometry.dimming(10), 0.6, accuracy: 0.001)
    }

    func testTickerPassesOncePerCover() {
        var ticker = CoverFlowTicker()
        XCTAssertFalse(ticker.passes(0, count: 5))
        XCTAssertFalse(ticker.passes(0.4, count: 5))
        XCTAssertTrue(ticker.passes(0.6, count: 5))
        XCTAssertFalse(ticker.passes(0.7, count: 5))
        XCTAssertTrue(ticker.passes(1.6, count: 5))
    }

    // MARK: - Card building

    func testSongsDedupKeepsRepeatsAsSeparateCards() {
        let first = makeTrack(id: 5, name: "晴天", artists: ["周杰伦"], album: "叶惠美")
        let repeatTrack = makeTrack(id: 5, name: "晴天", artists: ["周杰伦"], album: "叶惠美")
        let items = CoverFlowItem.songs(makeSongs([first, repeatTrack]))
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "5")
        XCTAssertEqual(items[1].id, "5#1")
        XCTAssertEqual(items[0].target, .track(5))
        XCTAssertEqual(items[1].target, .track(5))
    }

    func testSongsCoverFallsBackToPageCover() {
        let covered = makeTrack(id: 1, name: "A", artists: ["X"], album: "Al",
                                cover: "https://example.com/a.jpg")
        let bare = makeTrack(id: 2, name: "B", artists: ["Y"], album: "Al")
        let items = CoverFlowItem.songs(makeSongs([covered, bare]))
        XCTAssertEqual(items[0].cover, "https://example.com/a.jpg")
        XCTAssertEqual(items[1].cover, "page-cover")
        XCTAssertTrue(items[0].providers.isEmpty)
    }

    func testPhoneFlowSongsEquality() {
        let tracks = [makeTrack(id: 1, name: "A", artists: ["X"], album: "Al")]
        let a = makeSongs(tracks)
        let b = makeSongs(tracks)
        XCTAssertEqual(a, b)
        let different = makeSongs([makeTrack(id: 2, name: "B", artists: ["Y"], album: "Al")])
        XCTAssertNotEqual(a, different)
    }

    // MARK: - Playback targets

    func testTargetIsCurrent() {
        XCTAssertTrue(CoverFlowTarget.track(5).isCurrent(source: .album(1), trackID: 5))
        XCTAssertFalse(CoverFlowTarget.track(5).isCurrent(source: .album(1), trackID: 6))
        XCTAssertFalse(CoverFlowTarget.track(5).isCurrent(source: .album(1), trackID: nil))
        let album = CoverFlowTarget.album([CoverFlowAlbumVersion(provider: .netease, id: 3), CoverFlowAlbumVersion(provider: .qq, id: 4)], name: "叶惠美")
        XCTAssertTrue(album.isCurrent(source: .album(4), trackID: 9))
        XCTAssertFalse(album.isCurrent(source: .album(5), trackID: 9))
        let playlist = CoverFlowTarget.playlist(.qq, 7, name: "歌单")
        XCTAssertTrue(playlist.isCurrent(source: .playlist(7), trackID: 9))
        XCTAssertFalse(playlist.isCurrent(source: .playlist(8), trackID: 9))
    }

    // MARK: - Page resolution

    func testPageResolveLibraryRoot() {
        let playlists = PhoneCoverFlow.Page.resolve(top: nil, tab: .library,
                                                    hasSongs: false, hasAlbums: false, hasPlaylists: true)
        XCTAssertEqual(playlists, .playlists)
        let noPlaylists = PhoneCoverFlow.Page.resolve(top: nil, tab: .library,
                                                      hasSongs: false, hasAlbums: false, hasPlaylists: false)
        XCTAssertNil(noPlaylists)
        let homeRoot = PhoneCoverFlow.Page.resolve(top: nil, tab: .home,
                                                   hasSongs: false, hasAlbums: false, hasPlaylists: true)
        XCTAssertNil(homeRoot)
    }

    func testPageResolveSongPages() {
        let album: Destination = .album(1, nil)
        let songs = PhoneCoverFlow.Page.resolve(top: album, tab: .home,
                                                hasSongs: true, hasAlbums: false, hasPlaylists: false)
        XCTAssertEqual(songs, .songs(album))
        let loading = PhoneCoverFlow.Page.resolve(top: album, tab: .home,
                                                  hasSongs: false, hasAlbums: false, hasPlaylists: false)
        XCTAssertNil(loading)
        let collections: Destination = .collections(.albums)
        let albums = PhoneCoverFlow.Page.resolve(top: collections, tab: .library,
                                                 hasSongs: false, hasAlbums: true, hasPlaylists: false)
        XCTAssertEqual(albums, .albums)
        let noAlbums = PhoneCoverFlow.Page.resolve(top: collections, tab: .library,
                                                   hasSongs: false, hasAlbums: false, hasPlaylists: false)
        XCTAssertNil(noAlbums)
    }

    func testPageResolveAggregateSections() {
        let daily: Destination = .aggregateHomeSection(.daily(provider: .netease))
        let dailyPage = PhoneCoverFlow.Page.resolve(top: daily, tab: .home,
                                                    hasSongs: true, hasAlbums: false, hasPlaylists: false)
        XCTAssertEqual(dailyPage, .songs(daily))
        let playlists: Destination = .aggregateHomeSection(.playlists(provider: .netease, title: "歌单"))
        let noRow = PhoneCoverFlow.Page.resolve(top: playlists, tab: .home,
                                                hasSongs: true, hasAlbums: false, hasPlaylists: false)
        XCTAssertNil(noRow)
        let smart: Destination = .smartPlaylist(UUID())
        let smartRow = PhoneCoverFlow.Page.resolve(top: smart, tab: .library,
                                                   hasSongs: true, hasAlbums: false, hasPlaylists: false)
        XCTAssertNil(smartRow)
    }

    // MARK: - Queue center

    func testCenterPublishesAndCachesCards() {
        let center = CoverFlowQueueCenter()
        let destination: Destination = .album(1, nil)
        let songs = makeSongs([makeTrack(id: 5, name: "晴天", artists: ["周杰伦"], album: "叶惠美")])
        center.publish(songs, for: destination)
        let cards = center.cards(of: destination)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].id, "5")
        // Publishing the same value again keeps the cached cards.
        center.publish(songs, for: destination)
        let cached = center.cards(of: destination)
        XCTAssertEqual(cached, cards)
        // New tracks rebuild the cards.
        let more = makeSongs([makeTrack(id: 5, name: "晴天", artists: ["周杰伦"], album: "叶惠美"),
                              makeTrack(id: 6, name: "七里香", artists: ["周杰伦"], album: "七里香")])
        center.publish(more, for: destination)
        let rebuilt = center.cards(of: destination)
        XCTAssertEqual(rebuilt.count, 2)
    }

    func testCenterTwelveEntryCapEvictsOldest() {
        let center = CoverFlowQueueCenter()
        for index in 0..<13 {
            let destination: Destination = .playlist(index, nil)
            center.publish(makeSongs([makeTrack(id: index, name: "歌", artists: ["X"], album: "Al")]),
                           for: destination)
        }
        let evicted: Destination = .playlist(0, nil)
        let evictedSongs = center.songs[evicted]
        XCTAssertNil(evictedSongs)
        let kept: Destination = .playlist(12, nil)
        let keptSongs = center.songs[kept]
        XCTAssertNotNil(keptSongs)
        XCTAssertEqual(center.cards(of: evicted).count, 0)
    }

    func testCenterAlbumsRowAndFocus() {
        let center = CoverFlowQueueCenter()
        let destination: Destination = .collections(.albums)
        let item = CoverFlowItem(id: "album-1", cover: nil, title: "叶惠美", subtitle: "周杰伦",
                                 providers: [.netease],
                                 target: .album([CoverFlowAlbumVersion(provider: .netease, id: 1)], name: "叶惠美"))
        center.publishAlbums([item], for: destination)
        let albums = center.albums[destination]
        XCTAssertEqual(albums?.count, 1)
        XCTAssertEqual(albums?.first?.title, "叶惠美")
        center.focus[.albums] = "album-1"
        XCTAssertEqual(center.focus[.albums], "album-1")
        center.clearAlbums(for: destination)
        XCTAssertNil(center.albums[destination])
    }

    // MARK: - Flip easing

    func testFlipEasedEndpointsAndMonotonic() {
        XCTAssertEqual(CoverFlowFlip.eased(0), 0, accuracy: 0.001)
        XCTAssertEqual(CoverFlowFlip.eased(0.4), 0.5, accuracy: 0.001)
        XCTAssertEqual(CoverFlowFlip.eased(1), 1, accuracy: 0.001)
        let early = CoverFlowFlip.eased(0.2)
        let middle = CoverFlowFlip.eased(0.5)
        let late = CoverFlowFlip.eased(0.8)
        XCTAssertLessThan(early, middle)
        XCTAssertLessThan(middle, late)
        XCTAssertEqual(CoverFlowFlip.Timing.flip, 0.62, accuracy: 0.001)
        XCTAssertEqual(CoverFlowFlip.Timing.slide, 0.38, accuracy: 0.001)
    }
}
