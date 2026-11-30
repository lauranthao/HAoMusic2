import CryptoKit
import Foundation

enum AudioCacheSource: Codable, Equatable, Sendable, Hashable {
    /// The service's own file.
    case origin
    case unblock(String)

    var requiresUnblockEnabled: Bool {
        if case .unblock = self {
            return true
        }
        return false
    }

    // Coded by hand in the same shape as the synthesized coding,
    // `{"<tag>":{}}` and `{"unblock":{"_0":"<source>"}}`, so existing caches read.
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        static let origin = Key(Upstream.tag)
        static let unblock = Key("unblock")
        static let payload = Key("_0")
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if container.contains(.origin) {
            self = .origin
        } else if container.contains(.unblock) {
            let nested = try container.nestedContainer(keyedBy: Key.self, forKey: .unblock)
            self = .unblock(try nested.decode(String.self, forKey: .payload))
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown audio cache source"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .origin:
            _ = container.nestedContainer(keyedBy: Key.self, forKey: .origin)
        case .unblock(let source):
            var nested = container.nestedContainer(keyedBy: Key.self, forKey: .unblock)
            try nested.encode(source, forKey: .payload)
        }
    }
}

struct AudioCacheMetadata: Codable, Equatable, Sendable {
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    let contentType: String?
    let fileName: String
    let byteCount: Int64
    let completedAt: Date
    /// Which account this copy was cached for (03-F01). Nil on files
    /// written before scoping existed: those stay readable as legacy,
    /// unscoped copies and never match a scoped lookup.
    /// `var` (not `let`): a defaulted `let` is NOT a memberwise-init
    /// parameter, so the call sites below could not pass these in.
    var accountScope: String? = nil
    var provider: String? = nil
}

struct AudioCacheEntry: Sendable {
    let fileURL: URL
    let metadata: AudioCacheMetadata
}

struct AudioCacheWriteSession: Sendable {
    let id: UUID
    let partialFileURL: URL
    let finalFileURL: URL
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    /// 03-F09: the limit snapshotted when the write began. `beginWrite`
    /// used to overwrite the shared `maximumSizeMB` and `commitAndRetain`
    /// judged against whatever value was current at commit time, so a
    /// limit change mid-download could discard a finished song (or admit
    /// one over the new limit). The global limit now only moves in
    /// `enforce(maximumSizeMB:)`; a session is judged by its own snapshot.
    let maximumSizeMB: Int
    var accountScope: String? = nil
    var provider: String? = nil
}

/// What identifies one in-flight write, for coalescing (03-F12). Two
/// writers for the same key write the same bytes, so the second
/// `beginWrite` joins the first session instead of opening a second
/// `.part` file. First commit wins; the loser gets `missingWriteSession`
/// from `commitAndRetain` and falls back (direct streaming for the
/// loader, an already-cached file for the prefetcher). Writers that
/// disagree on the served bytes (different served quality or source)
/// stay separate on purpose.
private struct AudioCacheInflightKey: Hashable {
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    let accountScope: String?
    let provider: String?
}

enum AudioCacheCommitResult: Sendable {
    case retained(entry: AudioCacheEntry, leaseID: UUID)
    /// The cache must not retain this entry. `commitAndRetain` already
    /// removed the write session and its partial file (03-F20); a later
    /// `discard` from the caller is a harmless no-op.
    case deferredDiscard
    /// This write session's own limit (snapshotted in `beginWrite`,
    /// 03-F09) rejects this entry. Like `deferredDiscard`, the session
    /// and its partial file are already removed by `commitAndRetain`.
    case rejectedForCurrentLimit
}

enum AudioCacheError: LocalizedError {
    case emptyFile
    case invalidFileName
    case missingWriteSession
    case writeFileCreationFailed(URL)

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "Audio cache rejected an empty response."
        case .invalidFileName:
            return "Audio cache metadata contains an invalid file name."
        case .missingWriteSession:
            return "Audio cache write session is no longer active."
        case .writeFileCreationFailed(let url):
            return "Audio cache could not create \(url.lastPathComponent)."
        }
    }
}

