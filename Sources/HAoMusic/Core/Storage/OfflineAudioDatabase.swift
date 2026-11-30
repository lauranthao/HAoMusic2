import Foundation
import os
import SQLite3

/// Used exclusively on OfflineStore's actor. The payload is versioned by the
/// database schema; indexed identity fields keep local playback lookups small.
final class OfflineAudioDatabase {
    /// Payload envelope version. Rows written before the envelope existed
    /// decode as bare `OfflineAudioRecord`s and are migrated to this form
    /// on read (see `records(sql:values:)`); a row stamped with a newer
    /// version is quarantined, never guessed at.
    private static let currentPayloadSchemaVersion = 1
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "offline-index")
    private var handle: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Envelope stored in `assets.payload`: the schema version travels with
    /// the row, so a future build can migrate field-by-field instead of
    /// relying on the whole-database `user_version` (which can only reject
    /// the entire index). `schemaVersion` defaults to 1, so an envelope
    /// written without the field still decodes.
    private struct StoredOfflineAudioRecord: Codable {
        var schemaVersion: Int = 1
        var record: OfflineAudioRecord
    }

    init(url: URL) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open offline index"
            sqlite3_close(handle)
            handle = nil
            throw OfflineAudioError.database(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        let version = try statement("PRAGMA user_version") { statement -> Int32 in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure() }
            return sqlite3_column_int(statement, 0)
        }
        guard version <= 1 else { throw OfflineAudioError.database("Unsupported offline index version") }
        try execute("CREATE TABLE IF NOT EXISTS assets (id TEXT PRIMARY KEY, scope TEXT NOT NULL, track_id INTEGER NOT NULL, payload BLOB NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS assets_track ON assets(scope, track_id)")
        try execute("CREATE TABLE IF NOT EXISTS quarantined_assets (id TEXT PRIMARY KEY, payload BLOB NOT NULL, reason TEXT NOT NULL, quarantined_at INTEGER NOT NULL)")
        try execute("PRAGMA user_version=1")
    }

    deinit { sqlite3_close(handle) }

    func save(_ record: OfflineAudioRecord) throws {
        let data = try JSONEncoder().encode(StoredOfflineAudioRecord(schemaVersion: Self.currentPayloadSchemaVersion, record: record))
        try statement("INSERT INTO assets VALUES (?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload") { stmt in
            try bind(record.id, to: stmt, at: 1)
            try bind(record.descriptor.identity.accountScope, to: stmt, at: 2)
            guard sqlite3_bind_int64(stmt, 3, Int64(record.descriptor.identity.trackID)) == SQLITE_OK else { throw failure() }
            let result = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), transient) }
            guard result == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
        }
    }

    func record(id: String) throws -> OfflineAudioRecord? {
        try records(sql: "SELECT id, payload FROM assets WHERE id=?", values: [id]).first
    }

    func records(scope: String, trackID: Int) throws -> [OfflineAudioRecord] {
        try records(sql: "SELECT id, payload FROM assets WHERE scope=? AND track_id=?", values: [scope, String(trackID)])
    }

    func allRecords() throws -> [OfflineAudioRecord] {
        try records(sql: "SELECT id, payload FROM assets", values: [])
    }

    /// Row ids without decoding any payload: the rescue path for a failed
    /// whole-library scan (see `OfflineStore.preparedDatabase`).
    func recordIDs() throws -> [String] {
        try statement("SELECT id FROM assets") { stmt in
            var ids: [String] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return ids }
                guard result == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { throw failure() }
                ids.append(text.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) })
            }
        }
    }

    func remove(id: String) throws {
        try statement("DELETE FROM assets WHERE id=?") { stmt in
            try bind(id, to: stmt, at: 1)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func records(sql: String, values: [String]) throws -> [OfflineAudioRecord] {
        // One bad row must never fail the whole read: decode each row on its
        // own, quarantine the ones that do not decode (and drop the bad row
        // from the index so the next launch does not quarantine it again),
        // and migrate pre-envelope rows into the envelope form. The SELECT
        // statement is finalized before any of that runs, so the
        // quarantine/migration writes below use separate statements.
        // Callers keep the old contract — this still throws only on SQLite
        // failures, and still returns the decodable rows — so no caller
        // changes are needed.
        var rows: [OfflineAudioRecord] = []
        var badRows: [(id: String, payload: Data, reason: String)] = []
        var legacyRows: [OfflineAudioRecord] = []
        try statement(sql) { stmt in
            for (index, value) in values.enumerated() { try bind(value, to: stmt, at: Int32(index + 1)) }
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return }
                guard result == SQLITE_ROW, let idText = sqlite3_column_text(stmt, 0),
                      let bytes = sqlite3_column_blob(stmt, 1) else { throw failure() }
                let id = idText.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
                if let stored = try? JSONDecoder().decode(StoredOfflineAudioRecord.self, from: data) {
                    guard stored.schemaVersion <= Self.currentPayloadSchemaVersion else {
                        badRows.append((id: id, payload: data, reason: "unsupported payload schemaVersion \(stored.schemaVersion)"))
                        continue
                    }
                    rows.append(stored.record)
                    continue
                }
                if let record = try? JSONDecoder().decode(OfflineAudioRecord.self, from: data) {
                    // Written before the payload envelope existed: same
                    // shape as schema version 1, re-saved below in the new
                    // envelope form.
                    rows.append(record)
                    legacyRows.append(record)
                    continue
                }
                badRows.append((id: id, payload: data, reason: "payload does not decode as OfflineAudioRecord"))
            }
        }
        for bad in badRows {
            Self.log.error("Offline index: skipping unreadable row \(bad.id, privacy: .public): \(bad.reason, privacy: .public)")
            do {
                try quarantine(id: bad.id, payload: bad.payload, reason: bad.reason)
                try remove(id: bad.id)
            } catch {
                Self.log.error("Offline index: could not quarantine row \(bad.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        for record in legacyRows {
            do {
                try save(record)
            } catch {
                Self.log.error("Offline index: could not migrate legacy row \(record.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return rows
    }

    /// Keeps one copy of an unreadable row's payload for diagnosis. The bad
    /// row itself is removed by the caller, so the next launch does not
    /// quarantine the same row again.
    private func quarantine(id: String, payload: Data, reason: String) throws {
        try statement("INSERT INTO quarantined_assets VALUES (?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload, reason=excluded.reason, quarantined_at=excluded.quarantined_at") { stmt in
            try bind(id, to: stmt, at: 1)
            let result = payload.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), transient) }
            guard result == SQLITE_OK else { throw failure() }
            try bind(reason, to: stmt, at: 3)
            guard sqlite3_bind_int64(stmt, 4, Int64(Date().timeIntervalSince1970)) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func bind(_ text: String, to statement: OpaquePointer, at index: Int32) throws {
        guard sqlite3_bind_text(statement, index, text, -1, transient) == SQLITE_OK else { throw failure() }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else { throw failure() }
        defer { sqlite3_finalize(pointer) }
        return try body(pointer)
    }

    private func failure() -> OfflineAudioError {
        .database(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Offline index is closed")
    }
}
