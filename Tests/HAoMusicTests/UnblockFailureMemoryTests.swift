import XCTest

#if canImport(HAoMusic)
@testable import HAoMusic
#endif

/// Tests for `UnblockFailureMemory` and `UnblockMiss` (`UnblockService.swift`).
///
/// Persistence backend, verified by reading the file: in-memory only — a
/// dictionary on the `UnblockFailureMemory` actor. No UserDefaults, no file,
/// no Keychain. The memory therefore lives and dies with the process, and
/// every test starts from `removeAll()` in setUp.
///
/// Coverage note — "超时永不记" (a timeout is never remembered):
/// the rule is enforced in `UnblockService.attempt` (private), which only
/// calls `remember` for errors that cast to `UnblockMiss`; a timeout throws
/// `UnblockService.TimeoutError` instead. There is no seam to drive
/// `attempt` from a unit test (it needs a live provider), so the two halves
/// that make the rule true are pinned directly here:
/// `withTimeout` throws `TimeoutError` on deadline, and `TimeoutError`
/// never casts to `UnblockMiss`.
final class UnblockFailureMemoryTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        await UnblockFailureMemory.shared.removeAll()
    }

    override func tearDown() async throws {
        await UnblockFailureMemory.shared.removeAll()
        try await super.tearDown()
    }

    // MARK: - hard errors are remembered

    func testRememberNoMatchReasonIsReturned() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertEqual(reason1,
            UnblockMiss.noMatch.errorDescription,
            "a remembered no-match must return its reason"
        )
    }

    func testNoStreamReasonIsTheGivenReason() async {
        await UnblockFailureMemory.shared.remember(.noStream("服务器说没有完整音频"), source: .custom, trackID: 1)
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertEqual(reason1,
            "服务器说没有完整音频",
            "a remembered no-stream must return the reason it was given"
        )
    }

    func testReasonReturnsNilForUnrememberedTrack() async {
        let reason999 = await UnblockFailureMemory.shared.reason(.custom, trackID: 999)
        XCTAssertNil(reason999,
            "a track that was never remembered must have no reason"
        )
    }

    func testSameSourceDifferentTracksDoNotInterfere() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        let reason2 = await UnblockFailureMemory.shared.reason(.custom, trackID: 2)
        XCTAssertNil(reason2,
            "remembering a miss for one song must not mark a different song from the same source"
        )
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertEqual(reason1,
            UnblockMiss.noMatch.errorDescription,
            "the remembered song must still report its reason"
        )
    }

    func testRememberOverwritesPreviousReason() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        await UnblockFailureMemory.shared.remember(.noStream("后来又说没有流"), source: .custom, trackID: 1)
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertEqual(reason1,
            "后来又说没有流",
            "remembering a second miss for the same song must replace the first reason"
        )
    }

    // MARK: - manual play clears the memory

    func testRemoveSourceTrackIDClearsOnlyThatSong() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 2)
        // A manual tap on the song must re-ask instead of trusting the memory.
        await UnblockFailureMemory.shared.remove(source: .custom, trackID: 1)
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertNil(reason1,
            "removing one song must clear its remembered miss"
        )
        let reason2 = await UnblockFailureMemory.shared.reason(.custom, trackID: 2)
        XCTAssertEqual(reason2,
            UnblockMiss.noMatch.errorDescription,
            "removing one song must leave other songs' misses alone"
        )
    }

    func testRemoveAllClearsEverything() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        await UnblockFailureMemory.shared.remember(.noStream("无流"), source: .custom, trackID: 2)
        await UnblockFailureMemory.shared.removeAll()
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertNil(reason1,
            "removeAll must clear the first song's miss"
        )
        let reason2 = await UnblockFailureMemory.shared.reason(.custom, trackID: 2)
        XCTAssertNil(reason2,
            "removeAll must clear the second song's miss"
        )
    }

    func testRemoveSourceClearsAllTracksForThatSource() async {
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 1)
        await UnblockFailureMemory.shared.remember(.noMatch, source: .custom, trackID: 2)
        await UnblockFailureMemory.shared.remove(source: .custom)
        let reason1 = await UnblockFailureMemory.shared.reason(.custom, trackID: 1)
        XCTAssertNil(reason1,
            "removing a source must clear its first song's miss"
        )
        let reason2 = await UnblockFailureMemory.shared.reason(.custom, trackID: 2)
        XCTAssertNil(reason2,
            "removing a source must clear its second song's miss"
        )
    }

    // MARK: - UnblockMiss values

    func testUnblockMissLifetimes() {
        XCTAssertEqual(
            UnblockMiss.noMatch.lifetime, 10 * 60,
            "a no-match is remembered for 10 minutes"
        )
        XCTAssertEqual(
            UnblockMiss.noStream("x").lifetime, 60,
            "a no-stream is remembered for only 60 seconds — whether a stream is served can change at any moment"
        )
    }

    func testUnblockMissDescriptions() {
        XCTAssertNotNil(
            UnblockMiss.noMatch.errorDescription,
            "no-match must carry a human-readable reason"
        )
        XCTAssertFalse(
            UnblockMiss.noMatch.errorDescription?.isEmpty ?? true,
            "no-match reason must not be empty"
        )
        XCTAssertEqual(
            UnblockMiss.noStream("只给了试听片段").errorDescription,
            "只给了试听片段",
            "no-stream must report the reason it was given"
        )
    }

    // MARK: - timeouts are never remembered

    func testTimeoutErrorIsNotAnUnblockMiss() async {
        // `UnblockService.attempt` only remembers errors that cast to
        // `UnblockMiss`. This pins both halves: `withTimeout` throws
        // `TimeoutError` on deadline, and that error is not an `UnblockMiss`,
        // so it can never enter the memory.
        do {
            try await UnblockService.withTimeout(0.05) {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            }
            XCTFail("withTimeout must throw TimeoutError once the deadline passes")
        } catch {
            XCTAssertTrue(
                error is UnblockService.TimeoutError,
                "expected TimeoutError, got \(error)"
            )
            XCTAssertNil(
                error as? UnblockMiss,
                "a timeout error must never cast to UnblockMiss, or `attempt` would remember it"
            )
        }
    }

    func testWithTimeoutReturnsValueWhenWorkFinishesInTime() async throws {
        let value = try await UnblockService.withTimeout(5) { 42 }
        XCTAssertEqual(value, 42, "withTimeout must pass through the work's value when it finishes before the deadline")
    }
}
