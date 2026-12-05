import Foundation
import XCTest

@testable import HAoMusic

/// Phase 3 (Coda 0.1.5 N4 + I9): strict search identity + the aggregate
/// engine. No singletons, no network, no audio: the engine runs on
/// injected fetch closures, the identity rules on built tracks.
/// @MainActor: the engine is MainActor-isolated, and awaited calls
/// must never sit inside an XCTAssert (see the DownloadPhase2Tests
/// lesson — pull the value out first, then assert on the plain value).
@MainActor
final class AggregateSearchTests: XCTestCase {

    // MARK: - Builders

    private func makeTrack(id: Int, name: String, artists: [String], album: String,
                           seconds: TimeInterval, source: ProviderSongSource = .netease) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artists.joined(separator: " / "),
                                album: album, coverURL: nil, duration: seconds, source: source)
        return Track(id: id, song: song, artists: artists.map { ArtistRef(id: 0, name: $0) },
                     album: AlbumRef(id: 0, name: album, picUrl: nil))
    }

    private func makeAlbum(id: Int, name: String, artist: String, size: Int, picUrl: String? = nil) throws -> AlbumSummary {
        var json: [String: Any] = ["id": id, "name": name, "artist": ["name": artist], "size": size]
        if let picUrl { json["picUrl"] = picUrl }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AlbumSummary.self, from: data)
    }

    private func makeArtist(id: Int, name: String, picUrl: String? = nil) throws -> ArtistSummary {
        var json: [String: Any] = ["id": id, "name": name]
        if let picUrl { json["picUrl"] = picUrl }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(ArtistSummary.self, from: data)
    }

    private func makePlaylist(id: Int, name: String) throws -> PlaylistSummary {
        try JSONDecoder().decode(PlaylistSummary.self, from: Data(#"{"id":\#(id),"name":"\#(name)"}"#.utf8))
    }

    private func songIdentity(_ track: Track) -> SearchIdentity? { SearchIdentity.song(track) }

    /// Runs one engine round on canned batches. `delay` stalls a
    /// provider's fetch; `failing` makes it throw instead.
    private func runEngine<Item: Identifiable>(
        batches: [MusicProvider: [Item]],
        providers: [MusicProvider] = [.netease, .qq, .kugou],
        delay: [MusicProvider: Duration] = [:],
        failing: Set<MusicProvider> = [],
        grace: Duration = .milliseconds(50),
        mergesWithinProvider: Bool = false,
        identity: @escaping (Item) -> SearchIdentity?,
        prefers: @escaping @MainActor (Item) -> Bool = { _ in true }
    ) async throws -> (groups: [AggregateSearchEngine<Item>.Group],
                       snapshots: [AggregateSearchEngine<Item>.Snapshot])
    where Item.ID == Int {
        var snapshots: [AggregateSearchEngine<Item>.Snapshot] = []
        let engine = AggregateSearchEngine<Item>(
            providers: providers, pageSize: 30, grace: grace,
            mergesWithinProvider: mergesWithinProvider,
            identity: identity, prefers: prefers,
            fetch: { provider, _, _ in
                if let wait = delay[provider] { try await Task.sleep(for: wait) }
                if failing.contains(provider) { throw NSError(domain: "AggregateSearchTests", code: 1) }
                return (batches[provider] ?? [], nil)
            })
        engine.onSnapshot = { snapshot in snapshots.append(snapshot) }
        let groups = try await engine.run()
        return (groups, snapshots)
    }

    // MARK: - Identity: songs

    func testSameSongMergesAcrossPlatforms() {
        let netease = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let qq = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        let a = songIdentity(netease)
        let b = songIdentity(qq)
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        XCTAssertTrue(a!.matches(b!))
    }

    func testLiveVersionDoesNotMergeWithStudio() {
        let studio = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let live = makeTrack(id: 2, name: "晴天 (Live)", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(studio)!.matches(songIdentity(live)!))
    }

    func testAccompanimentDoesNotMergeWithOriginal() {
        let original = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let backing = makeTrack(id: 2, name: "晴天 (伴奏)", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(original)!.matches(songIdentity(backing)!))
    }

    func testRemixDoesNotMergeWithOriginal() {
        let original = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let remix = makeTrack(id: 2, name: "晴天 (Remix)", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(original)!.matches(songIdentity(remix)!))
    }

    func testCoverListingOriginalSecondStillDoesNotMerge() {
        // A cover that lists the original singer second is still a
        // cover: each side's main artist must be credited by the other.
        let original = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let cover = makeTrack(id: 2, name: "晴天", artists: ["陈奕迅", "周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(original)!.matches(songIdentity(cover)!))
    }

    func testImpostorArtistDoesNotMerge() {
        // "周杰伦♚" is a decorated look-alike, not the singer.
        let real = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let fake = makeTrack(id: 2, name: "晴天", artists: ["周杰伦♚"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(real)!.matches(songIdentity(fake)!))
    }

    func testDurationBeyondThreeSecondsDoesNotMerge() {
        let a = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let close = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 182, source: .qq)
        let far = makeTrack(id: 3, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 184, source: .qq)
        XCTAssertTrue(songIdentity(a)!.matches(songIdentity(close)!))
        XCTAssertFalse(songIdentity(a)!.matches(songIdentity(far)!))
    }

    func testLiveDurationWindowIsOneSecond() {
        let a = makeTrack(id: 1, name: "晴天 (Live)", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let close = makeTrack(id: 2, name: "晴天 (Live)", artists: ["周杰伦"], album: "叶惠美", seconds: 180.5, source: .qq)
        let far = makeTrack(id: 3, name: "晴天 (Live)", artists: ["周杰伦"], album: "叶惠美", seconds: 181.5, source: .qq)
        XCTAssertTrue(songIdentity(a)!.matches(songIdentity(close)!))
        XCTAssertFalse(songIdentity(a)!.matches(songIdentity(far)!))
    }

    func testSongWithoutAlbumNeverMerges() {
        let noAlbum = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "", seconds: 180)
        XCTAssertNil(songIdentity(noAlbum))
    }

    func testPlainEditionDoesNotSplitIdentity() {
        // "原版" / "正式版" name the same recording, not a new one.
        let plain = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let originalEdition = makeTrack(id: 2, name: "晴天 (原版)", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        let formalEdition = makeTrack(id: 3, name: "晴天 (正式版)", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .kugou)
        XCTAssertTrue(songIdentity(plain)!.matches(songIdentity(originalEdition)!))
        XCTAssertTrue(songIdentity(plain)!.matches(songIdentity(formalEdition)!))
    }

    func testTraditionalAndSimplifiedAlbumTitlesMerge() {
        let simplified = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let traditional = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "葉惠美", seconds: 180, source: .qq)
        XCTAssertTrue(songIdentity(simplified)!.matches(songIdentity(traditional)!))
    }

    func testDifferentAlbumDoesNotMerge() {
        let a = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let b = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "十一月的萧邦", seconds: 180, source: .qq)
        XCTAssertFalse(songIdentity(a)!.matches(songIdentity(b)!))
    }

    // MARK: - Identity: albums and artists

    func testAlbumMergesWithinSizeTolerance() throws {
        let ten = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 10)
        let eleven = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 11)
        let eight = try makeAlbum(id: 3, name: "叶惠美", artist: "周杰伦", size: 8)
        XCTAssertTrue(SearchIdentity.album(ten)!.matches(SearchIdentity.album(eleven)!))
        XCTAssertTrue(SearchIdentity.album(ten)!.matches(SearchIdentity.album(eight)!))
    }

    func testAlbumSingleIsNotItsAlbum() throws {
        let album = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 10)
        let single = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 1)
        XCTAssertFalse(SearchIdentity.album(album)!.matches(SearchIdentity.album(single)!))
    }

    func testAlbumUnknownSizeDoesNotBlockMerge() throws {
        let known = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 10)
        let unknown = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 0)
        XCTAssertTrue(SearchIdentity.album(known)!.matches(SearchIdentity.album(unknown)!))
    }

    func testDeluxeAlbumIsADifferentEdition() throws {
        let plain = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 10)
        let deluxe = try makeAlbum(id: 2, name: "叶惠美 (Deluxe)", artist: "周杰伦", size: 10)
        XCTAssertFalse(SearchIdentity.album(plain)!.matches(SearchIdentity.album(deluxe)!))
    }

    func testArtistMergesOnSharedSpelling() throws {
        let a = try makeArtist(id: 1, name: "周杰伦")
        let b = try makeArtist(id: 2, name: "周杰伦 (Jay Chou)")
        XCTAssertTrue(SearchIdentity.artist(a)!.matches(SearchIdentity.artist(b)!))
    }

    func testArtistShinjitaiSpellingMerges() throws {
        // "久石譲" (NetEase) and "久石让" (QQ) are one person.
        let a = try makeArtist(id: 1, name: "久石譲")
        let b = try makeArtist(id: 2, name: "久石让")
        XCTAssertTrue(SearchIdentity.artist(a)!.matches(SearchIdentity.artist(b)!))
    }

    func testDecoratedArtistNeverMerges() throws {
        let decorated = try makeArtist(id: 1, name: "周杰伦♚")
        XCTAssertNil(SearchIdentity.artist(decorated))
    }

    func testDifferentArtistsDoNotMerge() throws {
        let a = try makeArtist(id: 1, name: "周杰伦")
        let b = try makeArtist(id: 2, name: "周杰能")
        XCTAssertFalse(SearchIdentity.artist(a)!.matches(SearchIdentity.artist(b)!))
    }

    // MARK: - Track.provider + shortName

    func testTrackProviderFromPlatformSong() {
        let qq = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180, source: .qq)
        XCTAssertEqual(qq.provider, .qq)
        let netease = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        XCTAssertEqual(netease.provider, .netease)
    }

    func testTrackProviderNilForHandleWithoutPlatformSong() throws {
        // Persisted JSON that kept a QQ mid but lost the song object:
        // the handle alone names no platform for certain.
        let track = try JSONDecoder().decode(Track.self, from: Data(#"{"id":-5,"name":"晴天","qqMid":"mid123"}"#.utf8))
        XCTAssertNil(track.provider)
    }

    func testTrackProviderForLocalTrack() {
        // Local tracks carry no platform song and no handle; they read
        // .netease by the decided rule, and must never be used as
        // search results, so this is locked, not guessed.
        let local = Track(localID: -1, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 180_000)
        XCTAssertEqual(local.provider, .netease)
    }

    func testProviderShortNames() {
        XCTAssertEqual(MusicProvider.netease.shortName, "网易")
        XCTAssertEqual(MusicProvider.qq.shortName, "QQ")
        XCTAssertEqual(MusicProvider.kugou.shortName, "酷狗")
        XCTAssertEqual(MusicProvider.qishui.shortName, "汽水")
        XCTAssertEqual(MusicProvider.bodian.shortName, "波点")
    }

    // MARK: - Engine: ordering

    func testRRFOrdersByCombinedRank() async throws {
        // #1 on one platform (1/3) beats #6 on two (2/8 = 1/4);
        // #1 on two (2/3) tops both.
        let x = makeTrack(id: 1, name: "X", artists: ["歌手X"], album: "专辑X", seconds: 180)
        let y = makeTrack(id: 2, name: "Y", artists: ["歌手Y"], album: "专辑Y", seconds: 180, source: .qq)
        let z = makeTrack(id: 3, name: "Z", artists: ["歌手Z"], album: "专辑Z", seconds: 180, source: .qq)
        let zKugou = makeTrack(id: 4, name: "Z", artists: ["歌手Z"], album: "专辑Z", seconds: 180, source: .kugou)
        let yKugou = makeTrack(id: 5, name: "Y", artists: ["歌手Y"], album: "专辑Y", seconds: 180, source: .kugou)
        func filler(id: Int, name: String, source: ProviderSongSource) -> Track {
            makeTrack(id: id, name: name, artists: ["歌手\(name)"], album: "专辑\(name)", seconds: 200, source: source)
        }
        let batches: [MusicProvider: [Track]] = [
            .netease: [x],
            .qq: [z, filler(id: 11, name: "Q1", source: .qq), filler(id: 12, name: "Q2", source: .qq),
                  filler(id: 13, name: "Q3", source: .qq), filler(id: 14, name: "Q4", source: .qq), y],
            .kugou: [zKugou, filler(id: 21, name: "K1", source: .kugou), filler(id: 22, name: "K2", source: .kugou),
                     filler(id: 23, name: "K3", source: .kugou), filler(id: 24, name: "K4", source: .kugou), yKugou],
        ]
        let result = try await runEngine(batches: batches, mergesWithinProvider: true, identity: SearchIdentity.song)
        let ids = result.groups.map(\.representative.id)
        XCTAssertEqual(result.groups.count, 11)
        XCTAssertEqual(ids[0], z.id, "#1 on two platforms must top the list")
        XCTAssertEqual(ids[1], x.id, "#1 on one platform must beat #6 on two")
        XCTAssertTrue(ids.firstIndex(of: y.id)! > ids.firstIndex(of: x.id)!)
    }

    // MARK: - Engine: stability + grace

    func testStabilityKeepsListedOrderWhenLateBatchArrives() async throws {
        let a = makeTrack(id: 1, name: "A", artists: ["歌手A"], album: "专辑A", seconds: 180)
        let aQQ = makeTrack(id: 2, name: "A", artists: ["歌手A"], album: "专辑A", seconds: 180, source: .qq)
        let b = makeTrack(id: 3, name: "B", artists: ["歌手B"], album: "专辑B", seconds: 180, source: .qq)
        let result = try await runEngine(
            batches: [.netease: [a], .qq: [aQQ, b]],
            delay: [.qq: .milliseconds(400)],
            grace: .milliseconds(50),
            mergesWithinProvider: true, identity: SearchIdentity.song)
        // First snapshot (grace): NetEase only, still settling.
        XCTAssertEqual(result.snapshots.count, 2)
        XCTAssertEqual(result.snapshots[0].groups.map(\.representative.id), [a.id])
        XCTAssertTrue(result.snapshots[0].isSettling)
        XCTAssertTrue(result.snapshots[0].failedProviders.isEmpty)
        // Final: QQ's copy joined A's group, B appended after it —
        // A never moved.
        XCTAssertEqual(result.groups.map(\.representative.id), [a.id, b.id])
        XCTAssertEqual(result.groups[0].versions.count, 2)
        XCTAssertEqual(result.groups[0].versions[0].provider, .netease)
        XCTAssertEqual(result.groups[0].versions[1].provider, .qq)
        XCTAssertFalse(result.snapshots[1].isSettling)
    }

    // MARK: - Engine: failures

    func testFailedProviderIsReportedNotFatal() async throws {
        let a = makeTrack(id: 1, name: "A", artists: ["歌手A"], album: "专辑A", seconds: 180)
        let result = try await runEngine(
            batches: [.netease: [a], .qq: [], .kugou: []],
            failing: [.qq],
            mergesWithinProvider: true, identity: SearchIdentity.song)
        XCTAssertEqual(result.groups.map(\.representative.id), [a.id])
        XCTAssertEqual(result.snapshots.last?.failedProviders, [.qq])
    }

    func testTotalFailureThrowsAndRetryWorks() async throws {
        // All three fail: the run throws.
        var threw = false
        do {
            _ = try await runEngine(
                batches: [MusicProvider: [Track]](),
                failing: [.netease, .qq, .kugou],
                mergesWithinProvider: true, identity: SearchIdentity.song)
        } catch {
            threw = true
        }
        XCTAssertTrue(threw, "all providers failing must throw")
        // A fresh engine with the same providers asks again and works:
        // the failure did not poison the next attempt.
        let a = makeTrack(id: 1, name: "A", artists: ["歌手A"], album: "专辑A", seconds: 180)
        let retry = try await runEngine(
            batches: [.netease: [a]],
            mergesWithinProvider: true, identity: SearchIdentity.song)
        XCTAssertEqual(retry.groups.map(\.representative.id), [a.id])
    }

    // MARK: - Engine: kind rules

    func testPlaylistsNeverMerge() async throws {
        let a = try makePlaylist(id: 1, name: "热门歌单")
        let b = try makePlaylist(id: 2, name: "热门歌单")
        let result = try await runEngine(
            batches: [.netease: [a], .qq: [b]],
            identity: { (_: PlaylistSummary) in nil })
        XCTAssertEqual(result.groups.count, 2)
    }

    func testSecondNamesakeFromSamePlatformStaysSeparateForArtists() async throws {
        // One platform listing "周杰伦" twice is two rows: a second
        // namesake is someone else, whom no other platform confirms.
        let first = try makeArtist(id: 1, name: "周杰伦")
        let second = try makeArtist(id: 2, name: "周杰伦")
        let result = try await runEngine(
            batches: [.qq: [first, second]],
            providers: [.qq],
            identity: SearchIdentity.artist)
        XCTAssertEqual(result.groups.count, 2)
    }

    func testSameSongListedTwiceOnOnePlatformMerges() async throws {
        // Songs are the exception: the same song listed twice on one
        // platform's album is still one song to play.
        let first = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let second = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 180)
        let result = try await runEngine(
            batches: [.netease: [first, second]],
            providers: [.netease],
            mergesWithinProvider: true, identity: SearchIdentity.song)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].versions.count, 1, "same platform, one version")
    }

    func testPrefersCoverForAlbums() async throws {
        // Two copies of one album: the one with a cover is shown, the
        // platform order only breaks ties between covered copies.
        let noCover = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 10)
        let covered = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 10, picUrl: "https://example.invalid/c.jpg")
        let result = try await runEngine(
            batches: [.netease: [noCover], .qq: [covered]],
            identity: SearchIdentity.album,
            prefers: { !($0.picUrl?.isEmpty ?? true) })
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].representative.id, covered.id)
    }
}
