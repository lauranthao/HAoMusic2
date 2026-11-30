import XCTest

@testable import HAoMusic

/// W2 phase-6 tests: `AudioCache` observable key behaviour.
///
/// `metadataFileName` (`AudioCache.swift:647`) is `private static`, and it
/// stays private: `@testable import` cannot reach it, and widening it just
/// for tests is forbidden. These tests pin the same contract through what
/// the cache actually writes to disk — the metadata filenames in the cache
/// directory — plus `entry()` / `cachedTrackIDs()` lookups. The digest rule
/// under test is the one in the source comment: a legacy file stays
/// `<trackID>.json`, a scoped file is `<trackID>-<digest>.json` where the
/// digest is the first 8 bytes of SHA256 over
/// `"<accountScope>|<provider>|<trackID>"`, rendered as 16 lowercase hex
/// digits.
///
/// Xcode-only (Bitrise): `AudioCache` imports CryptoKit, which the Linux
/// toolchain does not ship (`no such module 'CryptoKit'`, probed
/// 2026-12-01). No production code was copied into a harness.
final class AudioCacheKeyTests: XCTestCase {

    private var dir: URL!
    private var cache: AudioCache!

    override func setUp() {
        super.setUp()
        dir = HAoTestSupport.tempDirectory()
        cache = AudioCache(cacheDirectory: dir)
    }

    override func tearDown() {
        cache = nil
        if let dir { HAoTestSupport.remove(dir) }
        dir = nil
        super.tearDown()
    }

    /// Full write path: beginWrite -> fill the partial file -> commit.
    private func write(trackID: Int, bytes: Data, quality: String = "flac",
                       source: AudioCacheSource = .origin,
                       scope: (account: String, provider: String)? = nil) async throws -> AudioCacheEntry {
        let session = try await cache.beginWrite(
            trackID: trackID, requestedQuality: quality, servedQuality: quality, source: source,
            fileExtension: "flac", maximumSizeMB: 500,
            accountScope: scope?.account, provider: scope?.provider)
        try bytes.write(to: session.partialFileURL)
        let result = try await cache.commitAndRetain(session, byteCount: Int64(bytes.count),
                                                     contentType: "audio/flac")
        guard case let .retained(entry, _) = result else {
            XCTFail("Expected commit to retain the entry, got \(result)")
            throw TestFailure.unexpectedCommitResult
        }
        return entry
    }

    private func metadataNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: - Write / read round-trip

    func testWriteThenRead_ReturnsSameEntry() async throws {
        let bytes = Data("audio-bytes-1".utf8)
        let written = try await write(trackID: 101, bytes: bytes)
        let read = try await cache.entry(for: 101, requestedQuality: "flac", allowsUnblock: true)
        let found = try XCTUnwrap(read, "A committed entry must be readable back")
        XCTAssertEqual(found.metadata.trackID, 101)
        XCTAssertEqual(found.metadata.byteCount, Int64(bytes.count))
        XCTAssertEqual(found.metadata.requestedQuality, "flac")
        XCTAssertEqual(found.fileURL, written.fileURL)
        XCTAssertEqual(try Data(contentsOf: found.fileURL), bytes)
    }

    func testEntry_WrongQualityReturnsNil() async throws {
        _ = try await write(trackID: 102, bytes: Data("q".utf8))
        let entry = try await cache.entry(for: 102, requestedQuality: "320", allowsUnblock: true)
        XCTAssertNil(entry,
                     "A cached copy for another requested quality must not match")
    }

    func testEntry_UnblockSourceRequiresAllowsUnblock() async throws {
        _ = try await write(trackID: 103, bytes: Data("u".utf8), source: .unblock("kugou"))
        let entry = try await cache.entry(for: 103, requestedQuality: "flac", allowsUnblock: false)
        XCTAssertNil(entry,
                     "An unblock copy must not be served while unblock is disabled")
        let entry2 = try await cache.entry(for: 103, requestedQuality: "flac", allowsUnblock: true)
        XCTAssertNotNil(entry2)
    }

    func testEntry_OriginReadableWithoutUnblock() async throws {
        _ = try await write(trackID: 104, bytes: Data("o".utf8), source: .origin)
        let entry = try await cache.entry(for: 104, requestedQuality: "flac", allowsUnblock: false)
        XCTAssertNotNil(entry)
    }

    // MARK: - Metadata filenames (the observable form of metadataFileName)

    func testMetadataFileName_LegacyUnscopedIsPlainTrackID() async throws {
        _ = try await write(trackID: 101, bytes: Data("legacy".utf8))
        XCTAssertEqual(try metadataNames(), ["101.json"],
                       "An unscoped file must stay <trackID>.json")
    }

