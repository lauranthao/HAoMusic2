import XCTest

@testable import HAoMusic

/// W2 phase-6 tests: download resume data (P2-1).
///
/// The resume rule has two layers:
/// - Storage: `DownloadCatalogStore.saveResumeData(_:jobID:)` /
///   `resumeData(jobID:)` bank one blob per job id, as
///   `<jobID>.resume` in the store directory. Tested here for real.
/// - Matching: a transfer token is `"<jobID>.<attempt>"`
///   (`DownloadJob.token`). When the exact attempt token no longer matches
///   (killed app, pause), `DownloadManager.index(jobIDFromToken:)` falls
///   back to the job-id half of the token — but only after
///   `DownloadSessionDelegate.validToken` accepts the token shape. That
///   manager lookup is private and the manager itself needs Combine,
///   Network and a live transport, so it cannot be called from tests;
///   this file pins its public building blocks instead (token format,
///   the `validToken` gate, and the per-job-id store) and names the gap.
///
/// Xcode-only (Bitrise): `DownloadModels` needs `OfflineAudioDescriptor`
/// (`OfflineAudio.swift` imports CryptoKit + UniformTypeIdentifiers) and
/// `DownloadFileProtection` (in `BackgroundDownloadTransport.swift`, which
/// also needs `OfflineAudioResource` + `CDNHost` + URLSession background
/// APIs). The Linux toolchain has neither CryptoKit nor
/// UniformTypeIdentifiers, and `String(localized:)` does not compile there
/// either. No production code was copied into a harness.
final class DownloadResumeTests: XCTestCase {

    private func makeStore() -> (DownloadCatalogStore, URL) {
        let dir = HAoTestSupport.tempDirectory()
        return (DownloadCatalogStore(directory: dir), dir)
    }

    private func resumeFileNames(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "resume" }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: - DownloadCatalogStore resume blobs

