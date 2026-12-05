import Foundation
import XCTest

@testable import HAoMusic

/// Phase 7 (Coda 0.1.5 N14 + N15 + I5): source pickers + automatic
/// preference. Pure logic only — no singletons with network, no audio.
/// Values are pulled out before asserting, never awaited inside an
/// XCTAssert (see the DownloadPhase2Tests lesson).
@MainActor
final class Phase7SourcePickerTests: XCTestCase {

    // MARK: - Builders

    private func makePin(sourceID: String = "s1", sourceName: String = "脚本",
                         platform: String = "wy", token: String = "flac") -> CustomSourcePin {
        CustomSourcePin(sourceID: sourceID, sourceName: sourceName, platform: platform, token: token)
    }

    private func makeRow(pin: CustomSourcePin, quality: AudioQuality?,
                         elapsed: TimeInterval, bytes: Int64?) -> DownloadSourceSearch.Row {
        DownloadSourceSearch.Row(id: "\(pin.sourceID):\(pin.platform)", sourceID: pin.sourceID,
                                 sourceName: pin.sourceName, platform: pin.platform, pin: pin,
                                 result: .found(quality: quality, format: .flac, byteCount: bytes,
                                                bitrate: 900_000, elapsed: elapsed))
    }

    private func makeTrack(id: Int = 1) -> Track {
        let song = ProviderSong(id: id, name: "歌", artists: "歌手",
                                album: "专辑", coverURL: nil, duration: 180, source: .netease)
        return Track(id: id, song: song, artists: [ArtistRef(id: 0, name: "歌手")],
                     album: AlbumRef(id: 0, name: "专辑", picUrl: nil))
    }

    // MARK: - Pin: tier label + Codable round-trip

    func testPinQualityMapping() {
        XCTAssertEqual(CustomSourcePin.quality(token: "128k"), .standard)
        XCTAssertEqual(CustomSourcePin.quality(token: "320k"), .exhigh)
        XCTAssertEqual(CustomSourcePin.quality(token: "flac"), .lossless)
        XCTAssertEqual(CustomSourcePin.quality(token: "flac24bit"), .hires)
        XCTAssertEqual(CustomSourcePin.quality(token: "something-new"), .hires)
        let pin = makePin(token: "320k")
        XCTAssertEqual(pin.quality, .exhigh)
    }

    func testPinCodableRoundTrip() throws {
        let pin = makePin(sourceID: "nianxin", sourceName: "念心", platform: "tx", token: "flac")
        let data = try JSONEncoder().encode(pin)
        let decoded = try JSONDecoder().decode(CustomSourcePin.self, from: data)
        XCTAssertEqual(decoded, pin)
        XCTAssertEqual(decoded.platformName, "QQ 音乐")
    }

    func testPinPlatformNames() {
        XCTAssertEqual(makePin(platform: "wy").platformName, "网易云")
        XCTAssertEqual(makePin(platform: "tx").platformName, "QQ 音乐")
        XCTAssertEqual(makePin(platform: "kg").platformName, "酷狗音乐")
        XCTAssertEqual(makePin(platform: "kw").platformName, "酷我音乐")
    }

    // MARK: - bestPin: tier, then elapsed, then bytes; nil below all

    func testBestPinPrefersHighestMeasuredTier() {
        let low = makeRow(pin: makePin(sourceID: "a"), quality: .standard, elapsed: 0.1, bytes: 100)
        let high = makeRow(pin: makePin(sourceID: "b"), quality: .lossless, elapsed: 9.0, bytes: 10)
        let best = DownloadSourceSearch.bestPin(in: [low, high])
        XCTAssertEqual(best?.sourceID, "b")
    }

    func testBestPinBreaksTierTiesByElapsedThenBytes() {
        let slow = makeRow(pin: makePin(sourceID: "a"), quality: .lossless, elapsed: 2.0, bytes: 100)
        let fast = makeRow(pin: makePin(sourceID: "b"), quality: .lossless, elapsed: 0.5, bytes: 10)
        let best = DownloadSourceSearch.bestPin(in: [slow, fast])
        XCTAssertEqual(best?.sourceID, "b")
        let small = makeRow(pin: makePin(sourceID: "c"), quality: .lossless, elapsed: 0.5, bytes: 10)
        let big = makeRow(pin: makePin(sourceID: "d"), quality: .lossless, elapsed: 0.5, bytes: 100)
        let bestByBytes = DownloadSourceSearch.bestPin(in: [small, big])
        XCTAssertEqual(bestByBytes?.sourceID, "d")
    }

    func testBestPinRanksUnmeasuredBelowEveryMeasuredTier() {
        let unknown = makeRow(pin: makePin(sourceID: "a"), quality: nil, elapsed: 0.1, bytes: 1_000_000)
        let measured = makeRow(pin: makePin(sourceID: "b"), quality: .standard, elapsed: 9.0, bytes: 10)
        let best = DownloadSourceSearch.bestPin(in: [unknown, measured])
        XCTAssertEqual(best?.sourceID, "b")
        let none = DownloadSourceSearch.bestPin(in: [unknown])
        XCTAssertEqual(none?.sourceID, "a")
        let empty = DownloadSourceSearch.bestPin(in: [])
        XCTAssertNil(empty)
    }

