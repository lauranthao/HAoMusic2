import XCTest

@testable import HAoMusic

/// W2 phase-6 tests: account-switch regressions.
///
/// What this file deliberately does NOT test, and why:
/// - `PlayerService.resetForMusicAccountChange()` itself: it drives a live
///   player singleton plus `AccountStore`, `NowPlayingManager` and reporting
///   side effects, so it cannot be unit-tested. This file tests the
///   mechanisms that reset relies on: the `validateAccess` gate (an old
///   queue must not resume under a new account), the cache scope gate
///   (a write started under the old account must not land after the
///   switch, 03-F01), per-account resume blobs, and the QQ collection
///   credential precondition (no credential -> the collection path must
///   short-circuit before any network call, F-13).
/// - No real QQ login is attempted anywhere here: the credential tests use
///   `QQMusicAuth.importCookies` (the same seam the app's web-login import
///   uses) on throwaway `QQMusicAuth(persistsSession: false)` instances.
///
/// Xcode-only (Bitrise): the covered types live in files importing
/// CryptoKit / Combine / Security, none of which the Linux toolchain
/// ships. No production code was copied into a harness.
final class AccountSwitchTests: XCTestCase {

    // MARK: - Queue must not cross accounts

    func testCanonicalAccountID_SameUserAcrossProvidersFoldsToOneIdentity() {
        XCTAssertEqual(PlaybackSession.canonicalAccountID(12_345),
                       PlaybackSession.canonicalAccountID(-12_345),
                       "A positive NetEase id and the negative hash of the same magnitude are one identity")
        XCTAssertEqual(PlaybackSession.canonicalAccountID(-12_345), 12_345)
    }

    func testValidateAccess_SessionDoesNotLeakAcrossAccounts() throws {
        let session = HAoTestSupport.session(accountID: 111, queue: [HAoTestSupport.track(id: 1),
                                                                     HAoTestSupport.track(id: 2)])
        try session.validateAccess(accountID: 111)
        XCTAssertThrowsError(try session.validateAccess(accountID: 222)) { error in
            guard case SyncError.accountMismatch = error else {
                XCTFail("Expected accountMismatch for 111 vs 222, got \(error)")
                return
            }
        }
    }

    func testPlaybackState_PerAccountFilesDoNotCross() throws {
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
        XCTAssertEqual(try XCTUnwrap(decodedA.session), sessionA)
        XCTAssertEqual(try XCTUnwrap(decodedB.session), sessionB)
        XCTAssertThrowsError(try XCTUnwrap(decodedA.session).validateAccess(accountID: 222),
                             "A's saved queue must not validate under B's account")
    }

    // MARK: - Cache must not cross accounts

