import XCTest

@testable import HAoMusic

/// W2 phase-6 tests: `PlaybackSession` codec + `canonicalAccountID` +
/// the `PlaybackState` persistence layer (`PlaybackStateStorage`).
///
/// What this file deliberately does NOT test, and why:
/// - `PlayerService.persistState()` / `restoreState()` themselves: both are
///   private, and `PlayerService` is an AVFoundation-backed singleton
///   (`PlayerService.swift` is `#if os(macOS)`; `PlayerServiceIOS.swift` is
///   `#if os(iOS)`). It cannot be driven from a test target without a real
///   player. This file tests the exact layer `persistState()` delegates to:
///   `PlaybackSession` (encode) -> `PlaybackState` ->
///   `PlaybackStateStorage.save/flush` -> decode, plus the RecentsOnly
///   file-format contract `restoreState()` relies on (recents are a
///   top-level key, decodable even when the session half is corrupt).
///
/// Xcode-only (Bitrise): `PlaySource` / `RepeatMode` / `PlayContext` are
/// defined in the platform-guarded `PlayerService` files above, so this file
/// cannot compile under the Linux toolchain. No production code was copied
/// into a harness to work around that.
final class PlaybackSessionTests: XCTestCase {

    // MARK: - canonicalAccountID (PlaybackSession.swift)

    func testCanonicalAccountID_NilAndZeroReturnNil() {
        XCTAssertNil(PlaybackSession.canonicalAccountID(nil), "Guest (nil) has no canonical id")
        XCTAssertNil(PlaybackSession.canonicalAccountID(0), "0 is not a real account id")
    }

    func testCanonicalAccountID_PositiveUnchanged() {
        XCTAssertEqual(PlaybackSession.canonicalAccountID(1), 1)
        XCTAssertEqual(PlaybackSession.canonicalAccountID(12_345), 12_345)
        XCTAssertEqual(PlaybackSession.canonicalAccountID(Int.max), Int.max)
    }

    func testCanonicalAccountID_NegativeFoldsToPositive() {
        XCTAssertEqual(PlaybackSession.canonicalAccountID(-1), 1)
        XCTAssertEqual(PlaybackSession.canonicalAccountID(-12_345), 12_345)
    }

    func testCanonicalAccountID_IntMinMapsToIntMax() {
        // -Int.min overflows, so the minimum value folds to Int.max instead.
        XCTAssertEqual(PlaybackSession.canonicalAccountID(Int.min), Int.max)
    }

    // MARK: - Session codec round-trip

    func testSessionRoundTrip_PreservesQueueAndShuffleOrder() throws {
        let a = HAoTestSupport.track(id: 1, name: "A")
        let b = HAoTestSupport.track(id: 2, name: "B")
        let c = HAoTestSupport.track(id: 3, name: "C")
        // Listed order A/B/C, shuffled playback order C/A/B, currently on A.
        let session = HAoTestSupport.session(accountID: 123, queue: [a, b, c], orderedQueue: [c, a, b],
                                            currentIndex: 1, playNext: [c], source: .playlist(9),
                                            repeatMode: "all", shuffled: true, progress: 42.5)
        let decoded = try JSONDecoder().decode(PlaybackSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session, "Encode -> decode must be lossless")
        XCTAssertEqual(decoded.queue.map(\.id), [1, 2, 3], "Listed queue order must survive")
        XCTAssertEqual(decoded.orderedQueue.map(\.id), [3, 1, 2], "Shuffle order must survive, not be re-rolled")
        XCTAssertEqual(decoded.currentTrack.id, 1, "Current track is orderedQueue[currentIndex]")
        XCTAssertEqual(decoded.progress, 42.5, accuracy: 0.001)
        XCTAssertEqual(decoded.source, .playlist(9))
    }

    func testSessionRoundTrip_PreservesDuplicateOccurrences() throws {
        // A queue cursor identifies an occurrence: the same song twice is
        // two entries, not one deduped entry.
        let a = HAoTestSupport.track(id: 1, name: "A")
        let b = HAoTestSupport.track(id: 2, name: "B")
        let session = HAoTestSupport.session(accountID: 123, queue: [a, a, b], orderedQueue: [a, b, a],
                                            currentIndex: 2)
        let decoded = try JSONDecoder().decode(PlaybackSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session)
        XCTAssertEqual(decoded.queue.map(\.id), [1, 1, 2], "Duplicate occurrences must survive the round-trip")
        XCTAssertEqual(decoded.orderedQueue.map(\.id), [1, 2, 1])
    }

    // MARK: - Session validation

