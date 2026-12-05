import Foundation
import XCTest

@testable import HAoMusic

/// Phase 7 A (0.3.0): download isolation — `MusicAPI.ownPlatformDownload`
/// is the single routing table for the official half of
/// `songDownloadResource`: each track runs ONLY its own platform's
/// download step, never another platform's endpoint. Qishui, local and
/// unknown tracks have no own step (Qishui's playback URL may be a local
/// decrypted file, not a remote file). The unlock race is not part of
/// this table: it runs only the listener's own imported custom sources,
/// never platform official data.
///
/// Pure model tests: no singleton, no network, no audio.
final class DownloadIsolationTests: XCTestCase {

    private func artists() -> [ArtistRef] { [ArtistRef(id: 0, name: "Artist")] }
    private func album() -> AlbumRef { AlbumRef(id: 0, name: "Album", picUrl: nil) }

    private func neteaseSong() -> ProviderSong {
        ProviderSong(id: 123456, name: "NetEase Song", artists: "Artist",
                     album: "Album", coverURL: nil, duration: 180, source: .netease)
    }

    private func decodeTrack(json: String) throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(json.utf8))
    }

    func testNetEaseTrackRoutesToNetEase() {
        let track = Track(id: 123456, song: neteaseSong(), artists: artists(), album: album())
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: track), .netease)
    }

    func testLegacyNetEaseTrackRoutesToNetEase() throws {
        // No platform song, positive id, no foreign handle: NetEase.
        let track = try decodeTrack(json: #"{"id": 123456, "name": "NetEase Song"}"#)
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: track), .netease)
    }

    func testQQTrackRoutesToQQ() {
        let song = ProviderSong(id: 0, name: "QQ Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .qq, qqMid: "mid-1")
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: Track(qqSong: song)), .qq)
    }

    func testQQTrackWithPositiveIDRoutesToQQ() {
        // The id's sign never decides: a QQ track with a positive id is
        // still QQ, and must never reach the NetEase step.
        let song = ProviderSong(id: 999, name: "QQ Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .qq, qqMid: "mid-1")
        let track = Track(id: 999, song: song, artists: artists(), album: album())
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: track), .qq)
    }

    func testKugouTrackRoutesToKugou() {
        let song = ProviderSong(id: 0, name: "Kugou Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .kugou, kugouHash: "hash-1")
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: Track(kugouSong: song)), .kugou)
    }

    func testKugouTrackWithPositiveIDRoutesToKugou() {
        let song = ProviderSong(id: 999, name: "Kugou Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .kugou, kugouHash: "hash-1")
        let track = Track(id: 999, song: song, artists: artists(), album: album())
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: track), .kugou)
    }

    func testBodianTrackRoutesToBodian() {
        let song = ProviderSong(id: 0, name: "Bodian Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .bodian,
                                bodian: BodianTrackReference(musicID: "bd-1"))
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: Track(bodianSong: song)), .bodian)
    }

    func testQishuiTrackHasNoDownloadStep() {
        let song = ProviderSong(id: 0, name: "Qishui Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .qishui,
                                qishui: QishuiTrackReference(trackID: "qs-1"))
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: Track(qishuiSong: song)), .none)
    }

    func testLocalTrackHasNoDownloadStep() {
        let track = Track(localID: -1, name: "Local Song", artist: "Artist", album: "Album", durationMS: 180000)
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: track), .none)
    }

    func testDecodedForeignHandleWithoutPlatformSongHasNoDownloadStep() throws {
        // A persisted track can carry a foreign handle without its
        // platform song: it must route to no step — never to NetEase —
        // because no own-platform call can be built for it.
        let kugou = try decodeTrack(json: #"{"id": 123456, "name": "Kugou Song", "kugouHash": "hash-1"}"#)
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: kugou), .none)
        let qishui = try decodeTrack(json: #"{"id": 123456, "name": "Qishui Song", "qishuiTrackID": "qs-1"}"#)
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: qishui), .none)
        let bodian = try decodeTrack(json: #"{"id": 123456, "name": "Bodian Song", "bodianMusicID": "bd-1"}"#)
        XCTAssertEqual(MusicAPI.ownPlatformDownload(for: bodian), .none)
    }

    // MARK: - Duration agreement (Bodian step)

    private func track(durationMS: Int) -> Track {
        Track(localID: -1, name: "Song", artist: "Artist", album: "Album", durationMS: durationMS)
    }

    func testDownloadDurationAgreesWithinTolerance() {
        // Half a second of rounding is fine.
        XCTAssertTrue(MusicAPI.downloadDurationAgrees(resourceDurationMS: 180500, track: track(durationMS: 180000)))
        XCTAssertTrue(MusicAPI.downloadDurationAgrees(resourceDurationMS: 179000, track: track(durationMS: 180000)))
    }

    func testDownloadDurationRejectsTrialLength() {
        // A 30 s clip passed off as a 180 s song must not download.
        XCTAssertFalse(MusicAPI.downloadDurationAgrees(resourceDurationMS: 30000, track: track(durationMS: 180000)))
    }

    func testDownloadDurationMissingOnEitherSideIsAccepted() {
        XCTAssertTrue(MusicAPI.downloadDurationAgrees(resourceDurationMS: 0, track: track(durationMS: 180000)))
        XCTAssertTrue(MusicAPI.downloadDurationAgrees(resourceDurationMS: 180000, track: track(durationMS: 0)))
    }

    // MARK: - Download offer gate (Phase 10 C)

    /// The gate is `ownPlatformDownload != .none || hasEnabledCustomSources`:
    /// a track is offered a download button when its own platform can serve
    /// it, or when an enabled custom source's unlock race may serve it.
    /// Qishui has no own step, so with no enabled custom source the button
    /// is hidden instead of offering a download that can only fail.

    private func qishuiSong() -> ProviderSong {
        ProviderSong(id: 0, name: "Qishui Song", artists: "Artist", album: "Album",
                     coverURL: nil, duration: 180, source: .qishui,
                     qishui: QishuiTrackReference(trackID: "qs-1"))
    }

    private func qishuiTrack() -> Track { Track(qishuiSong: qishuiSong()) }
    private func neteaseTrack() -> Track {
        Track(id: 123456, song: neteaseSong(), artists: artists(), album: album())
    }

    func testQishuiTrackNotOfferedWithoutCustomSource() {
        XCTAssertFalse(MusicAPI.isDownloadOffered(for: qishuiTrack(), hasEnabledCustomSources: false))
    }

    func testQishuiTrackOfferedWithEnabledCustomSource() {
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: qishuiTrack(), hasEnabledCustomSources: true))
    }

    func testKugouTrackOfferedWithoutCustomSource() {
        let song = ProviderSong(id: 0, name: "Kugou Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .kugou, kugouHash: "hash-1")
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: Track(kugouSong: song), hasEnabledCustomSources: false))
    }

    func testBodianTrackOfferedWithoutCustomSource() {
        let song = ProviderSong(id: 0, name: "Bodian Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .bodian,
                                bodian: BodianTrackReference(musicID: "bd-1"))
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: Track(bodianSong: song), hasEnabledCustomSources: false))
    }

    func testNetEaseTrackOfferedWithoutCustomSource() {
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: neteaseTrack(), hasEnabledCustomSources: false))
    }

    func testQQTrackOfferedWithoutCustomSource() {
        let song = ProviderSong(id: 0, name: "QQ Song", artists: "Artist", album: "Album",
                                coverURL: nil, duration: 180, source: .qq, qqMid: "mid-1")
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: Track(qqSong: song), hasEnabledCustomSources: false))
    }

    func testLocalTrackNotOfferedWithoutCustomSource() {
        let track = Track(localID: -1, name: "Local Song", artist: "Artist", album: "Album", durationMS: 180000)
        XCTAssertFalse(MusicAPI.isDownloadOffered(for: track, hasEnabledCustomSources: false))
    }

    func testLocalTrackOfferedWithEnabledCustomSource() {
        // The unlock race runs by song name, so an enabled custom source
        // may serve even a local track — same as the resolver chain.
        let track = Track(localID: -1, name: "Local Song", artist: "Artist", album: "Album", durationMS: 180000)
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: track, hasEnabledCustomSources: true))
    }

    func testCollectionOfferedWhenAnyTrackOffered() {
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: [qishuiTrack(), neteaseTrack()],
                                                 hasEnabledCustomSources: false))
    }

    func testCollectionNotOfferedWhenAllTracksUnoffered() {
        XCTAssertFalse(MusicAPI.isDownloadOffered(for: [qishuiTrack(), qishuiTrack()],
                                                  hasEnabledCustomSources: false))
    }

    func testCollectionOfferedWithEnabledCustomSource() {
        XCTAssertTrue(MusicAPI.isDownloadOffered(for: [qishuiTrack(), qishuiTrack()],
                                                 hasEnabledCustomSources: true))
    }

    func testCollectionEmptyWithoutCustomSource() {
        // The pure function says false for an empty collection; the
        // collection button still shows while its tracks are loading
        // (empty == loading), so this only pins the function, not the view.
        XCTAssertFalse(MusicAPI.isDownloadOffered(for: [], hasEnabledCustomSources: false))
    }

    @MainActor
    func testCustomSourceEnabledFlagIsAvailableSynchronously() throws {
        // Loading state: the enabled flag is persisted on disk and read
        // synchronously in the store's init, so the gate never has a
        // window where the button shows and then disappears. An enabled
        // source reads true (and a disabled one false) with no await and
        // no load step.
        let enabled = CustomSource(id: "src-on", name: "On", summary: "", version: "1",
                                   author: "", homepage: "", script: "lx-test", sourceURL: nil,
                                   isEnabled: true, importedAt: Date(), capabilities: nil)
        let disabled = CustomSource(id: "src-off", name: "Off", summary: "", version: "1",
                                    author: "", homepage: "", script: "lx-test", sourceURL: nil,
                                    isEnabled: false, importedAt: Date(), capabilities: nil)
        let enabledURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("p10c-sources-on-\(UUID().uuidString).json")
        let disabledURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("p10c-sources-off-\(UUID().uuidString).json")
        try JSONEncoder().encode([enabled]).write(to: enabledURL)
        try JSONEncoder().encode([disabled]).write(to: disabledURL)
        defer {
            try? FileManager.default.removeItem(at: enabledURL)
            try? FileManager.default.removeItem(at: disabledURL)
        }
        XCTAssertTrue(CustomSourceStore(fileURL: enabledURL).hasEnabledSources)
        XCTAssertFalse(CustomSourceStore(fileURL: disabledURL).hasEnabledSources)
    }
}
