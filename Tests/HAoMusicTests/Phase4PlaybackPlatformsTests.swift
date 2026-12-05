import Foundation
import XCTest

@testable import HAoMusic

/// Phase 4 (Coda 0.1.5 N6 + N7 + N17): platform order, the fraction
/// resume clamp, the stall predicate, the page-cache freshness rule,
/// and the identity matching the page switch relies on. No
/// singletons under test own the network, no audio: the order store
/// runs on an isolated UserDefaults suite, the rest is pure logic.
/// @MainActor: the store and PlaybackPlatforms are MainActor-isolated;
/// awaited calls must never sit inside an XCTAssert (pull the value
/// out first, then assert on the plain value).
@MainActor
final class Phase4PlaybackPlatformsTests: XCTestCase {

    // MARK: - Builders

    private func makeSuite() -> UserDefaults {
        UserDefaults(suiteName: "test-phase4-\(UUID().uuidString)")!
    }

    private func makeAlbum(id: Int, name: String, artist: String, size: Int) throws -> AlbumSummary {
        let json: [String: Any] = ["id": id, "name": name, "artist": ["name": artist], "size": size]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AlbumSummary.self, from: data)
    }

    private func makeArtist(id: Int, name: String) throws -> ArtistSummary {
        let json: [String: Any] = ["id": id, "name": name, "picUrl": ""]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(ArtistSummary.self, from: data)
    }

    private func makeTrack(id: Int, name: String, artists: [String], album: String,
                           seconds: TimeInterval, source: ProviderSongSource = .netease) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artists.joined(separator: " / "),
                                album: album, coverURL: nil, duration: seconds, source: source)
        return Track(id: id, song: song, artists: artists.map { ArtistRef(id: 0, name: $0) },
                     album: AlbumRef(id: 0, name: album, picUrl: nil))
    }

    // MARK: - Platform order store

    func testDefaultOrderIsNeteaseQQKugouQishuiBodian() {
        let store = PlatformOrderStore(defaults: makeSuite())
        XCTAssertEqual(store.order, [.netease, .qq, .kugou, .qishui, .bodian])
    }

    func testMovePersistsAcrossInstances() {
        let suite = makeSuite()
        let store = PlatformOrderStore(defaults: suite)
        store.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(store.order, [.qq, .netease, .kugou, .qishui, .bodian])
        // A fresh instance on the same suite reads the moved order.
        let reloaded = PlatformOrderStore(defaults: suite)
        XCTAssertEqual(reloaded.order, [.qq, .netease, .kugou, .qishui, .bodian])
    }

    func testOrderNormalizesUnknownAndMissingProviders() {
        let suite = makeSuite()
        suite.set(["qq", "bogus", "netease"], forKey: "music.platformOrder.v1")
        let store = PlatformOrderStore(defaults: suite)
        // Unknown raw values are dropped; missing providers are
        // appended in default order.
        XCTAssertEqual(store.order, [.qq, .netease, .kugou, .qishui, .bodian])
    }

    func testReplacementOptOutPersists() {
        let suite = makeSuite()
        let store = PlatformOrderStore(defaults: suite)
        XCTAssertTrue(PlatformOrderStore.isReplacementTarget(.netease, defaults: suite))
        store.setReplacementTarget(.netease, allowed: false)
        XCTAssertFalse(PlatformOrderStore.isReplacementTarget(.netease, defaults: suite))
        XCTAssertFalse(store.replacementOptOut.isEmpty)
        let reloaded = PlatformOrderStore(defaults: suite)
        XCTAssertTrue(reloaded.replacementOptOut.contains(.netease))
        store.setReplacementTarget(.netease, allowed: true)
        XCTAssertTrue(PlatformOrderStore.isReplacementTarget(.netease, defaults: suite))
    }

    func testOrderedSortsByUserOrder() {
        let suite = makeSuite()
        let store = PlatformOrderStore(defaults: suite)
        store.move(fromOffsets: IndexSet(integer: 4), toOffset: 0)
        XCTAssertEqual(store.ordered([.netease, .qq, .bodian]), [.bodian, .netease, .qq])
    }

    func testMergedSearchFollowsTheUserOrder() {
        // The order drives the merged list: with QQ first, QQ's copy
        // wins the dedup. Restores the shared default afterwards.
        let key = "music.platformOrder.v1"
        let previous = UserDefaults.standard.array(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.set(["qq", "netease", "kugou", "qishui", "bodian"], forKey: key)
        XCTAssertEqual(MergedSearch.providerPriority.first, .qq)
        let netease = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 240)
        let qq = makeTrack(id: 2, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 240, source: .qq)
        let merged = MergedSearch.merge([.netease: [netease], .qq: [qq]])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].id, qq.id)
    }

    // MARK: - Fraction resume clamp (§10.4d)

    func testClampedResumePositionKeepsTheFraction() {
        // A third through the old song lands a third through the new one.
        let position = PlaybackPlatforms.clampedResumePosition(currentPosition: 60, currentDuration: 180, newDuration: 200)
        XCTAssertEqual(position, 200.0 / 3.0, accuracy: 0.001)
    }

    func testClampedResumePositionOnShorterVersion() {
        let position = PlaybackPlatforms.clampedResumePosition(currentPosition: 90, currentDuration: 180, newDuration: 100)
        XCTAssertEqual(position, 50, accuracy: 0.001)
    }

    func testClampedResumePositionNeverLandsOnTheLastSecond() {
        // Almost at the end of a 180 s song, switching to a 100 s
        // version: the fraction would land past the last second, so
        // it clamps to duration − 1 instead of ending the song.
        let position = PlaybackPlatforms.clampedResumePosition(currentPosition: 179, currentDuration: 180, newDuration: 100)
        XCTAssertEqual(position, 99, accuracy: 0.001)
    }

    func testClampedResumePositionWithUnknownDurationsIsZero() {
        XCTAssertEqual(PlaybackPlatforms.clampedResumePosition(currentPosition: 10, currentDuration: 0, newDuration: 100), 0)
        XCTAssertEqual(PlaybackPlatforms.clampedResumePosition(currentPosition: 10, currentDuration: 100, newDuration: 0), 0)
    }

    // MARK: - Stall predicate

    func testIsStalledNeedsTenSecondsWithoutAdvancing() {
        XCTAssertFalse(PlayerServiceIOS.isStalled(positionAdvanced: false, elapsed: .seconds(9)))
        XCTAssertTrue(PlayerServiceIOS.isStalled(positionAdvanced: false, elapsed: .seconds(10)))
        XCTAssertFalse(PlayerServiceIOS.isStalled(positionAdvanced: true, elapsed: .seconds(60)))
    }

    // MARK: - Page cache freshness (§10.34)

    func testPageCacheFreshnessExpiresAfterAnHour() {
        let now = Date()
        XCTAssertTrue(PlatformPages.isFresh(date: now.addingTimeInterval(-3_599), now: now))
        XCTAssertFalse(PlatformPages.isFresh(date: now.addingTimeInterval(-3_600), now: now))
        XCTAssertFalse(PlatformPages.isFresh(date: now.addingTimeInterval(-7_200), now: now))
    }

    // MARK: - Album / artist identity (the page switch's matcher)

    func testAlbumIdentityMatchesWithinSizeTolerance() throws {
        let source = SearchIdentity.album(named: "叶惠美", artist: "周杰伦", trackCount: 11)
        let candidate = try SearchIdentity.album(makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 10))
        XCTAssertNotNil(source)
        XCTAssertNotNil(candidate)
        XCTAssertTrue(source!.matches(candidate!))
    }

    func testAlbumIdentityRejectsAnotherArtist() throws {
        let source = SearchIdentity.album(named: "叶惠美", artist: "周杰伦", trackCount: 11)
        let candidate = try SearchIdentity.album(makeAlbum(id: 2, name: "叶惠美", artist: "林俊杰", size: 11))
        XCTAssertFalse(source!.matches(candidate!))
    }

    func testAlbumIdentityRejectsASinglePosingAsItsAlbum() throws {
        // 10 tracks vs 3: more than two apart and under 70% — a
        // single is not its album.
        let source = SearchIdentity.album(named: "晴天", artist: "周杰伦", trackCount: 10)
        let candidate = try SearchIdentity.album(makeAlbum(id: 2, name: "晴天", artist: "周杰伦", size: 3))
        XCTAssertFalse(source!.matches(candidate!))
    }

    func testAlbumIdentityMatchesWhenSizeIsUnknown() throws {
        // An unknown size never blocks a match (platforms miss tracks
        // and often report no count at all).
        let source = SearchIdentity.album(named: "叶惠美", artist: "周杰伦", trackCount: 0)
        let candidate = try SearchIdentity.album(makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 11))
        XCTAssertTrue(source!.matches(candidate!))
    }

    func testArtistIdentityRejectsDecoratedNames() throws {
        // Every platform has its own "周杰伦." and "周杰伦♚"; they are
        // not one person, so a decorated name never gets an identity.
        let decorated = try SearchIdentity.artist(makeArtist(id: 1, name: "周杰伦♚"))
        XCTAssertNil(decorated)
        let plain = try SearchIdentity.artist(makeArtist(id: 2, name: "周杰伦"))
        XCTAssertNotNil(plain)
    }

    func testArtistIdentityMatchesSameName() throws {
        let source = try SearchIdentity.artist(makeArtist(id: 1, name: "周杰伦"))
        let candidate = try SearchIdentity.artist(makeArtist(id: 2, name: "周杰伦"))
        XCTAssertTrue(source!.matches(candidate!))
        let other = try SearchIdentity.artist(makeArtist(id: 3, name: "林俊杰"))
        XCTAssertFalse(source!.matches(other!))
    }
}