    func testSessionEncode_RejectsInvalidRepeatMode() {
        let session = HAoTestSupport.session(queue: [HAoTestSupport.track(id: 1)], repeatMode: "bogus")
        XCTAssertThrowsError(try JSONEncoder().encode(session)) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected invalidRecord for repeatMode \"bogus\", got \(error)")
                return
            }
        }
    }

    func testSessionValidate_RejectsZeroAccountID() {
        let session = HAoTestSupport.session(accountID: 0, queue: [HAoTestSupport.track(id: 1)])
        XCTAssertThrowsError(try session.validate()) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected invalidRecord for accountID 0, got \(error)")
                return
            }
        }
    }

    func testSessionValidate_AllowsGuestNilAccount() throws {
        let session = HAoTestSupport.session(accountID: nil, queue: [HAoTestSupport.track(id: 1)])
        try session.validate()
    }

    func testSessionValidate_RejectsOutOfRangeIndex() {
        let session = HAoTestSupport.session(queue: [HAoTestSupport.track(id: 1),
                                                     HAoTestSupport.track(id: 2)], currentIndex: 2)
        XCTAssertThrowsError(try session.validate()) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected invalidRecord for currentIndex 2 in a 2-track queue, got \(error)")
                return
            }
        }
    }

    func testSessionValidate_AllowsNegativeIndexForEmptyQueue() throws {
        // currentIndex == -1 means "no position yet" (e.g. FM / fresh
        // session): valid even with an empty queue.
        let session = HAoTestSupport.session(accountID: nil, queue: [], currentIndex: -1, isFM: true)
        try session.validate()
    }

    func testSessionValidate_RejectsShuffledAndAutomaticTogether() {
        let tracks = [HAoTestSupport.track(id: 1), HAoTestSupport.track(id: 2)]
        let session = HAoTestSupport.session(queue: tracks, shuffled: true, automaticOrder: true)
        XCTAssertThrowsError(try session.validate()) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected invalidRecord for shuffled && automaticOrder, got \(error)")
                return
            }
        }
    }

    func testSessionValidate_RejectsNegativeAndNaNProgress() {
        let negative = HAoTestSupport.session(queue: [HAoTestSupport.track(id: 1)], progress: -1)
        XCTAssertThrowsError(try negative.validate(), "Negative progress must be rejected")
        let nan = HAoTestSupport.session(queue: [HAoTestSupport.track(id: 1)], progress: .nan)
        XCTAssertThrowsError(try nan.validate(), "NaN progress must be rejected")
    }

    func testSessionValidate_RejectsQueueOrderedQueueMismatch() {
        // orderedQueue must be the same multiset as queue.
        let a = HAoTestSupport.track(id: 1, name: "A")
        let b = HAoTestSupport.track(id: 2, name: "B")
        let session = HAoTestSupport.session(queue: [a, b], orderedQueue: [a, a])
        XCTAssertThrowsError(try session.validate()) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected invalidRecord when orderedQueue is not the queue's multiset, got \(error)")
                return
            }
        }
    }

    // MARK: - validateAccess (account gate used by restoreState)

    func testValidateAccess_SameAccountPasses() throws {
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        try session.validateAccess(accountID: 123)
    }

    func testValidateAccess_NegativeHashMatchesPositive() throws {
        // A non-NetEase negative identifier hash folds to the same canonical
        // id as the positive NetEase user id of the same magnitude.
        let negativeSession = HAoTestSupport.session(accountID: -123, queue: [HAoTestSupport.track(id: 1)])
        try negativeSession.validateAccess(accountID: 123)
        let positiveSession = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        try positiveSession.validateAccess(accountID: -123)
    }

    func testValidateAccess_DifferentAccountThrows() {
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        XCTAssertThrowsError(try session.validateAccess(accountID: 456)) { error in
            guard case SyncError.accountMismatch = error else {
                XCTFail("Expected accountMismatch for 123 vs 456, got \(error)")
                return
            }
        }
    }

    func testValidateAccess_GuestSessionAgainstLoggedInAccountThrows() {
        let session = HAoTestSupport.session(accountID: nil, queue: [HAoTestSupport.track(id: 1)])
        XCTAssertThrowsError(try session.validateAccess(accountID: 123)) { error in
            guard case SyncError.accountMismatch = error else {
                XCTFail("Expected accountMismatch for a guest session vs account 123, got \(error)")
                return
            }
        }
    }

    func testValidateAccess_LoggedInSessionAgainstGuestThrows() {
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        XCTAssertThrowsError(try session.validateAccess(accountID: nil)) { error in
            guard case SyncError.accountMismatch = error else {
                XCTFail("Expected accountMismatch for session 123 vs guest, got \(error)")
                return
            }
        }
    }

    func testValidateAccess_GuestAgainstGuestThrows() {
        // Documents the guard as written: validateAccess requires both sides
        // to resolve to a non-nil canonical id. restoreState() only calls it
        // when a current account id exists, so this path never fires there.
        let session = HAoTestSupport.session(accountID: nil, queue: [HAoTestSupport.track(id: 1)])
        XCTAssertThrowsError(try session.validateAccess(accountID: nil)) { error in
            guard case SyncError.accountMismatch = error else {
                XCTFail("Expected accountMismatch for guest vs guest, got \(error)")
                return
            }
        }
    }

    // MARK: - PlaybackState (the file persistState() writes)

    func testPlaybackStateRoundTrip_PreservesSessionAndRecents() throws {
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1),
                                                                     HAoTestSupport.track(id: 2)])
        let recents = [PlayContext.playlist(id: 7, name: "Liked"), .recents]
        let state = PlaybackState(session: session, recentContexts: recents)
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.session, session)
        XCTAssertEqual(decoded.recentContexts, recents)
        XCTAssertNil(decoded.legacy, "A current-format state has no legacy payload")
    }

    func testPlaybackStateRoundTrip_WithNilSession() throws {
        let recents = [PlayContext.daily]
        let state = PlaybackState(session: nil, recentContexts: recents)
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: JSONEncoder().encode(state))
        XCTAssertNil(decoded.session)
        XCTAssertEqual(decoded.recentContexts, recents)
        XCTAssertNil(decoded.legacy)
    }

    func testPlaybackState_LegacyQueueDecodesWhenSessionAbsent() throws {
        // Pre-session files carry a top-level "queue" and no "session".
        let json = """
        {"queue": [{"id": 1, "name": "Legacy Song"}], "currentID": 1, "shuffle": true, "queueOrder": "shuffled"}
        """
        let state = try JSONDecoder().decode(PlaybackState.self, from: Data(json.utf8))
        XCTAssertNil(state.session, "A legacy file has no session")
        XCTAssertNil(state.recentContexts)
        let legacy = try XCTUnwrap(state.legacy, "Legacy payload must decode when session is absent")
        XCTAssertEqual(legacy.queue.map(\.id), [1])
        XCTAssertEqual(legacy.queue.first?.name, "Legacy Song")
        XCTAssertEqual(legacy.currentID, 1)
        XCTAssertTrue(legacy.shuffle)
        XCTAssertEqual(legacy.queueOrder, "shuffled")
    }

    func testRestoreContract_RecentsSurviveCorruptSession() throws {
        // restoreState() decodes RecentsOnly from the raw JSON first, so a
        // state file whose session half no longer decodes must not take the
        // recently-played list down with it (01-F17). This pins the
        // file-format side of that contract: the full decode fails, the
        // tolerant decode still returns the recents.
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        let recents = [PlayContext.playlist(id: 7, name: "Liked"), .recents]
        let state = PlaybackState(session: session, recentContexts: recents)
        let data = try JSONEncoder().encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var sessionObject = try XCTUnwrap(object["session"] as? [String: Any])
        sessionObject["repeatMode"] = "bogus"
        object["session"] = sessionObject
        let corrupt = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(PlaybackState.self, from: corrupt)) { error in
            guard case SyncError.invalidRecord = error else {
                XCTFail("Expected the corrupt session to fail with invalidRecord, got \(error)")
                return
            }
        }
        let recentsOnly = try JSONDecoder().decode(RecentsOnly.self, from: corrupt)
        XCTAssertEqual(recentsOnly.recentContexts, recents,
                       "Recents must still decode from a file whose session is corrupt")
    }

    // MARK: - PlaybackStateStorage (the writer persistState() delegates to)

    func testPlaybackStateStorage_SaveFlushReadBack() throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let url = dir.appendingPathComponent("player-state.json")
        let session = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        PlaybackStateStorage.save(PlaybackState(session: session, recentContexts: [.recents]), to: url)
        PlaybackStateStorage.flush()
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.session, session)
        XCTAssertEqual(decoded.recentContexts, [.recents])
    }

    func testPlaybackStateStorage_NewestWriteWinsPerFile() throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let url = dir.appendingPathComponent("player-state.json")
        let older = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 1)])
        let newer = HAoTestSupport.session(accountID: 123, queue: [HAoTestSupport.track(id: 2),
                                                                    HAoTestSupport.track(id: 3)])
        PlaybackStateStorage.save(PlaybackState(session: older, recentContexts: []), to: url)
        PlaybackStateStorage.save(PlaybackState(session: newer, recentContexts: []), to: url)
        PlaybackStateStorage.flush()
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.session, newer, "Coalesced writes must keep the newest snapshot per file")
    }

    func testPlaybackStateStorage_TwoFilesDoNotCross() throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let urlA = dir.appendingPathComponent("a.json")
        let urlB = dir.appendingPathComponent("b.json")
        let sessionA = HAoTestSupport.session(accountID: 111, queue: [HAoTestSupport.track(id: 1)])
        let sessionB = HAoTestSupport.session(accountID: 222, queue: [HAoTestSupport.track(id: 2)])
        PlaybackStateStorage.save(PlaybackState(session: sessionA, recentContexts: []), to: urlA)
        PlaybackStateStorage.save(PlaybackState(session: sessionB, recentContexts: []), to: urlB)
        PlaybackStateStorage.flush()
        let decodedA = try JSONDecoder().decode(PlaybackState.self, from: Data(contentsOf: urlA))
        let decodedB = try JSONDecoder().decode(PlaybackState.self, from: Data(contentsOf: urlB))
        XCTAssertEqual(decodedA.session, sessionA)
        XCTAssertEqual(decodedB.session, sessionB)
    }
}

/// Mirrors the private struct inside `PlayerService.restoreState()`
/// (`PlayerService.swift:4352`, same shape in `PlayerServiceIOS.swift:2382`).
/// It is defined here only because the production one is function-private;
/// the test pins the file format it reads, not a copy of its logic.
private struct RecentsOnly: Decodable {
    var recentContexts: [PlayContext]?
}
