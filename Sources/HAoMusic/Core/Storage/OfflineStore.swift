import AVFoundation
import Foundation
import os

/// Downloaded audio on disk plus the SQLite index that describes it. Every
/// file arrives whole from a finished transfer, is verified in a staging
/// directory and only then becomes playable.
actor OfflineStore {
    static let shared = OfflineStore(directory: HAoPaths.applicationSupport.appendingPathComponent("Offline", isDirectory: true))

    nonisolated let directory: URL
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "offline-store")
    private let minimumFreeBytes: Int64
    private var database: OfflineAudioDatabase?
    /// Assets whose file is being moved into place, so two transfers of the
    /// same asset cannot race each other.
    private var importing: Set<String> = []
    private var leases: [UUID: String] = [:]
    private var validating: Set<String> = []
    private var downloadReservations: [String: Int64] = [:]
    private let validateAudio: @Sendable (URL, OfflineAudioDescriptor) async throws -> String
    private let freeSpace: @Sendable (URL) throws -> Int64

    init(directory: URL, minimumFreeBytes: Int64? = nil,
         validateAudio: @escaping @Sendable (URL, OfflineAudioDescriptor) async throws -> String = { url, descriptor in
             try await Task.detached(priority: .utility) { try OfflineAudioValidator.validate(url: url, descriptor: descriptor) }.value
         },
         freeSpace: @escaping @Sendable (URL) throws -> Int64 = { url in
             let values = try FileManager.default.attributesOfFileSystem(forPath: url.path)
             guard let free = values[.systemFreeSize] as? NSNumber else { throw OfflineAudioError.insufficientSpace }
             return free.int64Value
         }) {
        self.directory = directory
        self.validateAudio = validateAudio
        self.freeSpace = freeSpace
        #if os(macOS)
        self.minimumFreeBytes = minimumFreeBytes ?? 2_000_000_000
        #else
        self.minimumFreeBytes = minimumFreeBytes ?? 1_000_000_000
        #endif
    }

    func record(id: String) throws -> OfflineAudioRecord? { try preparedDatabase().record(id: id) }

    /// Every song that still has audio here, or is about to; their metadata
    /// stays on disk while everything else is pruned.
    func metadataTrackIDs() throws -> [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        for record in try preparedDatabase().allRecords() where record.state != .deleting {
            result[record.descriptor.identity.accountScope, default: []].insert(record.descriptor.identity.trackID)
        }
        return result
    }

    func storageFiles() throws -> [AudioStorageFile] {
        try preparedDatabase().allRecords().flatMap { record in
            [audioURL(record), stagingURL(record)].map { AudioStorageFile(url: $0) }
        }
    }

    /// Reserve disk for a transfer that has not landed yet, alongside every
    /// other transfer still in flight.
    func reserveDownload(token: String, bytes: Int64) throws {
        guard bytes >= 0 else { throw OfflineAudioError.insufficientSpace }
        let others = downloadReservations.filter { $0.key != token }.values.reduce(0, +)
        guard try freeSpace(directory) - others - bytes >= minimumFreeBytes else { throw OfflineAudioError.insufficientSpace }
        downloadReservations[token] = bytes
    }

    func updateDownloadReservation(token: String, remainingBytes: Int64) {
        if let existing = downloadReservations[token] { downloadReservations[token] = min(existing, max(0, remainingBytes)) }
    }

    func releaseDownloadReservation(token: String) { downloadReservations[token] = nil }

    func availableRecords(accountScope: String) throws -> [OfflineAudioRecord] {
        let db = try preparedDatabase()
        return try db.allRecords().filter { $0.descriptor.identity.accountScope == accountScope && $0.state == .complete }
            .compactMap { try availableRecord($0, database: db) }
    }

    /// Same filtering as the whole-library scan, for one song only.
    func availableRecords(accountScope: String, trackID: Int) throws -> [OfflineAudioRecord] {
        let db = try preparedDatabase()
        return try db.records(scope: accountScope, trackID: trackID).filter { $0.state == .complete }
            .compactMap { try availableRecord($0, database: db) }
    }

    func reusableDescriptor(accountScope: String, trackID: Int, quality: String, retainingFor owner: String? = nil) throws -> OfflineAudioDescriptor? {
        let db = try preparedDatabase()
        let rank = AudioQuality.allCases.map(\.rawValue)
        guard let requested = rank.firstIndex(of: quality) else { return nil }
        for record in try db.records(scope: accountScope, trackID: trackID) where record.state == .complete {
            // No source filter: a QQ/unlock download is a real file too, and
            // its quality is labelled conservatively, so the rank check
            // below still prefers a NetEase copy at a higher tier.
            guard (rank.firstIndex(of: record.descriptor.identity.quality) ?? -1) >= requested else { continue }
            if var available = try availableRecord(record, database: db) {
                if let owner { available.retainedBy.insert(owner); try db.save(available) }
                return available.descriptor
            }
        }
        return nil
    }

    /// Background URLSession already owns a whole temporary file. Move it onto
    /// this volume, verify it, then publish it.
    /// Imports a finished transfer. Returns the descriptor the record was
    /// stored under: a provisional descriptor (QQ/unlock URL, no checksum
    /// from its source) is finalized while verifying (see `verify`), so the
    /// caller must retain the returned descriptor, not the provisional one.
    func importDownload(at url: URL, descriptor: OfflineAudioDescriptor) async throws -> OfflineAudioDescriptor {
        try descriptor.validate()
        let db = try preparedDatabase()
        let id = descriptor.identity.id
        guard !importing.contains(id), !validating.contains(id) else { throw OfflineAudioError.busy }
        importing.insert(id)
        defer { importing.remove(id) }
        var record: OfflineAudioRecord
        if let existing = try db.record(id: id) {
            guard existing.descriptor == descriptor else { throw OfflineAudioError.changedResource }
            // Removed while it plays: the file goes when playback lets go of it,
            // and this copy has to wait for that.
            guard existing.state != .deleting else { throw OfflineAudioError.busy }
            if existing.state == .complete { return existing.descriptor }
            record = existing
        } else {
            record = OfflineAudioRecord(descriptor: descriptor)
        }
        try makeDirectory(stagingURL(record).deletingLastPathComponent())
        try makeDirectory(audioURL(record).deletingLastPathComponent())
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == descriptor.byteCount else {
            throw OfflineAudioError.incomplete
        }
        // Whatever an earlier attempt left behind is replaced by this file.
        try removeFiles(record)
        try FileManager.default.moveItem(at: url, to: stagingURL(record))
        record.state = .verifying
        try db.save(record)
        return try await verify(record, database: db)
    }

    /// 04-P2-9: the staged file's own duration, read from its container
    /// header (`AVAudioFile.length` / sample rate — no second full
    /// decode; the validator already decoded every frame). The
    /// descriptor's duration is only a probe value from the source and
    /// can be wrong for VBR files; the stored descriptor must carry the
    /// file's real length. Nil when the header cannot be read, in which
    /// case the caller keeps the probe value rather than failing a file
    /// the validator already accepted.
    private static func measuredDuration(of url: URL) -> TimeInterval? {
        guard let audio = try? AVAudioFile(forReading: url),
              audio.processingFormat.sampleRate > 0 else { return nil }
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        guard duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    /// Verifies a staged download and publishes it. Returns the descriptor
    /// the record was stored under (a provisional descriptor is finalized
    /// with the checksum computed while verifying, which re-keys the
    /// record — the old provisional row is removed).
    private func verify(_ candidate: OfflineAudioRecord, database db: OfflineAudioDatabase) async throws -> OfflineAudioDescriptor {
        var record = candidate
        let id = record.id
        validating.insert(id)
        defer { validating.remove(id) }
        let staging = stagingURL(record)
        do {
            let checksum = try await validateAudio(staging, record.descriptor)
            // Removal while verifying wins: the file is deleted, not published.
            guard let current = try db.record(id: id), current.state == .verifying else { throw CancellationError() }
            // 04-P2-9: the validator accepted this file (size, MD5, full
            // decode); correct the descriptor's probe duration to the
            // file's measured length before it is stored, so the stored
            // descriptor agrees with the file. `finalized` only swaps the
            // checksum — duration is fixed here, at the finalization point.
            let measured = Self.measuredDuration(of: staging)
            if record.descriptor.identity.md5Provisional {
                var finalized = record.descriptor.finalized(checksum: checksum)
                if let measured, abs(measured - finalized.duration) > 0.001 {
                    finalized = OfflineAudioDescriptor(identity: finalized.identity, byteCount: finalized.byteCount,
                                                       duration: measured)
                }
                var published = OfflineAudioRecord(descriptor: finalized)
                published.retainedBy = current.retainedBy
                published.lastPlayed = current.lastPlayed
                // Another job may already have finalized the same file
                // (same unlock URL, different requested quality): keep its
                // retention, or the first job's owner would lose the file.
                if let existing = try db.record(id: finalized.identity.id) {
                    published.retainedBy.formUnion(existing.retainedBy)
                    if let played = existing.lastPlayed,
                       (published.lastPlayed ?? .distantPast) < played {
                        published.lastPlayed = played
                    }
                }
                // Re-key the row first, while the file is still staged: a
                // failure below leaves a .verifying row (recovered on next
                // launch), never a .complete row without a file or a file
                // without a row.
                try db.remove(id: id)
                try db.save(published)
                try await publishStagedFile(staging: staging, final: audioURL(published),
                                            descriptor: published.descriptor)
                try protect(audioURL(published))
                published.state = .complete
                published.verifiedModificationDate = try audioURL(published).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                try db.save(published)
                return finalized
            }
            record = current
            // 04-P2-9: same correction as the finalized branch above — a
            // non-provisional descriptor can carry the same wrong probe
            // duration (VBR MP3 with a real MD5), and its row is stored
            // below. Duration is not part of the record id, so this does
            // not re-key the row.
            if let measured, abs(measured - record.descriptor.duration) > 0.001 {
                record = OfflineAudioRecord(descriptor: OfflineAudioDescriptor(identity: record.descriptor.identity,
                                                                               byteCount: record.descriptor.byteCount,
                                                                               duration: measured),
                                            state: record.state, retainedBy: record.retainedBy,
                                            lastPlayed: record.lastPlayed,
                                            verifiedModificationDate: record.verifiedModificationDate)
            }
            try await publishStagedFile(staging: staging, final: audioURL(record),
                                        descriptor: record.descriptor)
            try protect(audioURL(record))
            record.state = .complete
            record.verifiedModificationDate = try audioURL(record).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            try db.save(record)
            return record.descriptor
        } catch {
            // 03-F14: only the staging file this attempt handled is
            // removed. The old code deleted both staging and audio for
            // the (old) record id, which — when the finalized id matched
            // the provisional one, or a previous job had already
            // published the same file — deleted a verified good file and
            // left the record `.missing`.
            try? FileManager.default.removeItem(at: staging)
            guard let current = try db.record(id: id) else { throw error }
            record = current
            if record.retainedBy.isEmpty || record.state == .deleting {
                try db.remove(id: id)
            } else {
                // The download still wants this song; only its file is gone.
                record.state = .missing
                try db.save(record)
            }
            throw error
        }
    }

    func acquire(accountScope: String, trackID: Int, preferredQuality: String,
                 allowLowerQuality: Bool = true) throws -> OfflinePlaybackLease? {
        let db = try preparedDatabase()
        let records = try playbackRecords(accountScope: accountScope, trackID: trackID, preferredQuality: preferredQuality)
        let qualities = AudioQuality.allCases.map(\.rawValue)
        for candidate in records {
            if !allowLowerQuality {
                guard let requested = qualities.firstIndex(of: preferredQuality),
                      let stored = qualities.firstIndex(of: candidate.descriptor.identity.quality), stored >= requested else { continue }
            }
            guard var record = try availableRecord(candidate, database: db) else { continue }
            record.lastPlayed = Date()
            try db.save(record)
            let token = UUID()
            leases[token] = record.id
            return OfflinePlaybackLease(token: token, descriptor: record.descriptor, url: audioURL(record))
        }
        return nil
    }

    func availableDescriptor(accountScope: String, trackID: Int, preferredQuality: String) throws -> OfflineAudioDescriptor? {
        let db = try preparedDatabase()
        for candidate in try playbackRecords(accountScope: accountScope, trackID: trackID, preferredQuality: preferredQuality) {
            if let record = try availableRecord(candidate, database: db) { return record.descriptor }
        }
        return nil
    }

    private func playbackRecords(accountScope: String, trackID: Int, preferredQuality: String) throws -> [OfflineAudioRecord] {
        try preparedDatabase().records(scope: accountScope, trackID: trackID)
            // No source filter: a QQ/unlock download is a real file, and its
            // quality is labelled conservatively, so the sort below still
            // prefers a NetEase copy at the requested (or a higher) tier.
            .filter { $0.state == .complete }
            .sorted {
                let qualities = AudioQuality.allCases.map(\.rawValue)
                let lhs = $0.descriptor.identity.quality, rhs = $1.descriptor.identity.quality
                if (lhs == preferredQuality) != (rhs == preferredQuality) { return lhs == preferredQuality }
                return (qualities.firstIndex(of: lhs) ?? -1) > (qualities.firstIndex(of: rhs) ?? -1)
            }
    }

    /// Completed assets are checked lazily here, so a file edited or truncated
    /// behind the app's back never plays; a full library rehash is unnecessary.
    private func availableRecord(_ candidate: OfflineAudioRecord, database db: OfflineAudioDatabase) throws -> OfflineAudioRecord? {
        var record = candidate
        let url = audioURL(record)
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        do {
            guard values?.fileSize.map(Int64.init) == record.descriptor.byteCount else { throw OfflineAudioError.incomplete }
            if record.verifiedModificationDate == nil || values?.contentModificationDate != record.verifiedModificationDate {
                try OfflineAudioValidator.validate(url: url, descriptor: record.descriptor)
                record.verifiedModificationDate = values?.contentModificationDate
                try db.save(record)
            }
            return record
        } catch {
            record.state = .missing
            try db.save(record)
            if !leases.values.contains(record.id) { try removeFiles(record) }
            return nil
        }
    }

    /// A file removed while it was playing is deleted once its last lease ends.
    func release(_ lease: OfflinePlaybackLease) throws {
        guard let id = leases.removeValue(forKey: lease.token), !leases.values.contains(id),
              let record = try preparedDatabase().record(id: id), record.state == .deleting else { return }
        try removeFiles(record)
        try preparedDatabase().remove(id: id)
    }

    func retain(id: String, owner: String) throws {
        let db = try preparedDatabase()
        guard !owner.isEmpty, var record = try db.record(id: id), record.state == .complete else { throw OfflineAudioError.unavailable }
        record.retainedBy.insert(owner)
        try db.save(record)
    }

    /// Dropping the last owner deletes the file: nothing keeps audio that no
    /// download refers to any more.
    func removeRetention(id: String, owner: String) throws {
        let db = try preparedDatabase()
        guard var record = try db.record(id: id) else { return }
        record.retainedBy.remove(owner)
        try db.save(record)
        if record.retainedBy.isEmpty { try remove(id: id) }
    }

    /// Deletion intent is durable. A verification still running cannot
    /// resurrect the entry.
    func remove(id: String) throws {
        let db = try preparedDatabase()
        guard var record = try db.record(id: id) else { return }
        guard record.retainedBy.isEmpty else { throw OfflineAudioError.retained }
        record.state = .deleting
        try db.save(record)
        guard !leases.values.contains(id), !validating.contains(id), !importing.contains(id) else { return }
        try removeFiles(record)
        try db.remove(id: id)
    }

    /// Explicit removal from the device clears all download owners for the
    /// selected songs. Commit deletion intent once before touching their files.
    func removeDownloads(trackIDs: Set<Int>, accountScope: String) throws {
        let db = try preparedDatabase()
        var records = try db.allRecords().filter {
            $0.descriptor.identity.accountScope == accountScope && trackIDs.contains($0.descriptor.identity.trackID)
        }
        try db.transaction {
            for i in records.indices {
                records[i].retainedBy.removeAll()
                records[i].state = .deleting
                try db.save(records[i])
            }
        }
        var removed: [String] = []
        var failure: Error?
        for record in records {
            guard !leases.values.contains(record.id), !validating.contains(record.id), !importing.contains(record.id) else { continue }
            do { try removeFiles(record); removed.append(record.id) }
            catch { failure = error }
        }
        try db.transaction { for id in removed { try db.remove(id: id) } }
        if let failure { throw failure }
    }

    /// One-time migration (Phase 2): re-keys every record stored under an
    /// account scope to the device scope, so downloads survive an account
    /// switch. The identity id hashes the scope, so a re-key moves the
    /// audio file to its new path; the same song downloaded under two
    /// accounts merges into one file, keeping the union of owners.
    /// Returns the old → new asset-id map, for the download catalog's job
    /// descriptors. Records mid-flight (leased, importing, verifying) or
    /// marked for deletion are left alone — the next launch retries them.
    func adoptScope(_ target: String) throws -> [String: String] {
        let db = try preparedDatabase()
        var moved: [String: String] = [:]
        for record in try db.allRecords() where record.descriptor.identity.accountScope != target {
            guard record.state != .deleting, record.state != .partial,
                  !leases.values.contains(record.id), !importing.contains(record.id), !validating.contains(record.id) else { continue }
            let old = record.descriptor.identity
            var identity = OfflineAudioIdentity(accountScope: target, trackID: old.trackID, source: old.source,
                                                quality: old.quality, format: old.format, contentMD5: old.contentMD5)
            identity.md5Provisional = old.md5Provisional
            var adopted = OfflineAudioRecord(descriptor: .init(identity: identity, byteCount: record.descriptor.byteCount,
                                                               duration: record.descriptor.duration))
            adopted.state = record.state
            adopted.retainedBy = record.retainedBy
            adopted.lastPlayed = record.lastPlayed
            adopted.verifiedModificationDate = record.verifiedModificationDate
            if var existing = try db.record(id: adopted.id) {
                // The same song downloaded under two accounts: keep one file.
                existing.retainedBy.formUnion(record.retainedBy)
                existing.lastPlayed = [existing.lastPlayed, record.lastPlayed].compactMap { $0 }.max()
                if existing.state != .complete, record.state == .complete, existing.descriptor == adopted.descriptor {
                    try removeFiles(existing)
                    try moveFiles(from: record, to: adopted)
                    existing.state = .complete
                    existing.verifiedModificationDate = adopted.verifiedModificationDate
                } else {
                    try removeFiles(record)
                }
                try db.transaction { try db.save(existing); try db.remove(id: record.id) }
            } else {
                try moveFiles(from: record, to: adopted)
                try db.transaction { try db.save(adopted); try db.remove(id: record.id) }
            }
            moved[record.id] = adopted.id
        }
        return moved
    }

    private func moveFiles(from source: OfflineAudioRecord, to destination: OfflineAudioRecord) throws {
        for (from, to) in [(audioURL(source), audioURL(destination)), (stagingURL(source), stagingURL(destination))]
        where FileManager.default.fileExists(atPath: from.path) {
            try makeDirectory(to.deletingLastPathComponent())
            if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
            try FileManager.default.moveItem(at: from, to: to)
        }
    }

    /// Audio no download owns. Earlier builds kept such files as a playback
    /// cache; they go once the download catalog has claimed what it recognises.
    /// `keeping` names assets a job still refers to, retained or not.
    func removeUnretained(keeping: Set<String> = []) throws {
        for record in try preparedDatabase().allRecords()
        where record.retainedBy.isEmpty && record.state != .deleting && !keeping.contains(record.id) {
            guard !importing.contains(record.id), !validating.contains(record.id) else { continue }
            try remove(id: record.id)
        }
    }

    /// Row-by-row fallback when the whole-library scan fails: ids come from
    /// the index alone (no payload decode), so one unreadable row cannot
    /// take the rest of the library down. A row that still fails to decode
    /// is skipped by `record(id:)`'s per-row tolerance and left quarantined.
    private func rescueRecords(database db: OfflineAudioDatabase) throws -> [OfflineAudioRecord] {
        var rescued: [OfflineAudioRecord] = []
        for id in try db.recordIDs() {
            if let record = try? db.record(id: id) { rescued.append(record) }
        }
        return rescued
    }

    private func preparedDatabase() throws -> OfflineAudioDatabase {
        if let database { return database }
        try makeDirectory(directory)
        let db = try OfflineAudioDatabase(url: directory.appendingPathComponent("index.sqlite"))
        // Recover interrupted verifications and discard deletion tombstones.
        // A whole-library scan that fails at the SQLite level must not take
        // the offline library down with it: fall back to rescuing one row
        // at a time by id. (A per-row decode failure no longer throws at
        // all — see OfflineAudioDatabase.records — so reaching the fallback
        // means the scan itself failed.)
        let scannedRecords: [OfflineAudioRecord]
        do {
            scannedRecords = try db.allRecords()
        } catch {
            Self.log.error("Offline index: full scan failed (\(error.localizedDescription, privacy: .public)); rescuing rows one by one")
            scannedRecords = try rescueRecords(database: db)
        }
        for var record in scannedRecords {
            switch record.state {
            case .deleting:
                try removeFiles(record)
                try db.remove(id: record.id)
            case .verifying:
                let final = audioURL(record)
                let candidate = FileManager.default.fileExists(atPath: final.path) ? final : stagingURL(record)
                do {
                    try OfflineAudioValidator.validate(url: candidate, descriptor: record.descriptor)
                    // 03-F14: when the candidate is the staging file and
                    // a final file is already in place, the old bare
                    // `moveItem` threw and the `catch` below deleted the
                    // good final file. Reuse-or-replace instead.
                    if candidate != final { try publishStagedFileSync(staging: candidate, final: final, descriptor: record.descriptor) }
                    try protect(final)
                    record.state = .complete
                    record.verifiedModificationDate = try final.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    try db.save(record)
                } catch {
                    // 03-F14: only the candidate file that failed
                    // validation is removed. The old `removeFiles(record)`
                    // deleted staging and audio alike, so a good final
                    // file sitting next to a bad staging file was lost.
                    try? FileManager.default.removeItem(at: candidate)
                    if record.retainedBy.isEmpty { try db.remove(id: record.id) }
                    else {
                        record.state = .missing
                        try db.save(record)
                    }
                }
            case .partial:
                // Streamed partial files from earlier builds are never resumed.
                try removeFiles(record)
                if record.retainedBy.isEmpty { try db.remove(id: record.id) }
                else {
                    record.state = .missing
                    try db.save(record)
                }
            case .complete, .missing:
                break
            }
        }
        try removeOrphans(database: db)
        database = db
        return db
    }

    private func removeOrphans(database: OfflineAudioDatabase) throws {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                         options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in files {
            guard ["audio", "staging"].contains(url.deletingLastPathComponent().lastPathComponent),
                  (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            let id = url.deletingPathExtension().lastPathComponent
            guard id.count == 64, id.allSatisfy({ $0.isASCII && $0.isHexDigit }), try database.record(id: id) == nil else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }

    private func audioURL(_ record: OfflineAudioRecord) -> URL {
        directory.appendingPathComponent(record.descriptor.identity.scopeDirectory)
            .appendingPathComponent("audio/\(record.id).\(record.descriptor.identity.format.rawValue)")
    }

    private func stagingURL(_ record: OfflineAudioRecord) -> URL {
        directory.appendingPathComponent(record.descriptor.identity.scopeDirectory)
            .appendingPathComponent("staging/\(record.id).\(record.descriptor.identity.format.rawValue)")
    }

    /// Publish a staged file, reusing a finished file that is already in
    /// place (03-F14). Two jobs can finalize the same content — the second
    /// `moveItem` used to throw "file exists" and the `catch` below then
    /// deleted the good file. Now: if the final file exists, validate it;
    /// a valid one is adopted (staging dropped), an invalid one is
    /// removed and the staged file takes its place. Cancellation is
    /// never treated as "final is bad".
    private func publishStagedFile(staging: URL, final: URL, descriptor: OfflineAudioDescriptor) async throws {
        if FileManager.default.fileExists(atPath: final.path) {
            do {
                _ = try await validateAudio(final, descriptor)
                try? FileManager.default.removeItem(at: staging)
                return
            } catch {
                if error is CancellationError { throw error }
                try? FileManager.default.removeItem(at: final)
            }
        }
        try FileManager.default.moveItem(at: staging, to: final)
    }

    /// Synchronous twin of `publishStagedFile`, for startup recovery
    /// (`preparedDatabase` is not async): same reuse-or-replace rule,
    /// validated with `OfflineAudioValidator` directly.
    private func publishStagedFileSync(staging: URL, final: URL, descriptor: OfflineAudioDescriptor) throws {
        if FileManager.default.fileExists(atPath: final.path) {
            do {
                try OfflineAudioValidator.validate(url: final, descriptor: descriptor)
                try? FileManager.default.removeItem(at: staging)
                return
            } catch {
                try? FileManager.default.removeItem(at: final)
            }
        }
        try FileManager.default.moveItem(at: staging, to: final)
    }

    private func removeFiles(_ record: OfflineAudioRecord) throws {
        for url in [stagingURL(record), audioURL(record)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try protect(url)
    }

    private func protect(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}