/// Disk-backed, size-bounded audio cache. Completed entries are keyed by track
/// id, while their metadata preserves the requested quality and source so a
/// third-party file is never used after the unblock setting is disabled.
actor AudioCache {
    static let shared = AudioCache()
    static let defaultMaximumSizeMB = 500

    /// Size of the 11-second placeholder clip a removed provider used to
    /// refuse: copies cached before that stay behind and must still be
    /// dropped on sight.
    private static let legacyPlaceholderByteCount: Int64 = 181_521

    private let fileManager: FileManager
    private let cacheDirectory: URL
    private let partialDirectory: URL
    private var activeWrites: [UUID: AudioCacheWriteSession] = [:]
    private var clearAfterWrite: Set<UUID> = []
    private var leases: [UUID: URL] = [:]
    private var clearAfterRelease: Set<URL> = []
    /// 03-F12: in-flight writes by key, so a second writer for the same
    /// song joins the first session instead of opening another `.part`.
    private var inflightWrites: [AudioCacheInflightKey: UUID] = [:]
    /// 03-F10: leased files whose on-disk size no longer matches their
    /// metadata. They cannot be deleted while leased, so they are kept
    /// out of `completedEntries()` and removed when the last lease ends
    /// (see `release(_:)`). Paths are symlink-resolved, like the orphan
    /// sweep below.
    private var mismatchedLeasedFiles: Set<String> = []
    private var maximumSizeMB = AudioCache.defaultMaximumSizeMB

    /// Where the cache lives, for storage accounting.
    nonisolated var directory: URL { cacheDirectory }

    /// The account whose audio is being written right now, registered by
    /// the player when a track starts. `beginWrite` stamps it onto the
    /// session because the resource loader and the prefetcher call
    /// `beginWrite` without a scope of their own, and lookups with no
    /// explicit scope read through it too. A lock-guarded box, not actor
    /// state, so the player can set it synchronously before the resolve
    /// task exists.
    private final class CurrentScopeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (accountScope: String?, provider: String?)?
        func get() -> (accountScope: String?, provider: String?)? {
            lock.withLock { value }
        }
        func set(accountScope: String?, provider: String?) {
            lock.withLock { value = (accountScope, provider) }
        }
    }
    private let currentScopeBox = CurrentScopeBox()

    /// Register the account the player is now serving, so writes the
    /// loader and prefetcher start without a scope land under it.
    nonisolated func setCurrentScope(accountScope: String?, provider: String?) {
        currentScopeBox.set(accountScope: accountScope, provider: provider)
    }

    /// The scope an unscoped call resolves to: the scope the player last
    /// registered, or legacy (unscoped) when none was ever registered.
    private func effectiveScope(accountScope: String?, provider: String?) -> (accountScope: String?, provider: String?) {
        if let accountScope, let provider { return (accountScope, provider) }
        return currentScopeBox.get() ?? (nil, nil)
    }

    init(cacheDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.cacheDirectory = cacheDirectory ?? fileManager.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0].appendingPathComponent("sb.moe.kumone/audio", isDirectory: true)
        partialDirectory = self.cacheDirectory.appendingPathComponent("partial", isDirectory: true)
    }

    func entry(
        for trackID: Int,
        requestedQuality: String,
        allowsUnblock: Bool,
        accountScope: String? = nil,
        provider: String? = nil
    ) throws -> AudioCacheEntry? {
        let scope = effectiveScope(accountScope: accountScope, provider: provider)
        guard let entry = try loadEntry(trackID: trackID, accountScope: scope.accountScope,
                                        provider: scope.provider) else { return nil }
        guard entry.metadata.requestedQuality == requestedQuality else { return nil }
        guard allowsUnblock || !entry.metadata.source.requiresUnblockEnabled else { return nil }
        try touch(entry.fileURL)
        return entry
    }

    func fallbackEntry(for trackID: Int, allowsUnblock: Bool,
                       accountScope: String? = nil, provider: String? = nil) throws -> AudioCacheEntry? {
        let scope = effectiveScope(accountScope: accountScope, provider: provider)
        guard let entry = try loadEntry(trackID: trackID, accountScope: scope.accountScope,
                                        provider: scope.provider) else { return nil }
        guard allowsUnblock || !entry.metadata.source.requiresUnblockEnabled else { return nil }
        try touch(entry.fileURL)
        return entry
    }

    /// Tracks with a complete cached copy this player may use, for offline
    /// availability; the same rule as `fallbackEntry`. With no scope given,
    /// every account's copies count (the historical callers' behaviour);
    /// with one, only that account's copies count.
    func cachedTrackIDs(allowsUnblock: Bool, accountScope: String? = nil,
                        provider: String? = nil) throws -> Set<Int> {
        Set(try completedEntries()
            .filter { allowsUnblock || !$0.metadata.source.requiresUnblockEnabled }
            .filter { accountScope == nil || $0.metadata.accountScope == accountScope }
            .filter { provider == nil || $0.metadata.provider == provider }
            .map(\.metadata.trackID))
    }

    func retain(_ entry: AudioCacheEntry) -> UUID {
        let leaseID = UUID()
        leases[leaseID] = entry.fileURL
        return leaseID
    }

    func release(_ leaseID: UUID) throws {
        guard let fileURL = leases.removeValue(forKey: leaseID) else { return }
        if !leases.values.contains(fileURL) {
            // 03-F10: a leased file whose size stopped matching its
            // metadata is deleted here, now that nothing plays it; a
            // plain cleared file goes the same way.
            let wasMismatched = mismatchedLeasedFiles.remove(fileURL.resolvingSymlinksInPath().path) != nil
            if wasMismatched || clearAfterRelease.remove(fileURL) != nil {
                try removeCompletedFile(at: fileURL)
            }
        }
        try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
    }

    /// Whether a write for this song is already in flight (03-F12). Lets a
    /// caller skip starting a duplicate download before it spends the
    /// traffic — the loader and the prefetcher cannot see each other, but
    /// they can both see this.
    func hasInflightWrite(trackID: Int, requestedQuality: String,
                          accountScope: String? = nil, provider: String? = nil) -> Bool {
        let scope = effectiveScope(accountScope: accountScope, provider: provider)
        return inflightWrites.keys.contains {
            $0.trackID == trackID && $0.requestedQuality == requestedQuality
                && $0.accountScope == scope.accountScope && $0.provider == scope.provider
        }
    }

    func beginWrite(
        trackID: Int,
        requestedQuality: String,
        servedQuality: String?,
        source: AudioCacheSource,
        fileExtension: String,
        maximumSizeMB: Int,
        accountScope: String? = nil,
        provider: String? = nil
    ) throws -> AudioCacheWriteSession {
        // 03-F09: snapshot the limit into the session; the shared
        // `maximumSizeMB` is no longer touched here, so a limit change
        // while this song downloads cannot change its commit verdict.
        let sessionLimitMB = max(maximumSizeMB, 0)
        try ensureDirectories()
        try removeInactivePartialFiles()
        let scope = effectiveScope(accountScope: accountScope, provider: provider)
        // 03-F12: a write for the exact same bytes is already running —
        // join it instead of opening a second `.part` file for the same
        // song. First commit wins; the loser gets `missingWriteSession`.
        let inflightKey = AudioCacheInflightKey(
            trackID: trackID, requestedQuality: requestedQuality,
            servedQuality: servedQuality, source: source,
            accountScope: scope.accountScope, provider: scope.provider
        )
        if let existingID = inflightWrites[inflightKey],
           let existing = activeWrites[existingID] {
            return existing
        }
        let id = UUID()
        let normalizedFileExtension = try sanitizedFileExtension(fileExtension)
        let partialFileURL = partialDirectory.appendingPathComponent("\(id.uuidString).part")
        guard fileManager.createFile(atPath: partialFileURL.path, contents: nil) else {
            throw AudioCacheError.writeFileCreationFailed(partialFileURL)
        }
        let session = AudioCacheWriteSession(
            id: id,
            partialFileURL: partialFileURL,
            finalFileURL: cacheDirectory.appendingPathComponent(
                "\(trackID)-\(id.uuidString).\(normalizedFileExtension)"
            ),
            trackID: trackID,
            requestedQuality: requestedQuality,
            servedQuality: servedQuality,
            source: source,
            maximumSizeMB: sessionLimitMB,
            accountScope: scope.accountScope,
            provider: scope.provider
        )
        activeWrites[id] = session
        inflightWrites[inflightKey] = id
        return session
    }

    func commitAndRetain(
        _ session: AudioCacheWriteSession,
        byteCount: Int64,
        contentType: String?
    ) throws -> AudioCacheCommitResult {
        guard activeWrites[session.id] != nil else {
            throw AudioCacheError.missingWriteSession
        }
        guard byteCount > 0 else {
            removeInflightMapping(for: session)
            activeWrites.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            throw AudioCacheError.emptyFile
        }
        guard !clearAfterWrite.contains(session.id) else {
            // 03-F20: clean up here instead of trusting the caller to
            // `discard` afterwards — a forgotten discard used to leak the
            // `.part` file and the `activeWrites` entry for good. The
            // loader may still be streaming from the partial file in the
            // brief window before it switches to direct streaming; it
            // falls back to a direct request if the file is already gone
            // (see CachingAudioResourceLoader.respondWithCachedData).
            removeInflightMapping(for: session)
            activeWrites.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            return .deferredDiscard
        }
        // 03-F01: a write that started under another account must not land
        // in this account's cache. The loader keeps streaming from the
        // partial file, so discarding here only drops the retained copy.
        if let current = currentScopeBox.get(),
           session.accountScope != current.accountScope || session.provider != current.provider {
            removeInflightMapping(for: session)
            activeWrites.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            return .deferredDiscard
        }
        // 03-F09: judged against this session's own snapshot from
        // `beginWrite`, not the latest global limit.
        guard byteCount <= Int64(session.maximumSizeMB) * 1_000_000 else {
            removeInflightMapping(for: session)
            activeWrites.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            return .rejectedForCurrentLimit
        }
        removeInflightMapping(for: session)
        activeWrites.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)

        try ensureDirectories()
        let fileName = session.finalFileURL.lastPathComponent
        let finalFileURL = session.finalFileURL
        let previousEntry = try loadEntry(trackID: session.trackID,
                                          accountScope: session.accountScope,
                                          provider: session.provider)

        try fileManager.moveItem(at: session.partialFileURL, to: finalFileURL)
        let metadata = AudioCacheMetadata(
            trackID: session.trackID,
            requestedQuality: session.requestedQuality,
            servedQuality: session.servedQuality,
            source: session.source,
            contentType: contentType,
            fileName: fileName,
            byteCount: byteCount,
            completedAt: .now,
            accountScope: session.accountScope,
            provider: session.provider
        )
        do {
            try JSONEncoder().encode(metadata).write(
                to: metadataURL(for: session.trackID, accountScope: session.accountScope,
                                provider: session.provider), options: .atomic
            )
        } catch {
            do {
                try fileManager.removeItem(at: finalFileURL)
            } catch {
                print("Audio cache could not remove incomplete entry: \(error)")
            }
            throw error
        }

        if let previousEntry, previousEntry.fileURL != finalFileURL {
            if leases.values.contains(previousEntry.fileURL) {
                clearAfterRelease.insert(previousEntry.fileURL)
            } else {
                try removeFileIfPresent(at: previousEntry.fileURL)
            }
        }
        let entry = AudioCacheEntry(fileURL: finalFileURL, metadata: metadata)
        let leaseID = retain(entry)
        do {
            try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
        } catch {
            print("Audio cache committed a track but could not enforce its size limit: \(error)")
        }
        return .retained(entry: entry, leaseID: leaseID)
    }

    func discard(_ session: AudioCacheWriteSession) throws {
        removeInflightMapping(for: session)
        activeWrites.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)
        try removePartialFile(at: session.partialFileURL)
    }

    /// Drops the in-flight entry pointing at this session, if any. Called
    /// on every terminal path of a write (commit, discard, empty file) so
    /// a later `beginWrite` for the same song starts a fresh session.
    private func removeInflightMapping(for session: AudioCacheWriteSession) {
        for (key, id) in inflightWrites where id == session.id {
            inflightWrites.removeValue(forKey: key)
        }
    }

    func enforce(maximumSizeMB: Int) throws {
        self.maximumSizeMB = max(maximumSizeMB, 0)
        try enforce(maximumBytes: Int64(self.maximumSizeMB) * 1_000_000)
    }

    func usage() throws -> CacheUsage {
        try removeInactivePartialFiles()
        let entries = try completedEntries()
        return CacheUsage(bytes: try entries.reduce(into: Int64(0)) { total, entry in
            total += try allocatedSize(of: entry.fileURL)
        })
    }

    func clear() throws {
        let entries = try completedEntries()
        for entry in entries {
            if leases.values.contains(entry.fileURL) {
                clearAfterRelease.insert(entry.fileURL)
            } else {
                try removeEntry(entry)
            }
        }

        clearAfterWrite.formUnion(activeWrites.keys)
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        let activePartialFilePaths = activePartialFilePaths()
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func enforce(maximumBytes: Int64) throws {
        let entries = try completedEntries().map { entry in
            (entry, try allocatedSize(of: entry.fileURL), try modificationDate(of: entry.fileURL))
        }
        var bytes = entries.reduce(into: Int64(0)) { $0 += $1.1 }
        for (entry, entryBytes, _) in entries.sorted(by: { $0.2 < $1.2 }) where bytes > maximumBytes {
            guard !leases.values.contains(entry.fileURL) else { continue }
            try removeEntry(entry)
            bytes -= entryBytes
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
    }

    private func loadEntry(trackID: Int, accountScope: String? = nil,
                           provider: String? = nil) throws -> AudioCacheEntry? {
        try ensureDirectories()
        let metadataURL = metadataURL(for: trackID, accountScope: accountScope, provider: provider)
        guard fileManager.fileExists(atPath: metadataURL.path) else { return nil }
        let metadata: AudioCacheMetadata
        do {
            metadata = try JSONDecoder().decode(
                AudioCacheMetadata.self,
                from: Data(contentsOf: metadataURL)
            )
        } catch {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            return nil
        }
        guard metadata.trackID == trackID else {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed metadata stored under the wrong track id: \(trackID)")
            return nil
        }
        // A scoped lookup must never match a file stamped for another
        // account, and a legacy unscoped file never matches a scoped
        // lookup. The filename already separates them; this is the second
        // check, on the stamped values themselves. A mismatch is not
        // deleted: the file may belong to another account.
        guard metadata.accountScope == accountScope, metadata.provider == provider else {
            return nil
        }
        let fileURL: URL
        do {
            fileURL = try completedFileURL(for: metadata)
        } catch {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            return nil
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            try fileManager.removeItem(at: metadataURL)
            return nil
        }
        let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
        guard try fileSize(of: fileURL) == metadata.byteCount else {
            try removeEntry(entry)
            print("Audio cache removed an incomplete file for track \(trackID).")
            return nil
        }
        // The source is stored by its display name, which follows the app
        // language, so the clip is known by its size alone.
        if metadata.source.requiresUnblockEnabled,
           metadata.byteCount == Self.legacyPlaceholderByteCount {
            try removeEntry(entry)
            print("Audio cache removed a placeholder clip for track \(trackID).")
            return nil
        }
        return entry
    }

    private func completedEntries() throws -> [AudioCacheEntry] {
        try ensureDirectories()
        let cacheContents = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        let metadataFiles = cacheContents.filter { $0.pathExtension == "json" }
        var entries: [AudioCacheEntry] = []
        for metadataFile in metadataFiles {
            do {
                let metadata = try JSONDecoder().decode(
                    AudioCacheMetadata.self,
                    from: Data(contentsOf: metadataFile)
                )
                guard metadataFile.lastPathComponent == Self.metadataFileName(
                    trackID: metadata.trackID, accountScope: metadata.accountScope,
                    provider: metadata.provider) else {
                    throw AudioCacheError.invalidFileName
                }
                let fileURL = try completedFileURL(for: metadata)
                guard fileManager.fileExists(atPath: fileURL.path) else {
                    try fileManager.removeItem(at: metadataFile)
                    continue
                }
                let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
                // 03-F10: a leased file used to skip the size check
                // entirely, so an externally truncated file kept being
                // counted (and offered to `cachedTrackIDs`) until its
                // lease ended. A stat is cheap: check the size even when
                // leased. A mismatch is logged and the file is kept out
                // of the results; it is deleted when its last lease ends
                // (see `release(_:)`), not while something plays it.
                guard try fileSize(of: fileURL) == metadata.byteCount else {
                    if leases.values.contains(fileURL) {
                        mismatchedLeasedFiles.insert(fileURL.resolvingSymlinksInPath().path)
                        print("Audio cache found a leased file with an unexpected size for track \(metadata.trackID); it will be removed when its lease ends.")
                    } else {
                        try removeEntry(entry)
                        print("Audio cache removed an incomplete file for track \(metadata.trackID).")
                    }
                    continue
                }
                entries.append(entry)
            } catch {
                try removeFileIfPresent(at: metadataFile)
                print("Audio cache removed invalid metadata \(metadataFile.lastPathComponent): \(error)")
            }
        }

        let protectedFilePaths = Set(
            entries.map { $0.fileURL.resolvingSymlinksInPath().path }
                + leases.values.map { $0.resolvingSymlinksInPath().path }
        )
        for fileURL in cacheContents where fileURL.pathExtension != "json" {
            let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory != true,
                  !protectedFilePaths.contains(fileURL.resolvingSymlinksInPath().path) else { continue }
            try fileManager.removeItem(at: fileURL)
            print("Audio cache removed orphaned file \(fileURL.lastPathComponent).")
        }
        return entries
    }

    private func metadataURL(for trackID: Int, accountScope: String? = nil,
                             provider: String? = nil) -> URL {
        cacheDirectory.appendingPathComponent(Self.metadataFileName(
            trackID: trackID, accountScope: accountScope, provider: provider))
    }

    /// Metadata filenames carry the account scope: a legacy file stays
    /// `<trackID>.json`, a scoped file is `<trackID>-<digest>.json` where
    /// the digest covers scope, provider and track id. Old files are never
    /// renamed; they simply never match a scoped lookup.
    private static func metadataFileName(trackID: Int, accountScope: String?,
                                         provider: String?) -> String {
        guard let accountScope, let provider else { return "\(trackID).json" }
        return "\(trackID)-\(scopeDigest(accountScope: accountScope, provider: provider, trackID: trackID)).json"
    }

    private static func scopeDigest(accountScope: String, provider: String, trackID: Int) -> String {
        let input = "\(accountScope)|\(provider)|\(trackID)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func completedFileURL(for metadata: AudioCacheMetadata) throws -> URL {
        guard metadata.fileName == URL(fileURLWithPath: metadata.fileName).lastPathComponent,
              !metadata.fileName.isEmpty else {
            throw AudioCacheError.invalidFileName
        }
        return cacheDirectory.appendingPathComponent(metadata.fileName)
    }

    private func sanitizedFileExtension(_ value: String) throws -> String {
        let allowed = CharacterSet.alphanumerics
        guard !value.isEmpty,
              value.count <= 10,
              value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw AudioCacheError.invalidFileName
        }
        return value.lowercased()
    }

    private func touch(_ fileURL: URL) throws {
        try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
    }

    private func modificationDate(of fileURL: URL) throws -> Date {
        let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        return values.contentModificationDate ?? .distantPast
    }

    private func allocatedSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
        return Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    private func fileSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func removeEntry(_ entry: AudioCacheEntry) throws {
        try removeFileIfPresent(at: entry.fileURL)
        let metadataURL = metadataURL(for: entry.metadata.trackID,
                                      accountScope: entry.metadata.accountScope,
                                      provider: entry.metadata.provider)
        if fileManager.fileExists(atPath: metadataURL.path) {
            try fileManager.removeItem(at: metadataURL)
        }
    }

    private func removeCompletedFile(at fileURL: URL) throws {
        try removeFileIfPresent(at: fileURL)
        let metadataFiles = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        for metadataFile in metadataFiles {
            let metadata = try JSONDecoder().decode(AudioCacheMetadata.self, from: Data(contentsOf: metadataFile))
            if try completedFileURL(for: metadata) == fileURL {
                try fileManager.removeItem(at: metadataFile)
                return
            }
        }
    }

    private func removePartialFile(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    private func removeInactivePartialFiles() throws {
        try ensureDirectories()
        let activePartialFilePaths = activePartialFilePaths()
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func activePartialFilePaths() -> Set<String> {
        Set(activeWrites.values.map { $0.partialFileURL.resolvingSymlinksInPath().path })
    }

    private func removeFileIfPresent(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }
}