    func testSaveAndReadResumeData_RoundTrips() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let job = HAoTestSupport.downloadJob(trackID: 1)
        let blob = Data("resume-blob-A".utf8)
        try await store.saveResumeData(blob, jobID: job.id)
        let resumed = await store.resumeData(jobID: job.id)
        XCTAssertEqual(resumed, blob)
    }

    func testResumeData_IsKeyedByJobID() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let jobA = HAoTestSupport.downloadJob(trackID: 1)
        let jobB = HAoTestSupport.downloadJob(trackID: 2)
        XCTAssertNotEqual(jobA.id, jobB.id, "Test setup: the two jobs must have distinct ids")
        try await store.saveResumeData(Data("blob-a".utf8), jobID: jobA.id)
        try await store.saveResumeData(Data("blob-b".utf8), jobID: jobB.id)
        let resumedA = await store.resumeData(jobID: jobA.id)
        XCTAssertEqual(resumedA, Data("blob-a".utf8))
        let resumedB = await store.resumeData(jobID: jobB.id)
        XCTAssertEqual(resumedB, Data("blob-b".utf8))
        XCTAssertEqual(try resumeFileNames(in: dir),
                       ["\(jobA.id.uuidString).resume", "\(jobB.id.uuidString).resume"].sorted(),
                       "One resume file per job id, named after the job id")
    }

    func testSaveNilResumeData_DeletesFile() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let job = HAoTestSupport.downloadJob(trackID: 3)
        try await store.saveResumeData(Data("blob".utf8), jobID: job.id)
        let resumed = await store.resumeData(jobID: job.id)
        XCTAssertNotNil(resumed)
        try await store.saveResumeData(nil, jobID: job.id)
        let resumed2 = await store.resumeData(jobID: job.id)
        XCTAssertNil(resumed2, "Saving nil must delete the blob")
        XCTAssertEqual(try resumeFileNames(in: dir), [], "No resume file may remain after nil")
    }

    func testSaveNilForUnknownJob_DoesNotThrow() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let job = HAoTestSupport.downloadJob(trackID: 4)
        try await store.saveResumeData(nil, jobID: job.id)
        let resumed = await store.resumeData(jobID: job.id)
        XCTAssertNil(resumed)
    }

    func testEmptyResumeData_ReadsBackEmptyWithoutCrashing() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let job = HAoTestSupport.downloadJob(trackID: 5)
        try await store.saveResumeData(Data(), jobID: job.id)
        let resumed = await store.resumeData(jobID: job.id)
        XCTAssertNotNil(resumed, "An empty blob is still a blob, not 'no blob'")
        XCTAssertEqual(resumed, Data())
    }

    func testOverwriteResumeData_ReplacesPrevious() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let job = HAoTestSupport.downloadJob(trackID: 6)
        try await store.saveResumeData(Data("v1".utf8), jobID: job.id)
        try await store.saveResumeData(Data("v2".utf8), jobID: job.id)
        let resumed = await store.resumeData(jobID: job.id)
        XCTAssertEqual(resumed, Data("v2".utf8))
        XCTAssertEqual(try resumeFileNames(in: dir).count, 1, "Overwrite must not leave two files")
    }

    func testResumeDataForUnknownJob_ReturnsNil() async {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        let resumedUnknown = await store.resumeData(jobID: UUID())
        XCTAssertNil(resumedUnknown,
                     "A job that never saved resume data has none")
    }

    // MARK: - Token shape + job-id prefix matching (P2-1)

    func testJobToken_HasJobIDPrefix() throws {
        var job = HAoTestSupport.downloadJob(trackID: 11)
        let attempt = UUID()
        job.attempt = attempt
        let token = try XCTUnwrap(job.token, "A job with an attempt must have a token")
        XCTAssertEqual(token, "\(job.id.uuidString).\(attempt.uuidString)",
                       "Token must be <jobID>.<attempt>")
        XCTAssertTrue(DownloadSessionDelegate.validToken(token))
    }

    func testJobToken_NilWithoutAttempt() {
        let job = HAoTestSupport.downloadJob(trackID: 12)
        XCTAssertNil(job.token, "A job with no attempt has no token")
    }

    func testValidToken_AcceptsTwoUUIDsRejectsOthers() {
        let good = "\(UUID().uuidString).\(UUID().uuidString)"
        XCTAssertTrue(DownloadSessionDelegate.validToken(good))
        let jobID = UUID().uuidString
        XCTAssertFalse(DownloadSessionDelegate.validToken(""), "Empty is not a token")
        XCTAssertFalse(DownloadSessionDelegate.validToken("not-a-token"))
        XCTAssertFalse(DownloadSessionDelegate.validToken(jobID), "A bare job id is not a token")
        XCTAssertFalse(DownloadSessionDelegate.validToken("\(jobID).not-a-uuid"),
                       "Second half must be a UUID")
        XCTAssertFalse(DownloadSessionDelegate.validToken("not-a-uuid.\(UUID().uuidString)"),
                       "First half must be a UUID")
        XCTAssertFalse(DownloadSessionDelegate.validToken("\(good).extra"),
                       "Three parts is not a token")
    }

    func testJobIDPrefixExtraction_DistinguishesJobs() throws {
        // Pins the rule `DownloadManager.index(jobIDFromToken:)` applies:
        // after the validToken gate, the job is found by the first half of
        // the token. The private manager lookup itself cannot be called
        // from tests, so this exercises the same expression on real tokens.
        var jobA = HAoTestSupport.downloadJob(trackID: 21)
        var jobB = HAoTestSupport.downloadJob(trackID: 22)
        jobA.attempt = UUID()
        jobB.attempt = UUID()
        let tokenA = try XCTUnwrap(jobA.token)
        let tokenB = try XCTUnwrap(jobB.token)
        XCTAssertEqual(jobID(fromToken: tokenA), jobA.id)
        XCTAssertEqual(jobID(fromToken: tokenB), jobB.id)
        XCTAssertNotEqual(jobID(fromToken: tokenA), jobB.id,
                         "A's token must never resolve to B's job")
        XCTAssertNil(jobID(fromToken: "garbage"))
        XCTAssertNil(jobID(fromToken: "\(jobA.id.uuidString).not-a-uuid"),
                     "An invalid token must not resolve to any job, even with A's id in front")
    }

    /// The extraction `index(jobIDFromToken:)` performs, kept as a test
    /// oracle so the prefix rule is asserted on real `DownloadJob` tokens.
    private func jobID(fromToken token: String) -> UUID? {
        guard DownloadSessionDelegate.validToken(token),
              let jobID = UUID(uuidString: String(token.split(separator: ".").first ?? "")) else { return nil }
        return jobID
    }

    // MARK: - Catalog revisions (the guard that protects pause / cancel / switch)

    func testCatalogSaveLoad_RoundTripsJobs() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        var catalog = DownloadCatalog()
        catalog.jobs = [HAoTestSupport.downloadJob(trackID: 31)]
        try await store.save(catalog)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.jobs.count, 1)
        XCTAssertEqual(loaded.jobs.first?.id, catalog.jobs.first?.id)
        XCTAssertEqual(loaded.jobs.first?.track.id, 31)
        XCTAssertEqual(loaded.jobs.first?.accountScope, "netease:123")
    }

    func testCatalogStaleRevision_IsDropped() async throws {
        let (store, dir) = makeStore()
        defer { HAoTestSupport.remove(dir) }
        var newer = DownloadCatalog()
        newer.revision = 5
        newer.jobs = [HAoTestSupport.downloadJob(trackID: 41)]
        try await store.save(newer)
        var stale = DownloadCatalog()
        stale.revision = 3
        stale.jobs = []
        try await store.save(stale)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.revision, 5, "A slower, older save must not overwrite a newer state")
        XCTAssertEqual(loaded.jobs.count, 1, "The newer job list must survive the stale save")
    }
}
