import XCTest

@testable import HAoMusic

/// Phase 2 tests: device-scoped downloads (N13 + I1).
///
/// - `DownloadStatus` decodes an unknown raw value (e.g. the retired
///   `.waitingAccount`) as `.queued` instead of failing the whole catalog,
///   and an old catalog carrying an `accountScope` key still decodes.
/// - `DownloadManager.message(for:)` surfaces the underlying code
///   (`URL -1005`, `HTTP 403`, `invalidAudio`) and reports non-audio
///   content as 「音源拒绝了下载请求」.
/// - `DownloadQuality.preferredDownloadQuality` follows the playback tier
///   (capped at Hi-Res) or the fixed choice, without ever offering Master.
/// - `OfflineStore.adoptScope` / `OfflineMetadataStore.adoptScopes` move
///   account-scoped audio and metadata into the device scope, merging
///   same-song duplicates.
///
/// Xcode-only (Bitrise): `DownloadModels` needs `OfflineAudioDescriptor`
/// (`OfflineAudio.swift` imports CryptoKit + UniformTypeIdentifiers) and
/// `String(localized:)` does not compile on the Linux toolchain.
/// No production code was copied into a harness.
@MainActor
final class DownloadPhase2Tests: XCTestCase {

    // MARK: - Tolerant status decoding

    func testDownloadStatus_UnknownRawValueDecodesAsQueued() throws {
        let decoded = try JSONDecoder().decode(DownloadStatus.self, from: Data("\"waitingAccount\"".utf8))
        XCTAssertEqual(decoded, .queued, "The retired waitingAccount status must re-queue, not fail the catalog")
        let unknown = try JSONDecoder().decode(DownloadStatus.self, from: Data("\"someFutureStatus\"".utf8))
        XCTAssertEqual(unknown, .queued)
        let known = try JSONDecoder().decode(DownloadStatus.self, from: Data("\"failed\"".utf8))
        XCTAssertEqual(known, .failed)
    }

    func testOldCatalog_WithAccountScopeAndWaitingAccount_Decodes() throws {
        var catalog = DownloadCatalog()
        catalog.jobs = [HAoTestSupport.downloadJob(trackID: 55)]
        let encoded = try JSONEncoder().encode(catalog)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              var jobs = object["jobs"] as? [[String: Any]] else {
            XCTFail("Test setup: catalog must encode to a JSON object with jobs")
            return
        }
        jobs[0]["accountScope"] = "netease:111"
        jobs[0]["status"] = "waitingAccount"
        object["jobs"] = jobs
        let oldData = try JSONSerialization.data(withJSONObject: object)
        let loaded = try JSONDecoder().decode(DownloadCatalog.self, from: oldData)
        XCTAssertEqual(loaded.jobs.count, 1)
        XCTAssertEqual(loaded.jobs.first?.track.id, 55)
        XCTAssertEqual(loaded.jobs.first?.status, .queued,
                       "An old waitingAccount job decodes as queued; its accountScope key is ignored")
    }

    // MARK: - Failure taxonomy (I1)

    func testMessage_InvalidAudioCarriesItsCode() {
        let message = DownloadManager.message(for: OfflineAudioError.invalidAudio)
        XCTAssertTrue(message.contains("音频校验失败"), message)
        XCTAssertTrue(message.contains("invalidAudio"), message)
    }

    func testMessage_UnavailableHasNoCodeSuffix() {
        XCTAssertEqual(DownloadManager.message(for: OfflineAudioError.unavailable),
                       "此歌曲或所选音质暂不可下载")
    }