    func testAudioCache_SwitchingAccountsHidesOldCache() async throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let cache = AudioCache(cacheDirectory: dir)
        let bytes = Data("account-a-audio".utf8)
        let session = try await cache.beginWrite(
            trackID: 901, requestedQuality: "flac", servedQuality: "flac", source: .origin,
            fileExtension: "flac", maximumSizeMB: 500,
            accountScope: "netease:111", provider: "netease")
        try bytes.write(to: session.partialFileURL)
        let committed = try await cache.commitAndRetain(session, byteCount: Int64(bytes.count),
                                                        contentType: "audio/flac")
        guard case .retained = committed else {
            XCTFail("Test setup: commit must retain, got \(committed)")
            throw TestFailure.unexpectedCommitResult
        }
        // Switch to account B. An unscoped lookup now follows the new
        // account (the realistic player path) and must miss.
        cache.setCurrentScope(accountScope: "netease:222", provider: "netease")
        let entry = try await cache.entry(for: 901, requestedQuality: "flac", allowsUnblock: true)
        XCTAssertNil(entry,
                     "B must not see A's cached audio through the current-scope lookup")
        let entry2 = try await cache.entry(for: 901, requestedQuality: "flac", allowsUnblock: true, accountScope: "netease:222", provider: "netease")
        XCTAssertNil(entry2)
        // A's copy is still there under its own scope — scoped, not deleted.
        let entry3 = try await cache.entry(for: 901, requestedQuality: "flac", allowsUnblock: true, accountScope: "netease:111", provider: "netease")
        XCTAssertNotNil(entry3)
        let trackIDs = try await cache.cachedTrackIDs(allowsUnblock: true, accountScope: "netease:222", provider: "netease")
        XCTAssertEqual(trackIDs,
                       Set<Int>())
        let trackIDs2 = try await cache.cachedTrackIDs(allowsUnblock: true, accountScope: "netease:111", provider: "netease")
        XCTAssertEqual(trackIDs2,
                       Set([901]))
    }

    func testAudioCache_CommitAfterAccountSwitchIsDiscarded() async throws {
        // 03-F01: a write that started under another account must not land
        // in the new account's cache.
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let cache = AudioCache(cacheDirectory: dir)
        cache.setCurrentScope(accountScope: "netease:111", provider: "netease")
        let session = try await cache.beginWrite(
            trackID: 902, requestedQuality: "flac", servedQuality: "flac", source: .origin,
            fileExtension: "flac", maximumSizeMB: 500)
        XCTAssertEqual(session.accountScope, "netease:111",
                       "beginWrite stamps the scope that was current when the write started")
        XCTAssertEqual(session.provider, "netease")
        try Data("stale".utf8).write(to: session.partialFileURL)
        cache.setCurrentScope(accountScope: "netease:222", provider: "netease")
        let result = try await cache.commitAndRetain(session, byteCount: 5, contentType: "audio/flac")
        guard case .deferredDiscard = result else {
            XCTFail("Expected deferredDiscard after an account switch, got \(result)")
            throw TestFailure.unexpectedCommitResult
        }
        let entry = try await cache.entry(for: 902, requestedQuality: "flac", allowsUnblock: true, accountScope: "netease:111", provider: "netease")
        XCTAssertNil(entry,
                     "The discarded write must not be readable under the old account either")
        let entry2 = try await cache.entry(for: 902, requestedQuality: "flac", allowsUnblock: true, accountScope: "netease:222", provider: "netease")
        XCTAssertNil(entry2)
        let jsons = try FileManager.default.contentsOfDirectory(at: cache.directory,
                                                                includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertTrue(jsons.isEmpty, "No metadata may be written for a discarded write")
    }

    // MARK: - Download resume blobs are keyed by job id

    func testDownloadResume_JobsDoNotShareResumeData() async throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let store = DownloadCatalogStore(directory: dir)
        // Two jobs for the same track: resume blobs still belong to the
        // job, not the track — downloads are device-scoped now, so there
        // is no per-account job to compare against.
        let jobA = HAoTestSupport.downloadJob(trackID: 55)
        let jobB = HAoTestSupport.downloadJob(trackID: 55)
        XCTAssertNotEqual(jobA.id, jobB.id, "Test setup: jobs for one track have distinct ids")
        try await store.saveResumeData(Data("blob-a".utf8), jobID: jobA.id)
        let resumedA = await store.resumeData(jobID: jobA.id)
        XCTAssertEqual(resumedA, Data("blob-a".utf8))
        let resumedB = await store.resumeData(jobID: jobB.id)
        XCTAssertNil(resumedB,
                     "B must not read A's resume data for the same track")
        try await store.saveResumeData(Data("blob-b".utf8), jobID: jobB.id)
        let resumedA2 = await store.resumeData(jobID: jobA.id)
        XCTAssertEqual(resumedA2, Data("blob-a".utf8))
        let resumedB2 = await store.resumeData(jobID: jobB.id)
        XCTAssertEqual(resumedB2, Data("blob-b".utf8))
    }

    // MARK: - QQ collection credential short-circuit (F-13)

    func testQQCollectionCredential_FreshAuthHasNone() {
        let auth = QQMusicAuth(persistsSession: false)
        XCTAssertFalse(auth.isLoggedIn, "A fresh auth must start logged out")
        XCTAssertNil(auth.collectionCredential,
                     "With no cookies there is no collection credential — collectionCredential() must short-circuit with '请先登录 QQ 音乐'")
    }

    func testQQCollectionCredential_UinOnlyCookiesGiveNoCredential() {
        // Logged in (a uin was imported) but no key cookie: this is the
        // exact state where collectionCredential() throws
        // '缺少 QQ 音乐收藏凭证，请重新登录 QQ 音乐' (QQMusicAPI.swift:2619).
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "12345"], nickname: nil)
        XCTAssertTrue(auth.isLoggedIn, "Importing a uin signs the auth in")
        XCTAssertNil(auth.collectionCredential, "A uin without a key cookie yields no collection credential")
    }

    func testQQCollectionCredential_FullCookiesGiveCredential() throws {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "0012345", "musickey": "KEY-1"], nickname: "Tester")
        XCTAssertTrue(auth.isLoggedIn)
        XCTAssertEqual(auth.nickname, "Tester")
        let credential = try XCTUnwrap(auth.collectionCredential, "Full cookies must yield a credential")
        XCTAssertEqual(credential.id, "12345", "Leading zeros are stripped from the uin")
        XCTAssertEqual(credential.key, "KEY-1")
        XCTAssertEqual(credential.loginType, 2, "No login-type cookie and no WeChat login means QQ login (2)")
        XCTAssertEqual(credential.encryptedID, "", "No encryptUin cookie means an empty encrypted id")
    }

    func testQQCollectionCredential_LogoutClearsCredential() {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "12345", "musickey": "KEY-1"], nickname: nil)
        XCTAssertNotNil(auth.collectionCredential)
        auth.logout()
        XCTAssertFalse(auth.isLoggedIn)
        XCTAssertNil(auth.collectionCredential, "Logout must drop the collection credential")
    }

    func testQQCollectionCredential_OverlongUinGivesNoCredential() {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "12345678901234567890", "musickey": "KEY-1"], nickname: nil)
        XCTAssertNil(auth.collectionCredential, "A uin over 19 digits is not a usable account id")
    }

    func testQQCollectionCredential_ZeroUinGivesNoCredential() {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "0", "musickey": "KEY-1"], nickname: nil)
        XCTAssertNil(auth.collectionCredential, "uin 0 is not a usable account id")
    }

    func testQQLoginValidationMessage_Cases() {
        XCTAssertNotNil(QQMusicAuth.loginValidationMessage([:]),
                        "No cookies at all must report a missing account id")
        XCTAssertNotNil(QQMusicAuth.loginValidationMessage(["uin": "12345"]),
                        "A uin without any credential key must report a missing credential")
        XCTAssertNil(QQMusicAuth.loginValidationMessage(["uin": "12345", "musickey": "KEY-1"]),
                     "A uin plus a key cookie is a complete login")
    }

    func testQQParseCookieHeader() {
        let dict = QQMusicAuth.parseCookieHeader("uin=12345; musickey=KEY-1; empty=; spaced = value ")
        XCTAssertEqual(dict["uin"], "12345")
        XCTAssertEqual(dict["musickey"], "KEY-1")
        XCTAssertNil(dict["empty"], "An empty value is dropped")
        XCTAssertEqual(dict["spaced"], "value", "Surrounding whitespace is trimmed")
    }

    func testQQCollectionCredentialMatchesLogin() {
        let base = QQMusicCollectionCredential(id: "12345", key: "KEY", loginType: 2, encryptedID: "enc-1")
        XCTAssertTrue(base.matchesLogin(QQMusicCollectionCredential(id: "12345", key: "KEY",
                                                                    loginType: 2, encryptedID: "enc-2")),
                      "encryptedID is not part of the login identity")
        XCTAssertFalse(base.matchesLogin(QQMusicCollectionCredential(id: "12345", key: "OTHER",
                                                                    loginType: 2, encryptedID: "enc-1")),
                       "A rotated key must not match the old credential")
        XCTAssertFalse(base.matchesLogin(QQMusicCollectionCredential(id: "99999", key: "KEY",
                                                                    loginType: 2, encryptedID: "enc-1")))
        XCTAssertFalse(base.matchesLogin(QQMusicCollectionCredential(id: "12345", key: "KEY",
                                                                    loginType: 1, encryptedID: "enc-1")),
                       "A different login type must not match")
    }
}
