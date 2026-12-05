import Foundation
import XCTest

@testable import HAoMusic

/// Phase 5 (Coda 0.1.5 N2 + N9 + N10): aggregate collections merge,
/// liked-songs round-robin merge, refresh gate, sublist paging, and the
/// aggregate mode enable/guest rules. Pure logic only: no network, no
/// audio. @MainActor: AggregateMode and the gate are MainActor-isolated;
/// awaited calls never sit inside an XCTAssert (see the
/// DownloadPhase2Tests lesson — pull the value out first, then assert
/// on the plain value).
@MainActor
final class Phase5AggregateModeTests: XCTestCase {

    // MARK: - Builders

    private func makeTrack(id: Int, name: String, artists: [String], album: String,
                           seconds: TimeInterval) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artists.joined(separator: " / "),
                                album: album, coverURL: nil, duration: seconds, source: .netease)
        return Track(id: id, song: song, artists: artists.map { ArtistRef(id: 0, name: $0) },
                     album: AlbumRef(id: 0, name: album, picUrl: nil))
    }

    private func makeAlbum(id: Int, name: String, artist: String, size: Int) throws -> AlbumSummary {
        let json: [String: Any] = ["id": id, "name": name, "artist": ["name": artist], "size": size]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AlbumSummary.self, from: data)
    }

    private func makeArtist(id: Int, name: String) throws -> ArtistSummary {
        let json: [String: Any] = ["id": id, "name": name]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(ArtistSummary.self, from: data)
    }

    /// Pure identity checks, passed as closures to the nonisolated merge:
    /// nonisolated so the @MainActor test class can hand them over.
    private nonisolated func albumSame(_ a: AlbumSummary, _ b: AlbumSummary) -> Bool {
        guard let ia = SearchIdentity.album(a), let ib = SearchIdentity.album(b) else { return false }
        return ia.matches(ib)
    }

    private nonisolated func artistSame(_ a: ArtistSummary, _ b: ArtistSummary) -> Bool {
        guard let ia = SearchIdentity.artist(a), let ib = SearchIdentity.artist(b) else { return false }
        return ia.matches(ib)
    }

    private func testDefaults() -> UserDefaults {
        let suite = UserDefaults(suiteName: "Phase5AggregateModeTests")!
        suite.removePersistentDomain(forName: "Phase5AggregateModeTests")
        return suite
    }

    // MARK: - CollectedItem.merge (albums)

    func testSameAlbumAcrossPlatformsMerges() throws {
        let netease = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 11)
        let qq = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 11)
        let merged = CollectedItem<AlbumSummary>.merge(
            [(provider: .netease, items: [netease]), (provider: .qq, items: [qq])],
            isSame: albumSame)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].platforms, [.netease, .qq])
        XCTAssertEqual(merged[0].hits.first?.provider, .netease)
        XCTAssertEqual(merged[0].item.id, 1)
    }

    func testLiveAlbumStaysSeparate() throws {
        let plain = try makeAlbum(id: 1, name: "晴天", artist: "周杰伦", size: 10)
        let live = try makeAlbum(id: 2, name: "晴天 (Live)", artist: "周杰伦", size: 10)
        let merged = CollectedItem<AlbumSummary>.merge(
            [(provider: .netease, items: [plain]), (provider: .qq, items: [live])],
            isSame: albumSame)
        XCTAssertEqual(merged.count, 2)
    }

    func testSamePlatformSecondNamesakeStaysSeparate() throws {
        // NetEase lists the same album twice (two ids, same name/artist/
        // size); QQ has it once. The second NetEase copy must NOT merge
        // into the card that already has NetEase.
        let first = try makeAlbum(id: 1, name: "叶惠美", artist: "周杰伦", size: 11)
        let second = try makeAlbum(id: 3, name: "叶惠美", artist: "周杰伦", size: 11)
        let qq = try makeAlbum(id: 2, name: "叶惠美", artist: "周杰伦", size: 11)
        let merged = CollectedItem<AlbumSummary>.merge(
            [(provider: .netease, items: [first, second]), (provider: .qq, items: [qq])],
            isSame: albumSame)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].platforms, [.netease, .qq])
        XCTAssertEqual(merged[1].platforms, [.netease])
        XCTAssertEqual(merged[1].item.id, 3)
    }

    // MARK: - CollectedItem.merge (artists)

    func testSameArtistAcrossPlatformsMerges() throws {
        let netease = try makeArtist(id: 1, name: "周杰伦")
        let qq = try makeArtist(id: 2, name: "周杰伦")
        let merged = CollectedItem<ArtistSummary>.merge(
            [(provider: .netease, items: [netease]), (provider: .qq, items: [qq])],
            isSame: artistSame)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].platforms, [.netease, .qq])
    }

    func testDecoratedArtistNeverMerges() throws {
        // Every platform has its own "周杰伦♚": a decorated name never
        // gets an identity, so it never merges with the plain name.
        let plain = try makeArtist(id: 1, name: "周杰伦")
        let decorated = try makeArtist(id: 2, name: "周杰伦♚")
        let merged = CollectedItem<ArtistSummary>.merge(
            [(provider: .netease, items: [plain]), (provider: .qq, items: [decorated])],
            isSame: artistSame)
        XCTAssertEqual(merged.count, 2)
    }

    // MARK: - LikedSongsSources.merge

    func testLikedMergeIsRoundRobin() {
        let a1 = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 240)
        let a2 = makeTrack(id: 2, name: "七里香", artists: ["周杰伦"], album: "七里香", seconds: 240)
        let b1 = makeTrack(id: 3, name: "稻香", artists: ["周杰伦"], album: "魔杰座", seconds: 240)
        let merged = LikedSongsSources.merge([
            (provider: .netease, tracks: [a1, a2]),
            (provider: .qq, tracks: [b1]),
        ])
        XCTAssertEqual(merged.map(\.track.id), [1, 3, 2])
        XCTAssertEqual(merged.map(\.provider), [.netease, .qq, .netease])
    }

    func testLikedMergeDedupsByID() {
        // The same numeric id on two platforms appears once, under the
        // first platform that listed it.
        let a = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 240)
        let b = makeTrack(id: 1, name: "晴天", artists: ["周杰伦"], album: "叶惠美", seconds: 240)
        let c = makeTrack(id: 2, name: "七里香", artists: ["周杰伦"], album: "七里香", seconds: 240)
        let merged = LikedSongsSources.merge([
            (provider: .netease, tracks: [a]),
            (provider: .qq, tracks: [b, c]),
        ])
        XCTAssertEqual(merged.map(\.track.id), [1, 2])
        XCTAssertEqual(merged[0].provider, .netease)
    }

    // MARK: - PanelRefreshGate

    func testGateBlocksDuplicateAndFreshReload() {
        let gate = PanelRefreshGate()
        let ticket = gate.begin(key: "qq:1", lifetime: 300)
        XCTAssertNotNil(ticket)
        // Same key while the load is in flight: no second load.
        let second = gate.begin(key: "qq:1", lifetime: 300)
        XCTAssertNil(second)
        // A fresh success blocks a reload inside the lifetime.
        gate.finish(ticket!, success: true)
        let third = gate.begin(key: "qq:1", lifetime: 300)
        XCTAssertNil(third)
        // Force skips the freshness check.
        let forced = gate.begin(key: "qq:1", lifetime: 300, force: true)
        XCTAssertNotNil(forced)
        gate.finish(forced!, success: true)
    }

    func testGateInvalidationClearsFreshness() {
        let gate = PanelRefreshGate()
        let ticket = gate.begin(key: "qq:1", lifetime: 300)
        XCTAssertNotNil(ticket)
        gate.finish(ticket!, success: true)
        gate.invalidate()
        let next = gate.begin(key: "qq:1", lifetime: 300)
        XCTAssertNotNil(next)
        gate.finish(next!, success: false)
    }

    func testGateRejectsStaleTicket() {
        let gate = PanelRefreshGate()
        let first = gate.begin(key: "a", lifetime: 300)
        XCTAssertNotNil(first)
        // A forced load supersedes the in-flight ticket.
        let second = gate.begin(key: "a", lifetime: 300, force: true)
        XCTAssertNotNil(second)
        XCTAssertFalse(gate.accepts(first!))
        XCTAssertTrue(gate.accepts(second!))
        gate.finish(second!, success: true)
    }

    // MARK: - fetchAllSublist

    func testFetchAllSublistPagesUntilHasMoreFalse() async throws {
        var calls = 0
        let result = try await MusicAPI.fetchAllSublist { _, _ in
            calls += 1
            let page = calls == 1 ? [1, 2] : [3]
            return MusicAPI.SublistResponse(data: page, count: nil, hasMore: calls < 2)
        }
        XCTAssertEqual(result, [1, 2, 3])
        XCTAssertEqual(calls, 2)
    }

    func testFetchAllSublistStopsOnEmptyPage() async throws {
        var calls = 0
        let result = try await MusicAPI.fetchAllSublist { _, _ in
            calls += 1
            // The first page claims more, but the second comes back empty:
            // the service is not advancing, so paging stops.
            return MusicAPI.SublistResponse(data: calls == 1 ? [7] : [], count: nil, hasMore: true)
        }
        XCTAssertEqual(result, [7])
        XCTAssertEqual(calls, 2)
    }

    func testFetchAllSublistSafetyCap() async throws {
        var calls = 0
        let result = try await MusicAPI.fetchAllSublist { _, _ in
            calls += 1
            return MusicAPI.SublistResponse(data: Array(repeating: 1, count: 500), count: nil, hasMore: true)
        }
        XCTAssertEqual(result.count, 5000)
        XCTAssertEqual(calls, 10)
    }

    // MARK: - AggregateMode enable / guest rules

    func testAggregateModeEnablePersists() {
        let suite = testDefaults()
        defer { suite.removePersistentDomain(forName: "Phase5AggregateModeTests") }
        let mode = AggregateMode(defaults: suite)
        XCTAssertTrue(mode.isEnabled(.qq))
        mode.setEnabled(false, provider: .qq)
        XCTAssertFalse(mode.isEnabled(.qq))
        // A fresh instance on the same defaults reads the stored value.
        let reloaded = AggregateMode(defaults: suite)
        XCTAssertFalse(reloaded.isEnabled(.qq))
        mode.setEnabled(true, provider: .qq)
        XCTAssertTrue(AggregateMode(defaults: suite).isEnabled(.qq))
    }

    func testAggregateModeGuestToggle() {
        let suite = testDefaults()
        defer { suite.removePersistentDomain(forName: "Phase5AggregateModeTests") }
        let mode = AggregateMode(defaults: suite)
        XCTAssertFalse(mode.isUsingGuest(.qq))
        mode.toggleGuest(.qq)
        XCTAssertTrue(mode.isUsingGuest(.qq))
        XCTAssertTrue(AggregateMode(defaults: suite).isUsingGuest(.qq))
        mode.toggleGuest(.qq)
        XCTAssertFalse(mode.isUsingGuest(.qq))
    }

    func testAggregateBrowsingDefaultsOff() {
        let suite = testDefaults()
        defer { suite.removePersistentDomain(forName: "Phase5AggregateModeTests") }
        let mode = AggregateMode(defaults: suite)
        XCTAssertFalse(mode.isAggregateBrowsing)
        mode.isAggregateBrowsing = true
        XCTAssertTrue(AggregateMode(defaults: suite).isAggregateBrowsing)
    }
}