    func testMessage_URLFailureCarriesItsCode() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        let message = DownloadManager.message(for: error)
        XCTAssertTrue(message.contains("URL -1005"), message)
    }

    func testMessage_RejectedResponseNamesTheRefusal() {
        let message = DownloadManager.message(for: RejectedResponse(statusCode: 403, mimeType: "text/html"))
        XCTAssertTrue(message.contains("音源拒绝了下载请求"), message)
        XCTAssertTrue(message.contains("HTTP 403"), message)
    }

    func testMessage_NonAudioContentIsARejectionNotAChecksumFailure() {
        let message = DownloadManager.message(for: RejectedResponse(statusCode: 200, mimeType: "text/html"))
        XCTAssertTrue(message.contains("音源拒绝了下载请求"), message)
        XCTAssertTrue(message.contains("返回的不是音频"), message)
        XCTAssertFalse(message.contains("校验失败"), message)
    }

    func testMessage_BackgroundSessionUnavailableAsksForForeground() {
        let error = NSError(domain: NSURLErrorDomain,
                            code: NSURLErrorBackgroundSessionInUseByAnotherProcess)
        let message = DownloadManager.message(for: error)
        XCTAssertTrue(message.contains("请保持应用在前台"), message)
        XCTAssertTrue(message.contains("URL -996"), message)
    }

    // MARK: - Download quality setting (N13)

    func testDownloadQuality_FixedChoicesExcludeFollowPlayback() {
        XCTAssertEqual(DownloadQuality.fixedChoices, [.standard, .higher, .lossless, .hires])
        XCTAssertNil(DownloadQuality.followPlayback.fixedQuality)
        XCTAssertEqual(DownloadQuality.hires.fixedQuality, .hires)
    }

    func testPreferredDownloadQuality_FollowsPlaybackOrFixedChoice() {
        let settings = SettingsManager.shared
        let oldPlayback = settings.audioQuality
        let oldDownload = settings.downloadQuality
        defer {
            settings.audioQuality = oldPlayback
            settings.downloadQuality = oldDownload
        }
        settings.downloadQuality = .followPlayback
        settings.audioQuality = .exhigh
        XCTAssertEqual(settings.preferredDownloadQuality, .exhigh)
        settings.audioQuality = .lossless
        XCTAssertEqual(settings.preferredDownloadQuality, .lossless)
        settings.downloadQuality = .hires
        XCTAssertEqual(settings.preferredDownloadQuality, .hires,
                       "A fixed choice wins over the playback tier")
        settings.downloadQuality = .standard
        XCTAssertEqual(settings.preferredDownloadQuality, .standard)
    }

    // MARK: - Background-session fallback codes

    func testBackgroundSessionUnavailableCodes_CoverSideloadFailures() {
        XCTAssertTrue(DownloadSessionDelegate.backgroundSessionUnavailableCodes
            .contains(NSURLErrorBackgroundSessionInUseByAnotherProcess), "-996")
        XCTAssertTrue(DownloadSessionDelegate.backgroundSessionUnavailableCodes
            .contains(NSURLErrorCannotCreateFile), "-3000")
        XCTAssertTrue(DownloadSessionDelegate.backgroundSessionUnavailableCodes
            .contains(NSURLErrorBackgroundSessionRequiresSharedContainer))
        XCTAssertTrue(DownloadSessionDelegate.backgroundSessionUnavailableCodes
            .contains(NSURLErrorCannotMoveFile))
    }

    // MARK: - One-time migration

    func testAdoptScope_RekeysRecordAndMovesFile() async throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let oldScope = "netease:111"
        let identity = OfflineAudioIdentity(accountScope: oldScope, trackID: 55, source: "test",
                                            quality: "flac", format: .flac,
                                            contentMD5: String(repeating: "a", count: 32))
        let record = OfflineAudioRecord(
            descriptor: OfflineAudioDescriptor(identity: identity, byteCount: 4, duration: 180),
            state: .complete, retainedBy: ["download:test"])
        let oldAudioURL = dir.appendingPathComponent(identity.scopeDirectory)
            .appendingPathComponent("audio/\(record.id).flac")
        try FileManager.default.createDirectory(at: oldAudioURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("test".utf8).write(to: oldAudioURL)
        do {
            let db = try OfflineAudioDatabase(url: dir.appendingPathComponent("index.sqlite"))
            try db.save(record)
        }
        let store = OfflineStore(directory: dir)
        let moved = try await store.adoptScope(DownloadManager.scope)
        let newIdentity = OfflineAudioIdentity(accountScope: DownloadManager.scope, trackID: 55, source: "test",
                                               quality: "flac", format: .flac,
                                               contentMD5: String(repeating: "a", count: 32))
        XCTAssertEqual(moved[record.id], newIdentity.id)
        let adopted = try await store.record(id: newIdentity.id)
        XCTAssertNotNil(adopted, "The re-keyed row must exist under the device scope")
        XCTAssertEqual(adopted?.descriptor.identity.accountScope, DownloadManager.scope)
        XCTAssertEqual(adopted?.retainedBy, ["download:test"])
        let oldRow = try await store.record(id: record.id)
        XCTAssertNil(oldRow, "The old-scope row must be gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldAudioURL.path),
                       "The old-scope file must be gone")
        let newAudioURL = dir.appendingPathComponent(newIdentity.scopeDirectory)
            .appendingPathComponent("audio/\(newIdentity.id).flac")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newAudioURL.path),
                      "The audio file must have moved to its device-scope path")
        let movedAgain = try await store.adoptScope(DownloadManager.scope)
        XCTAssertTrue(movedAgain.isEmpty, "A second migration must find nothing to move")
    }

    func testAdoptScopes_MergesMetadataFolders() async throws {
        let dir = HAoTestSupport.tempDirectory()
        defer { HAoTestSupport.remove(dir) }
        let metadata = OfflineMetadataStore(directory: dir)
        let oldFolder = dir.appendingPathComponent(OfflineMetadataStore.key("netease:111"), isDirectory: true)
        let deviceFolder = dir.appendingPathComponent(OfflineMetadataStore.key(DownloadManager.scope), isDirectory: true)
        try FileManager.default.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
        // A lyrics file only the old account has: it moves over.
        try Data("old-lyrics".utf8).write(to: oldFolder.appendingPathComponent("lyrics-55.json"))
        // A track file both folders have: the device copy wins, the old one is dropped.
        try Data("device-track".utf8).write(to: deviceFolder.appendingPathComponent("track-55.json"))
        try Data("old-track".utf8).write(to: oldFolder.appendingPathComponent("track-55.json"))
        try await metadata.adoptScopes(into: DownloadManager.scope)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFolder.path),
                       "The old-scope folder must be gone")
        XCTAssertEqual(try Data(contentsOf: deviceFolder.appendingPathComponent("lyrics-55.json")),
                       Data("old-lyrics".utf8))
        XCTAssertEqual(try Data(contentsOf: deviceFolder.appendingPathComponent("track-55.json")),
                       Data("device-track".utf8),
                       "The device copy wins over the account copy")
    }
}