    // MARK: - Row detail line: measured tier, or "未知音质"

    func testRowDetailLineLabelsUnmeasuredAsUnknownQuality() {
        let unknown = makeRow(pin: makePin(), quality: nil, elapsed: 1.2, bytes: 4_194_304)
        let line = unknown.detailLine
        XCTAssertTrue(line.contains("未知音质"))
        XCTAssertTrue(line.contains("1.2 秒"))
        let measured = makeRow(pin: makePin(), quality: .lossless, elapsed: 0.5, bytes: nil)
        let measuredLine = measured.detailLine
        XCTAssertTrue(measuredLine.contains(AudioQuality.lossless.displayName))
        XCTAssertFalse(measuredLine.contains("未知音质"))
    }

    // MARK: - AudioProbe.format: header bytes only, never the URL

    func testProbeFormatFromHeader() {
        XCTAssertEqual(AudioProbe.format(header: Data("fLaCxxxx".utf8)), .flac)
        var mp4 = Data([0, 0, 0, 0])
        mp4.append(Data("ftyp".utf8))
        XCTAssertEqual(AudioProbe.format(header: mp4), .m4a)
        XCTAssertEqual(AudioProbe.format(header: Data("ID3xxxx".utf8)), .mp3)
        XCTAssertEqual(AudioProbe.format(header: Data([0xFF, 0xFB, 0x90, 0x00])), .mp3)
        XCTAssertNil(AudioProbe.format(header: Data("RIFFxxxx".utf8)))
        XCTAssertNil(AudioProbe.format(header: Data()))
    }

    // MARK: - DownloadJob carries its pin (Codable round-trip)

    func testDownloadJobPinRoundTrip() throws {
        let pin = makePin()
        let job = DownloadJob(track: makeTrack(), quality: "lossless", owner: "single:1",
                              allowsMetered: false, pin: pin)
        let data = try JSONEncoder().encode(job)
        let decoded = try JSONDecoder().decode(DownloadJob.self, from: data)
        XCTAssertEqual(decoded.pin, pin)
        let auto = DownloadJob(track: makeTrack(), quality: "lossless", owner: "single:1",
                               allowsMetered: false)
        let autoData = try JSONEncoder().encode(auto)
        let autoDecoded = try JSONDecoder().decode(DownloadJob.self, from: autoData)
        XCTAssertNil(autoDecoded.pin)
    }

    // MARK: - AudioQuality rank order

    func testAudioQualityRankOrder() {
        XCTAssertLessThan(AudioQuality.standard, .higher)
        XCTAssertLessThan(AudioQuality.higher, .exhigh)
        XCTAssertLessThan(AudioQuality.exhigh, .lossless)
        XCTAssertLessThan(AudioQuality.lossless, .hires)
        XCTAssertEqual(AudioQuality.standard.rank, 0)
        XCTAssertEqual(AudioQuality.hires.rank, 4)
    }

    // MARK: - AutoSourcePreference decision

    func testAutoPreferRequiresEnabledAndCheapNetworkAndLowTier() {
        // The happy path: auto on, connected, cheap network, official
        // standard stream, no pin, nothing downloaded.
        let ok = AutoSourcePreference.shouldAutoPrefer(
            servedQuality: .standard, playsDownloadedCopy: false, pinned: nil,
            currentUnblockSourceID: nil, autoEnabled: true,
            networkConnected: true, networkExpensive: false)
        XCTAssertTrue(ok)
    }

    func testAutoPreferRefusesEveryGuardrail() {
        func check(served: AudioQuality?, downloaded: Bool, pinned: PinnedPlaybackSource?,
                   sourceID: AudioSourceID?, enabled: Bool,
                   connected: Bool, expensive: Bool) -> Bool {
            AutoSourcePreference.shouldAutoPrefer(
                servedQuality: served, playsDownloadedCopy: downloaded, pinned: pinned,
                currentUnblockSourceID: sourceID, autoEnabled: enabled,
                networkConnected: connected, networkExpensive: expensive)
        }
        XCTAssertFalse(check(served: .standard, downloaded: false, pinned: nil, sourceID: nil,
                             enabled: false, connected: true, expensive: false))
        XCTAssertFalse(check(served: .standard, downloaded: false, pinned: nil, sourceID: nil,
                             enabled: true, connected: false, expensive: false))
        XCTAssertFalse(check(served: .standard, downloaded: false, pinned: nil, sourceID: nil,
                             enabled: true, connected: true, expensive: true))
        XCTAssertFalse(check(served: .standard, downloaded: true, pinned: nil, sourceID: nil,
                             enabled: true, connected: true, expensive: false))
        XCTAssertFalse(check(served: .standard, downloaded: false,
                             pinned: PinnedPlaybackSource(trackID: 1, pin: makePin()),
                             sourceID: nil, enabled: true, connected: true, expensive: false))
        XCTAssertFalse(check(served: .standard, downloaded: false, pinned: nil, sourceID: .custom,
                             enabled: true, connected: true, expensive: false))
        XCTAssertFalse(check(served: .hires, downloaded: false, pinned: nil, sourceID: nil,
                             enabled: true, connected: true, expensive: false))
        XCTAssertFalse(check(served: nil, downloaded: false, pinned: nil, sourceID: nil,
                             enabled: true, connected: true, expensive: false))
    }
}