    func testMetadataFileName_ScopedHasDigestSuffix() async throws {
        _ = try await write(trackID: 101, bytes: Data("scoped".utf8),
                            scope: (account: "netease:123", provider: "netease"))
        let names = try metadataNames()
        XCTAssertEqual(names.count, 1)
        let name = try XCTUnwrap(names.first)
        XCTAssertNotNil(name.range(of: #"^101-[0-9a-f]{16}\.json$"#, options: .regularExpression),
                        "A scoped file must be <trackID>-<16 lowercase hex>.json, got \(name)")
    }

    func testMetadataFileName_DiffersAcrossScopeProviderAndTrack() async throws {
        _ = try await write(trackID: 201, bytes: Data("a".utf8),
                            scope: (account: "netease:111", provider: "netease"))
        _ = try await write(trackID: 201, bytes: Data("b".utf8),
                            scope: (account: "netease:222", provider: "netease"))
        _ = try await write(trackID: 202, bytes: Data("c".utf8),
                            scope: (account: "netease:111", provider: "netease"))
        _ = try await write(trackID: 201, bytes: Data("d".utf8),
                            scope: (account: "qq:999", provider: "qq"))
        let names = try metadataNames()
        XCTAssertEqual(names.count, 4, "Expected four metadata files, got \(names)")
        XCTAssertEqual(Set(names).count, 4,
                       "Metadata filenames must differ across scope/provider/track: \(names)")
    }

    func testMetadataFileName_SameKeyRewritesSameFile() async throws {
        let scope = (account: "netease:123", provider: "netease")
        _ = try await write(trackID: 301, bytes: Data("first".utf8), scope: scope)
        let firstNames = try metadataNames()
        XCTAssertEqual(firstNames.count, 1)
        let entry = try await write(trackID: 301, bytes: Data("second".utf8), scope: scope)
        XCTAssertEqual(try metadataNames(), firstNames,
                       "Rewriting the same key must reuse the same metadata filename")
        XCTAssertEqual(try Data(contentsOf: entry.fileURL), Data("second".utf8),
                       "The rewritten entry must serve the newest bytes")
    }

    // MARK: - Scope isolation through the public lookup

    func testScopeIsolation_ScopedReadMissesOtherAccount() async throws {
        _ = try await write(trackID: 401, bytes: Data("a401".utf8),
                            scope: (account: "netease:111", provider: "netease"))
        let other = try await cache.entry(for: 401, requestedQuality: "flac", allowsUnblock: true,
                                          accountScope: "netease:222", provider: "netease")
        XCTAssertNil(other, "Account B must not read account A's cached copy")
        let entry = try await cache.entry(for: 401, requestedQuality: "flac", allowsUnblock: true, accountScope: "netease:111", provider: "netease")
        XCTAssertNotNil(entry)
        let trackIDs = try await cache.cachedTrackIDs(allowsUnblock: true, accountScope: "netease:222", provider: "netease")
        XCTAssertEqual(trackIDs,
                       Set<Int>(), "B's cached-track list must not contain A's track")
        let trackIDs2 = try await cache.cachedTrackIDs(allowsUnblock: true, accountScope: "netease:111", provider: "netease")
        XCTAssertEqual(trackIDs2,
                       Set([401]))
    }

    func testLegacyUnscoped_NeverMatchesScopedLookup() async throws {
        _ = try await write(trackID: 501, bytes: Data("legacy".utf8))
        XCTAssertEqual(try metadataNames(), ["501.json"])
        let scoped = try await cache.entry(for: 501, requestedQuality: "flac", allowsUnblock: true,
                                           accountScope: "netease:123", provider: "netease")
        XCTAssertNil(scoped, "A legacy unscoped file must never match a scoped lookup")
        let entry = try await cache.entry(for: 501, requestedQuality: "flac", allowsUnblock: true)
        XCTAssertNotNil(entry,
                        "The same file must still be readable as a legacy copy")
    }

    func testCachedTrackIDs_UnscopedCallSeesAllAccounts() async throws {
        _ = try await write(trackID: 801, bytes: Data("a".utf8),
                            scope: (account: "netease:111", provider: "netease"))
        _ = try await write(trackID: 802, bytes: Data("b".utf8),
                            scope: (account: "netease:222", provider: "netease"))
        let trackIDs = try await cache.cachedTrackIDs(allowsUnblock: true)
        XCTAssertEqual(trackIDs, Set([801, 802]),
                       "With no scope, every account's copies count (historical behaviour)")
    }

    // MARK: - Commit guards

    func testCommit_EmptyFileThrows() async throws {
        let session = try await cache.beginWrite(
            trackID: 701, requestedQuality: "flac", servedQuality: "flac", source: .origin,
            fileExtension: "flac", maximumSizeMB: 500)
        do {
            _ = try await cache.commitAndRetain(session, byteCount: 0, contentType: nil)
            XCTFail("Expected emptyFile for a zero-byte commit")
        } catch {
            guard case AudioCacheError.emptyFile = error else {
                XCTFail("Expected emptyFile for a zero-byte commit, got \(error)")
                return
            }
        }
    }
}
