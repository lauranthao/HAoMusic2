import XCTest
@testable import HAoMusic

/// Phase 8 (login unification + library header): the login fixes are pure
/// logic — Kugou's QR status mapping, QQ's xlogin request, the QQ
/// placeholder-nickname check, and building a QQ collection credential
/// from saved cookies. No singletons are mutated (the QQ auth used here
/// is a throwaway with persistsSession: false) and no network is touched.
@MainActor
final class Phase8LoginTests: XCTestCase {
    // MARK: - Kugou qrPollState (F2: status lives in data.status)

    func testKugouPollStateMissingStatusWaits() {
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: nil), .waiting)
    }

    func testKugouPollStateZeroExpires() {
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 0), .expired)
    }

    func testKugouPollStateScannedCodes() {
        // 2 = scanned, 3 = scanned-but-pending (was wrongly read as
        // expired when the top-level status was used), 4 = scanned.
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 2), .scanned)
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 3), .scanned)
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 4), .scanned)
    }

    func testKugouPollStateUnknownCodesWait() {
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 1), .waiting)
        XCTAssertEqual(KugouMusicAPI.qrPollState(dataStatus: 5), .waiting)
    }

    // MARK: - QQ xlogin request (F2: pt_login_sig, HAo's own values only)

    func testQQXloginRequestUsesHAoValues() {
        let url = QQMusicAuth.xloginRequest().url
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(components?.host, "xui.ptlogin2.qq.com")
        XCTAssertEqual(components?.path, "/cgi-bin/xlogin")
        XCTAssertEqual(query["appid"], "716027609")
        XCTAssertEqual(query["daid"], "383")
        XCTAssertEqual(query["pt_3rd_aid"], "100497308")
        XCTAssertEqual(query["s_url"], "https://graph.qq.com/oauth2.0/login_jump")
    }

    func testQQXloginRequestHasNoCodaOnlyParams() {
        let url = QQMusicAuth.xloginRequest().url
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let names = Set((components?.queryItems ?? []).map(\.name))
        // Presentation parameters from the reference's xlogin call — HAo
        // only collects a cookie from this request, it shows nothing.
        for forbidden in ["style", "login_text", "hide_title_bar", "hide_border", "target", "theme", "verify_theme"] {
            XCTAssertFalse(names.contains(forbidden), "xlogin must not carry \(forbidden)")
        }
    }

    // MARK: - QQ placeholder nicknames (F1)

    func testPlaceholderNicknameDetection() {
        XCTAssertTrue(MusicAccountManager.isPlaceholderNickname(""))
        XCTAssertTrue(MusicAccountManager.isPlaceholderNickname("   "))
        XCTAssertTrue(MusicAccountManager.isPlaceholderNickname("QQ音乐用户"))
        XCTAssertTrue(MusicAccountManager.isPlaceholderNickname("QQ音乐用户123456"))
        XCTAssertTrue(MusicAccountManager.isPlaceholderNickname("  QQ音乐用户1  "))
        XCTAssertFalse(MusicAccountManager.isPlaceholderNickname("阿浩"))
        XCTAssertFalse(MusicAccountManager.isPlaceholderNickname("QQ音乐"))
    }

    // MARK: - QQ collection credential from saved cookies (F1)

    func testQQCredentialFromSavedCookies() {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "12345678", "musickey": "test-key"], nickname: "阿浩")
        let credential = auth.collectionCredential
        XCTAssertNotNil(credential)
        XCTAssertEqual(credential?.id, "12345678")
        XCTAssertEqual(credential?.key, "test-key")
    }

    func testQQCredentialMissingWithoutKey() {
        let auth = QQMusicAuth(persistsSession: false)
        auth.importCookies(["uin": "12345678"], nickname: "阿浩")
        XCTAssertNil(auth.collectionCredential)
    }
}
