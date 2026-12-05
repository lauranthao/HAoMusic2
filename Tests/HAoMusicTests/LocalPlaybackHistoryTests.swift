import Foundation
import XCTest

@testable import HAoMusic

/// Tests for the Phase 1 (Coda 0.1.5 N8) local recent-plays store:
/// recording, (provider, id) dedup, the 500 cap, persistence across
/// "relaunch", tolerant load of a missing / corrupt / unreadable file,
/// and the 0.25s audible threshold of the recorder. No audio, no
/// accounts, no network.
@MainActor
final class LocalPlaybackHistoryTests: XCTestCase {
    /// A fresh temp file per test, removed afterwards. A helper instead
    /// of setUp/tearDown: overriding those from a @MainActor class is
    /// a needless isolation question.
    private func fileURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalPlaybackHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("playback-history.json")
    }

    /// A NetEase track: no platform song, so it reads as netease.
    private func neteaseTrack(id: Int) throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(#"{"id":\#(id),"name":"song \#(id)","dt":180000}"#.utf8))
    }

    /// A platform track with an explicit id, so two platforms can
    /// share a numeric id on purpose.
    private func platformTrack(id: Int, source: String, handleKey: String, handle: String) throws -> Track {
        let song = try JSONDecoder().decode(ProviderSong.self, from: Data(
            #"{"id":\#(id),"name":"\#(source) song \#(id)","source":"\#(source)","\#(handleKey)":"\#(handle)"}"#.utf8))
        return Track(id: id, song: song, artists: [], album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    func testRecordAppearsAtHead() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let track = try neteaseTrack(id: 1)
        store.record(track)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.song.id, 1)
        XCTAssertEqual(store.records.first?.provider, "netease")
        XCTAssertNotNil(store.records.first?.playedAt)
    }

    /// The §10.6 fix: a QQ song and a KuGou song may share a numeric
    /// id, and a bare-id dedup would evict one of them. Both survive.
    func testSameNumericIDOnDifferentProvidersBothSurvive() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        store.record(try platformTrack(id: 5, source: "qq", handleKey: "qqMid", handle: "003abc"))
        store.record(try platformTrack(id: 5, source: "kugou", handleKey: "kugouHash", handle: "abc123"))
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(Set(store.records.map(\.provider)), ["qq", "kugou"])
        XCTAssertEqual(Set(store.records.map(\.song.id)), [5])
    }

    func testRepeatPlayMovesToHeadWithoutDuplicating() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let first = try neteaseTrack(id: 1)
        let second = try neteaseTrack(id: 2)
        store.record(first)
        store.record(second)
        store.record(first)
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(store.records.map(\.song.id), [1, 2])
    }

    /// Plays from every platform survive a relaunch, in order, with
    /// their provider and play time intact.
    func testPersistsAcrossRelaunch() throws {
        let url = fileURL()
        let store = LocalPlaybackHistory(fileURL: url)
        store.record(try neteaseTrack(id: 1))
        store.record(try platformTrack(id: 5, source: "qq", handleKey: "qqMid", handle: "003abc"))
        store.record(try platformTrack(id: 7, source: "kugou", handleKey: "kugouHash", handle: "abc123"))
        let playedAt = store.records.map(\.playedAt)

        let reloaded = LocalPlaybackHistory(fileURL: url)
        XCTAssertEqual(reloaded.records.map(\.song.id), [7, 5, 1])
        XCTAssertEqual(reloaded.records.map(\.provider), ["kugou", "qq", "netease"])
        XCTAssertEqual(reloaded.records.map(\.playedAt), playedAt)
    }

    /// The store loads synchronously in init (like PlayCountStore),
    /// so there is no window where a record could arrive before the
    /// load: recording right after init just works.
    func testRecordImmediatelyAfterInit() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        store.record(try neteaseTrack(id: 9))
        XCTAssertEqual(store.records.count, 1)
    }

    func testCapAt500() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        for id in 1...501 {
            store.record(try neteaseTrack(id: id))
        }
        XCTAssertEqual(store.records.count, 500)
        XCTAssertEqual(store.records.first?.song.id, 501)
        XCTAssertFalse(store.records.contains { $0.song.id == 1 })
    }

    func testClearEmptiesHistory() throws {
        let url = fileURL()
        let store = LocalPlaybackHistory(fileURL: url)
        store.record(try neteaseTrack(id: 1))
        store.record(try neteaseTrack(id: 2))
        store.clear()
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(LocalPlaybackHistory(fileURL: url).records.isEmpty)
    }

    func testCorruptFileLoadsAsEmpty() throws {
        let url = fileURL()
        try "not json".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(LocalPlaybackHistory(fileURL: url).records.isEmpty)
    }

    /// An unreadable file (a directory in its place) loads as empty
    /// and is not replaced; recording still works in memory.
    func testUnreadableFileIsNotReplaced() throws {
        let url = fileURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let store = LocalPlaybackHistory(fileURL: url)
        XCTAssertTrue(store.records.isEmpty)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        store.record(try neteaseTrack(id: 1))
        XCTAssertEqual(store.records.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    // MARK: - Recorder

    /// A controllable clock: the recorder measures wall-clock time
    /// between samples, so tests advance it by hand instead of waiting.
    /// A box (not an inout) so the escaping clock closure can read it.
    private final class ClockBox {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func makeRecorder(store: LocalPlaybackHistory) -> (LocalHistoryRecorder, ClockBox) {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_000_000))
        return (LocalHistoryRecorder(history: store, now: { clock.now }), clock)
    }

    func testRecorderRecordsAfterAudibleThreshold() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let (recorder, clock) = makeRecorder(store: store)
        let track = try neteaseTrack(id: 1)
        recorder.begin(track)
        recorder.sample(position: 0.0, advancing: true)
        clock.now += 0.2
        recorder.sample(position: 0.2, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
        clock.now += 0.2
        recorder.sample(position: 0.4, advancing: true)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.song.id, 1)
        // Already recorded: further ticks do not duplicate it.
        clock.now += 0.2
        recorder.sample(position: 0.6, advancing: true)
        XCTAssertEqual(store.records.count, 1)
    }

    func testRecorderIgnoresPausedTime() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let (recorder, clock) = makeRecorder(store: store)
        recorder.begin(try neteaseTrack(id: 2))
        recorder.sample(position: 0.0, advancing: true)
        clock.now += 0.5
        recorder.sample(position: 0.0, advancing: false)
        clock.now += 0.5
        recorder.sample(position: 0.0, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
        clock.now += 0.2
        recorder.sample(position: 0.2, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
        clock.now += 0.2
        recorder.sample(position: 0.4, advancing: true)
        XCTAssertEqual(store.records.count, 1)
    }

    func testRecorderIgnoresSeekJump() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let (recorder, clock) = makeRecorder(store: store)
        recorder.begin(try neteaseTrack(id: 3))
        recorder.sample(position: 0.0, advancing: true)
        clock.now += 0.2
        recorder.sample(position: 30.0, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
        clock.now += 0.2
        recorder.sample(position: 30.2, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
        clock.now += 0.2
        recorder.sample(position: 30.4, advancing: true)
        XCTAssertEqual(store.records.count, 1)
    }

    func testRecorderFinishDropsPartialTime() throws {
        let store = LocalPlaybackHistory(fileURL: fileURL())
        let (recorder, clock) = makeRecorder(store: store)
        recorder.begin(try neteaseTrack(id: 4))
        recorder.sample(position: 0.0, advancing: true)
        clock.now += 0.2
        recorder.sample(position: 0.2, advancing: true)
        recorder.finish()
        clock.now += 0.2
        recorder.sample(position: 0.4, advancing: true)
        XCTAssertTrue(store.records.isEmpty)
    }
}
