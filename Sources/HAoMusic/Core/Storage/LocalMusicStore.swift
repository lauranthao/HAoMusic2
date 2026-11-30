import AVFoundation
import Combine
import CryptoKit
import Foundation

/// One imported local audio file: the index record stored in `index.json`.
struct LocalMusicEntry: Codable, Hashable, Identifiable {
    var id: Int               // Sequential negative id: -1, -2, ...
    var fileName: String      // Actual file name under Documents/LocalMusic
    var fileSize: Int         // Dedup key together with fileName; 0 means unknown
    /// MD5 of the file bytes, filled in at import time. The dedup key that
    /// survives a rename; nil for entries written before hashing existed
    /// (adopted Files drops, old indexes), which still dedup by name+size.
    /// `var` with a default, so old `index.json` files without this key
    /// still decode (optional) and existing memberwise call sites keep
    /// working without passing it.
    var contentMD5: String? = nil
    var title: String         // Tag title, file name fallback when unread
    var artist: String        // Empty when unread
    var album: String         // Empty when unread
    var durationMS: Int       // 0 means not read yet
    var dateAdded: Date

    var track: Track {
        Track(localID: id, name: title, artist: artist, album: album, durationMS: durationMS)
    }

    var displayArtist: String { artist.isEmpty ? "未知歌手" : artist }
    var displayAlbum: String { album.isEmpty ? "未知专辑" : album }
}

/// Result of one `importFiles` call. Failures always name the file and the
/// real reason (extension, or the underlying error text).
struct ImportResult {
    var imported: Int = 0
    var duplicates: Int = 0
    /// Display names of the files skipped as duplicates, in import order,
    /// so the report can name them instead of only giving a count.
    var duplicateNames: [String] = []
    var unsupported: [String] = []
    var unreadable: [String] = []
}

/// One recent-play record for a local track, kept in `recent.json`.
private struct RecentPlayRecord: Codable {
    var trackID: Int
    var lastPlayedAt: Date
}

/// Duration and tags read from one audio file.
private struct FileMetadata {
    var title: String?
    var artist: String?
    var album: String?
    var durationMS: Int
}

private enum LocalMusicImportOutcome {
    case imported
    case duplicate(String)
    case unsupported(String)
    case unreadable(String)
    /// The running import was cancelled (timeout path included): the
    /// current destination was removed and the batch stops here.
    case cancelled
}

/// Local music library: audio files in Documents/LocalMusic, indexed by
/// `index.json` next to them. Import only copies files in; duration and
/// tags are filled in afterwards in the background, never blocking import.
@MainActor
final class LocalMusicStore: ObservableObject {
    static let shared = LocalMusicStore()

    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "aac", "m4b", "mp4", "flac",
        "wav", "aiff", "aif", "aifc", "caf", "amr",
    ]

    private static let copyTimeoutSeconds: UInt64 = 180
    private static let downloadWaitSeconds = 90
    private static let metadataTimeoutSeconds: UInt64 = 10
    private static let recentLimit = 100

    nonisolated static var localMusicDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("LocalMusic", isDirectory: true)
    }

    @Published private(set) var entries: [LocalMusicEntry] = []
    @Published private(set) var importProgress: (done: Int, total: Int)?

    private var recentRecords: [RecentPlayRecord] = []

    /// Destination file names currently being copied in. `reconcile()`
    /// skips these, so a half-written file is never adopted as a song.
    private var importingFileNames: Set<String> = []
    /// Adopted entries (Files-app drops, copy leftovers) that still have to
    /// pass the `AVURLAsset` duration check in `validateAdoptedEntries()`.
    private var pendingValidationIDs: Set<Int> = []
    /// Files proven unreadable, by "fileName#fileSize". They stay out of the
    /// library until replaced by a file with a different size.
    private var damagedFileKeys: Set<String> = []
    /// Metadata failures per entry in this launch; caps automatic retries.
    private var metadataFailureCounts: [Int: Int] = [:]
    /// The background validation/retry work kicked off by `refresh()`; a new
    /// refresh cancels the previous one instead of stacking retries.
    private var backgroundRefreshTask: Task<Void, Never>?

    /// Files whose delete failed (still in the index, kept on purpose):
    /// retried on the next launch, so a failed delete cannot silently
    /// resurrect the song later. Persisted by file name.
    private var pendingDeletionFileNames: Set<String> = []
    /// Import generation: bumped when the user clears the whole library
    /// while an import is running. An `importOne` that finishes after the
    /// bump drops its copy instead of writing the cleared song back.
    private var importGeneration = 0

    private static let metadataRetryLimit = 3
    private static let metadataRetryBatchSize = 5
    private static let damagedFilesDefaultsKey = "LocalMusicDamagedFiles"
    private static let pendingDeletionDefaultsKey = "LocalMusicPendingDeletion"
    private static let nextIDDefaultsKey = "LocalMusicNextID"

    private var directory: URL { Self.localMusicDirectory }
    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var backupURL: URL { directory.appendingPathComponent("index.json.bak") }
    private var recentURL: URL { directory.appendingPathComponent("recent.json") }

    init() {
        try? FileManager.default.createDirectory(
            at: Self.localMusicDirectory, withIntermediateDirectories: true)
        // Local audio is user content the Files app must still see, but it
        // must not ride along in iCloud backups (same treatment as the
        // download side: excluded from backup, readable after first unlock).
        try? DownloadFileProtection.protect(Self.localMusicDirectory)
        loadDamagedFileKeys()
        loadPendingDeletionFileNames()
        loadIndex()
        loadRecent()
        retryPendingDeletions()
        Task {
            await self.fillMissingMetadata()
            await self.validateAdoptedEntries()
        }
    }

    // MARK: - Derived library

    /// All local tracks, newest added first.
    var tracks: [Track] { entries.map(\.track) }

    /// Grouped by album; empty album goes under "未知专辑". Within a group
    /// newest first; groups ordered by their newest track, newest first.
    var albums: [(name: String, tracks: [Track])] {
        grouped(by: { $0.displayAlbum })
    }

    /// Grouped by artist; empty artist goes under "未知歌手". Same ordering
    /// as `albums`.
    var artists: [(name: String, tracks: [Track])] {
        grouped(by: { $0.displayArtist })
    }

    /// Local tracks by last played time, newest first.
    var recentlyPlayed: [Track] {
        recentRecords
            .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
            .compactMap { record in entries.first(where: { $0.id == record.trackID })?.track }
    }

    func isLocal(_ id: Int) -> Bool {
        entries.contains(where: { $0.id == id })
    }

    func fileURL(for id: Int) -> URL? {
        guard let entry = entries.first(where: { $0.id == id }) else { return nil }
        let url = directory.appendingPathComponent(entry.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Import

    /// Copies each file into the library. Files appear in the list
    /// immediately under their file name; duration and tags are filled in
    /// afterwards by `fillMetadata`.
    func importFiles(_ urls: [URL]) async -> ImportResult {
        var result = ImportResult()
        importProgress = (done: 0, total: urls.count)
        defer { importProgress = nil }
        let generation = importGeneration
        for url in urls {
            if Task.isCancelled || generation != importGeneration { break }
            switch await importOne(url, generation: generation) {
            case .imported: result.imported += 1
            case .duplicate(let name):
                result.duplicates += 1
                result.duplicateNames.append(name)
            case .unsupported(let reason): result.unsupported.append(reason)
            case .unreadable(let reason): result.unreadable.append(reason)
            case .cancelled:
                // Batch stops here; the partial result stands and the
                // current destination was already removed by the copy layer.
                return result
            }
            importProgress = (
                done: result.imported + result.duplicates
                    + result.unsupported.count + result.unreadable.count,
                total: urls.count
            )
        }
        return result
    }

    /// Invalidates the running import batch, if any: files that finish
    /// copying afterwards drop their copy instead of appending an entry.
    /// Called by "clear all" before deleting, so a still-running import
    /// cannot write the just-cleared songs back into the library.
    func cancelImport() {
        importGeneration += 1
    }

    private func importOne(_ url: URL, generation: Int) async -> LocalMusicImportOutcome {
        let rawName = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let ext = url.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            let shown = ext.isEmpty ? "无扩展名" : ".\(ext)"
            return .unsupported("\(rawName)：不支持的扩展名 \(shown)")
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if scoped {
            guard await Self.waitForUbiquitousDownloadIfNeeded(url) else {
                if Task.isCancelled { return .cancelled }
                return .unreadable("\(rawName)：iCloud 文件 90 秒内未下载完，请联网后重试")
            }
        }

        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        // Name+size alone cannot prove sameness: a different song with the
        // same name and size would be swallowed, and the same song under a
        // new name would slip through. When a name+size candidate exists
        // and it carries a content hash, verify the bytes before deciding;
        // a hash mismatch means "different song", so the copy proceeds and
        // `uniqueFileName` renames it. A candidate without a hash (legacy
        // entry) keeps the old conservative answer: duplicate.
        if size != 0,
           let existing = entries.first(where: { $0.fileName == rawName && $0.fileSize == size }) {
            if let existingHash = existing.contentMD5 {
                if let sourceHash = await Self.md5(of: url), sourceHash != existingHash {
                    // Different content: fall through to copy.
                } else {
                    return .duplicate(rawName)
                }
            } else {
                return .duplicate(rawName)
            }
        }

        let destName = uniqueFileName(rawName)
        let dest = directory.appendingPathComponent(destName)
        importingFileNames.insert(destName)
        defer { importingFileNames.remove(destName) }
        do {
            try await Self.copyWithTimeout(from: url, to: dest)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .unreadable("\(rawName)：\(error.localizedDescription)")
        }

        // The copy reported success, but only trust it after checking the
        // destination actually exists and is complete; a timeout race or a
        // truncated source must never be reported as imported.
        let destSize = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard FileManager.default.fileExists(atPath: dest.path),
              destSize > 0,
              size == 0 || destSize == size else {
            try? FileManager.default.removeItem(at: dest)
            return .unreadable("\(rawName)：拷贝后文件不完整，请重试")
        }
        // The library was cleared while this file was copying: drop the
        // copy instead of writing the cleared song back.
        guard generation == importGeneration else {
            try? FileManager.default.removeItem(at: dest)
            return .cancelled
        }
        // Content-hash dedup, the gate the pre-copy name+size check cannot
        // be: a renamed copy of an already-imported song, and a source that
        // reported size 0 (so the pre-copy check was bypassed), are both
        // caught here by the bytes themselves.
        let destHash = await Self.md5(of: dest)
        if let destHash, entries.contains(where: { $0.contentMD5 == destHash }) {
            try? FileManager.default.removeItem(at: dest)
            return .duplicate(rawName)
        }
        try? DownloadFileProtection.protect(dest)
        let entry = LocalMusicEntry(
            id: takeNextID(from: entries),
            fileName: destName,
            fileSize: destSize,
            contentMD5: destHash,
            title: dest.deletingPathExtension().lastPathComponent,
            artist: "",
            album: "",
            durationMS: 0,
            dateAdded: Date()
        )
        entries.append(entry)
        entries.sort { $0.dateAdded > $1.dateAdded }
        saveIndex()
        Task { await self.fillMetadata(for: entry.id) }
        return .imported
    }

    // MARK: - Delete / recent plays

    /// Deletes files, index entries, and any recent-play records for the
    /// ids. A track already playing keeps playing on its open handle; the
    /// next track resolves past the deleted id.
    ///
    /// Returns the display names of entries whose file could not be
    /// removed. Those entries stay in the index and the file is recorded
    /// for a retry on the next launch, instead of the old behaviour where
    /// the index was deleted anyway and the surviving file was re-adopted
    /// on restart as a "resurrected" song. A file that is already gone
    /// counts as deleted, not as a failure.
    @discardableResult
    func delete(ids: Set<Int>) -> [String] {
        var failed: [String] = []
        var keptIDs: Set<Int> = []
        for id in ids {
            guard let entry = entries.first(where: { $0.id == id }) else { continue }
            let url = directory.appendingPathComponent(entry.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                failed.append(entry.title)
                keptIDs.insert(id)
                pendingDeletionFileNames.insert(entry.fileName)
            }
        }
        if !failed.isEmpty { persistPendingDeletionFileNames() }
        entries.removeAll { ids.contains($0.id) && !keptIDs.contains($0.id) }
        recentRecords.removeAll { ids.contains($0.trackID) && !keptIDs.contains($0.trackID) }
        saveIndex()
        saveRecent()
        return failed
    }

    /// Retries the files a previous delete could not remove. Runs once at
    /// launch, after the index is loaded: a file that is now deletable (or
    /// already gone) takes its entry with it; a file that still cannot be
    /// removed stays pending for the next launch.
    private func retryPendingDeletions() {
        guard !pendingDeletionFileNames.isEmpty else { return }
        var remaining = pendingDeletionFileNames
        var removedNames: Set<String> = []
        for name in pendingDeletionFileNames {
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                remaining.remove(name)
                removedNames.insert(name)
            } else if (try? FileManager.default.removeItem(at: url)) != nil {
                remaining.remove(name)
                removedNames.insert(name)
            }
        }
        pendingDeletionFileNames = remaining
        persistPendingDeletionFileNames()
        guard !removedNames.isEmpty else { return }
        let removedIDs = Set(entries.filter { removedNames.contains($0.fileName) }.map(\.id))
        entries.removeAll { removedNames.contains($0.fileName) }
        recentRecords.removeAll { removedIDs.contains($0.trackID) }
        saveIndex()
        saveRecent()
    }

    private func loadPendingDeletionFileNames() {
        pendingDeletionFileNames = Set(UserDefaults.standard.stringArray(forKey: Self.pendingDeletionDefaultsKey) ?? [])
    }

    private func persistPendingDeletionFileNames() {
        UserDefaults.standard.set(Array(pendingDeletionFileNames), forKey: Self.pendingDeletionDefaultsKey)
    }

    /// Records a local track as just played. Kept to 100 entries, newest
    /// first, in `recent.json` next to `index.json`.
    func recordPlayed(_ id: Int) {
        guard entries.contains(where: { $0.id == id }) else { return }
        recentRecords.removeAll { $0.trackID == id }
        recentRecords.insert(RecentPlayRecord(trackID: id, lastPlayedAt: Date()), at: 0)
        if recentRecords.count > Self.recentLimit {
            recentRecords = Array(recentRecords.prefix(Self.recentLimit))
        }
        saveRecent()
    }

    // MARK: - Refresh

    /// Re-scans Documents/LocalMusic for files added or removed outside the
    /// app (e.g. dropped in via the Files app while HAo Music was in the
    /// background). Reuses the same reconcile logic as `loadIndex()`, but
    /// starts from the in-memory entries, so an in-progress import is never
    /// dropped and a file still being copied in is skipped until its copy
    /// finishes. Newly adopted files are validated before they are listed
    /// as playable, and zero-duration entries get a capped metadata retry.
    func refresh() {
        reconcile(loaded: entries)
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = Task {
            await self.validateAdoptedEntries()
            await self.retryMissingMetadata()
        }
    }

    // MARK: - Index + reconcile

    private func loadIndex() {
        var loaded: [LocalMusicEntry] = []
        if let data = try? Data(contentsOf: indexURL) {
            if let decoded = try? JSONDecoder().decode([LocalMusicEntry].self, from: data) {
                loaded = decoded
            } else if let backupData = try? Data(contentsOf: backupURL),
                      let backupDecoded = try? JSONDecoder().decode([LocalMusicEntry].self, from: backupData) {
                // The last good index survived in index.json.bak: ids and
                // recent plays keep working, and the corrupt file is kept
                // aside for diagnosis instead of being overwritten.
                loaded = backupDecoded
                quarantineCorruptIndex()
                ToastCenter.shared.show(String(localized: "本地曲库索引损坏，已从备份恢复"))
            } else {
                // No usable backup: quarantine the corrupt file, rebuild
                // from the files on disk, and say so. The rebuild assigns
                // new ids, so the old recent-play records would attach to
                // the wrong songs — drop them instead of keeping stale ids.
                quarantineCorruptIndex()
                recentRecords = []
                try? FileManager.default.removeItem(at: recentURL)
                saveRecent()
                ToastCenter.shared.show(String(localized: "本地曲库索引损坏，已按文件重建，最近播放丢失"))
            }
        }
        reconcile(loaded: loaded)
    }

    /// Moves a corrupt `index.json` aside instead of overwriting it, so the
    /// data is not lost silently.
    private func quarantineCorruptIndex() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = directory.appendingPathComponent("index.json.corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: indexURL, to: dest)
    }

    /// Shared reconcile step for `loadIndex()` (cold start, base = disk
    /// index) and `refresh()` (base = in-memory entries, so an in-progress
    /// import is never dropped). Drops entries whose file is gone and
    /// adopts supported files with no entry (e.g. dropped in via Files).
    /// Adoption is a light validation, not a blind extension check: zero-byte
    /// files (the usual leftover of an interrupted copy) and files already
    /// proven unreadable never enter the library; adopted files still have
    /// to pass the `AVURLAsset` duration check in `validateAdoptedEntries()`.
    private func reconcile(loaded: [LocalMusicEntry]) {
        var result = loaded.filter {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.fileName).path)
        }
        let known = Set(result.map(\.fileName))
        if let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in files
            where Self.supportedExtensions.contains(url.pathExtension.lowercased())
                && !known.contains(url.lastPathComponent)
                && !importingFileNames.contains(url.lastPathComponent) {
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                let fileSize = values?.fileSize ?? 0
                guard fileSize > 0 else { continue }
                guard !damagedFileKeys.contains(
                    Self.damagedKey(fileName: url.lastPathComponent, fileSize: fileSize)) else { continue }
                let entry = LocalMusicEntry(
                    id: takeNextID(from: result),
                    fileName: url.lastPathComponent,
                    fileSize: fileSize,
                    title: url.deletingPathExtension().lastPathComponent,
                    artist: "",
                    album: "",
                    durationMS: 0,
                    dateAdded: values?.creationDate ?? Date()
                )
                result.append(entry)
                pendingValidationIDs.insert(entry.id)
            }
        }
        entries = result.sorted { $0.dateAdded > $1.dateAdded }
        saveIndex()
    }

    private func saveIndex() {
        do {
            // Rotate the last good index aside first, so a failed or
            // half-written index can still be recovered from index.json.bak.
            if FileManager.default.fileExists(atPath: indexURL.path) {
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: indexURL, to: backupURL)
            }
            let data = try JSONEncoder().encode(entries)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            NSLog("LocalMusicStore: failed to save index.json: \(error)")
            ToastCenter.shared.show(String(localized: "本地曲库索引保存失败，重启后可能丢失新导入的歌曲"))
        }
    }

    private func loadRecent() {
        guard let data = try? Data(contentsOf: recentURL),
              let decoded = try? JSONDecoder().decode([RecentPlayRecord].self, from: data) else {
            return
        }
        recentRecords = Array(
            decoded.sorted { $0.lastPlayedAt > $1.lastPlayedAt }.prefix(Self.recentLimit))
    }

    private func saveRecent() {
        try? JSONEncoder().encode(recentRecords).write(to: recentURL, options: .atomic)
    }

    // MARK: - Helpers

    /// Hands out the next local id from a persisted monotonic counter that
    /// only ever decreases. The old derivation (`min(ids) - 1`) reused -1
    /// after the library was emptied, so a new song could inherit a dead
    /// song's id still referenced by recent plays or the persisted player
    /// queue. The counter is seeded from the entries on first use and
    /// clamped below every id already in `list`, so entries written before
    /// the counter existed can never collide with it either.
    private func takeNextID(from list: [LocalMusicEntry]) -> Int {
        let stored = UserDefaults.standard.integer(forKey: Self.nextIDDefaultsKey)
        let floor = (list.map(\.id).min() ?? 0) - 1
        let next = stored == 0 ? floor : min(stored, floor)
        UserDefaults.standard.set(next - 1, forKey: Self.nextIDDefaultsKey)
        return next
    }

    private func uniqueFileName(_ name: String) -> String {
        var candidate = name
        var n = 2
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    /// Groups entries by key. `entries` is already newest-first, so the
    /// first sighting of a group is its newest track and the group order
    /// below is already newest-track-first.
    private func grouped(by key: (LocalMusicEntry) -> String) -> [(name: String, tracks: [Track])] {
        var order: [String] = []
        var map: [String: [LocalMusicEntry]] = [:]
        for entry in entries {
            let name = key(entry)
            if map[name] == nil { order.append(name) }
            map[name, default: []].append(entry)
        }
        return order.map { name in (name: name, tracks: (map[name] ?? []).map(\.track)) }
    }

    // MARK: - Metadata (background fill)

    private func fillMissingMetadata() async {
        let ids = entries.filter { $0.durationMS == 0 }.map(\.id)
        for id in ids {
            await fillMetadata(for: id)
        }
    }

    /// Reads duration and tags for one entry in the background. Each file
    /// gets 10 seconds; a failure is recorded (not silently forgotten) and
    /// retried later by `retryMissingMetadata()`, but never blocks import.
    private func fillMetadata(for id: Int) async {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        let url = directory.appendingPathComponent(entry.fileName)
        guard let meta = await Self.readMetadata(url: url) else {
            metadataFailureCounts[id, default: 0] += 1
            return
        }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var updated = entries[index]
        var changed = false
        if let title = meta.title, !title.isEmpty, title != updated.title {
            updated.title = title
            changed = true
        }
        if let artist = meta.artist, artist != updated.artist {
            updated.artist = artist
            changed = true
        }
        if let album = meta.album, album != updated.album {
            updated.album = album
            changed = true
        }
        if meta.durationMS > 0, meta.durationMS != updated.durationMS {
            updated.durationMS = meta.durationMS
            changed = true
        }
        if changed {
            entries[index] = updated
            saveIndex()
        }
        if updated.durationMS == 0 {
            metadataFailureCounts[id, default: 0] += 1
        } else {
            metadataFailureCounts[id] = 0
        }
    }

    /// One more metadata pass for entries whose duration was never read.
    /// Bounded on purpose: at most `maxCount` entries per call, and an entry
    /// that already failed `metadataRetryLimit` times in this launch is left
    /// alone until the next launch (or a manual retry) — no unbounded
    /// background retry loop. Runs when the local music page is opened
    /// (via `refresh()`) and after a foreground return.
    func retryMissingMetadata(maxCount: Int = LocalMusicStore.metadataRetryBatchSize) async {
        let ids = entries
            .filter { $0.durationMS == 0 }
            .filter { (metadataFailureCounts[$0.id] ?? 0) < Self.metadataRetryLimit }
            .filter { !pendingValidationIDs.contains($0.id) }
            .prefix(maxCount)
            .map(\.id)
        for id in ids {
            if Task.isCancelled { break }
            await fillMetadata(for: id)
        }
    }

    /// Manual retry for one row (the "重新读取信息" entry on a
    /// 0-duration row). The user asked explicitly, so the per-launch
    /// failure cap does not apply here.
    func retryMetadata(for id: Int) async {
        metadataFailureCounts[id] = 0
        await fillMetadata(for: id)
    }

    private nonisolated static func readMetadata(url: URL) async -> FileMetadata? {
        await withTaskGroup(of: FileMetadata?.self) { group in
            group.addTask { await Self.loadMetadata(url: url) }
            group.addTask {
                try? await Task.sleep(nanoseconds: metadataTimeoutSeconds * 1_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private nonisolated static func loadMetadata(url: URL) async -> FileMetadata? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              let items = try? await asset.load(.commonMetadata) else { return nil }
        func value(_ identifier: AVMetadataIdentifier) -> String? {
            let found = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier)
            guard let string = found.first?.stringValue, !string.isEmpty else { return nil }
            return string
        }
        let seconds = duration.seconds
        return FileMetadata(
            title: value(.commonIdentifierTitle),
            artist: value(.commonIdentifierArtist),
            album: value(.commonIdentifierAlbumName),
            durationMS: seconds.isFinite && seconds > 0 ? Int(seconds * 1000) : 0
        )
    }

    // MARK: - Adopted-file validation

    /// Checks the files `reconcile()` just adopted (Files-app drops,
    /// leftovers of an interrupted copy) with a real `AVURLAsset` duration
    /// probe. A file AVFoundation cannot read a duration from — even after
    /// a full 10-second attempt — is a truncated or damaged leftover, not a
    /// song: it is removed from the library and remembered by name + size,
    /// so the next launch does not adopt it again. The file itself is left
    /// on disk; replacing it with a good file (different size) re-adopts it.
    /// Imported files never go through this: their copy was already verified
    /// in `importOne`, and a metadata failure there is retried, not fatal.
    private func validateAdoptedEntries() async {
        guard !pendingValidationIDs.isEmpty else { return }
        let ids = Array(pendingValidationIDs)
        var removedNames: [String] = []
        for id in ids {
            if Task.isCancelled { break }
            pendingValidationIDs.remove(id)
            guard let entry = entries.first(where: { $0.id == id }) else { continue }
            let url = directory.appendingPathComponent(entry.fileName)
            if await Self.probeDurationMS(url: url) != nil {
                await fillMetadata(for: id)
                continue
            }
            entries.removeAll { $0.id == id }
            damagedFileKeys.insert(Self.damagedKey(fileName: entry.fileName, fileSize: entry.fileSize))
            removedNames.append(entry.fileName)
        }
        if !removedNames.isEmpty {
            persistDamagedFileKeys()
            saveIndex()
            ToastCenter.shared.show("\(removedNames.count) 首损坏文件未加入曲库")
        }
    }

    /// Duration-only probe for validation: loads just `.duration` from an
    /// `AVURLAsset`, with the same 10-second cap as `readMetadata`. Returns
    /// nil when no valid duration can be read.
    private nonisolated static func probeDurationMS(url: URL) async -> Int? {
        await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                let asset = AVURLAsset(url: url)
                guard let duration = try? await asset.load(.duration) else { return nil }
                let seconds = duration.seconds
                return seconds.isFinite && seconds > 0 ? Int(seconds * 1000) : nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: metadataTimeoutSeconds * 1_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func damagedKey(fileName: String, fileSize: Int) -> String {
        "\(fileName)#\(fileSize)"
    }

    private func loadDamagedFileKeys() {
        damagedFileKeys = Set(UserDefaults.standard.stringArray(forKey: Self.damagedFilesDefaultsKey) ?? [])
    }

    private func persistDamagedFileKeys() {
        UserDefaults.standard.set(Array(damagedFileKeys), forKey: Self.damagedFilesDefaultsKey)
    }

    /// Streaming MD5 of a file's bytes, read off the main actor so hashing
    /// a large import cannot stall the UI. Returns nil when the file cannot
    /// be opened or read; callers treat that as "hash unknown", never as a
    /// failure of the import itself.
    private nonisolated static func md5(of url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            var digest = Insecure.MD5()
            do {
                while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
                    digest.update(data: data)
                }
            } catch {
                return nil
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    // MARK: - Copy

    /// Waits up to 90 seconds for an iCloud file to download, polling every
    /// 0.5 seconds. Only called for security-scoped source URLs. Returns
    /// whether the file is actually downloaded: `false` means the 90 seconds
    /// ran out (or the wait was cancelled), and the caller must not copy the
    /// placeholder — it reports the file unreadable instead.
    private nonisolated static func waitForUbiquitousDownloadIfNeeded(_ url: URL) async -> Bool {
        let status = (try? url.resourceValues(
            forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus)
        guard let status, status != .current else { return true }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        for _ in 0 ..< (downloadWaitSeconds * 2) {
            if Task.isCancelled { return false }
            let current = (try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus)
            if current == .current { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    /// Copies with a 180-second cap, using a cancellable streaming copy:
    /// the chunk loop checks `Task.isCancelled` on every chunk, so a timeout
    /// or an explicit cancel actually stops the writer. On timeout/cancel
    /// the group is drained first — the writer deletes the partial
    /// destination itself as it unwinds — and the destination is removed
    /// once more, so no half-copied file can survive to be adopted as a
    /// ghost song on the next launch.
    private nonisolated static func copyWithTimeout(from src: URL, to dest: URL) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try Self.streamingCopy(from: src, to: dest) }
            group.addTask {
                try await Task.sleep(nanoseconds: copyTimeoutSeconds * 1_000_000_000)
                throw LocalMusicCopyTimeout()
            }
            do {
                _ = try await group.next()
            } catch {
                group.cancelAll()
                // Drain: wait until the writer has actually stopped before
                // touching the destination, or it recreates the file after
                // we delete it.
                drainLoop: while true {
                    do {
                        if try await group.next() == nil { break drainLoop }
                    } catch {
                        break drainLoop
                    }
                }
                try? FileManager.default.removeItem(at: dest)
                throw error
            }
            group.cancelAll()
        }
    }

    /// Streaming copy through NSFileCoordinator (so files from other
    /// providers still import). Checks `Task.isCancelled` on every chunk;
    /// on cancellation the partial destination is removed and a
    /// `CancellationError` is thrown. Deliberately no
    /// `FileManager.copyItem` fast path: a synchronous copy cannot be
    /// stopped mid-flight, which is exactly the race this replaces.
    private nonisolated static func streamingCopy(from src: URL, to dest: URL) throws {
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: src, options: [], error: &coordinatorError
        ) { readURL in
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                guard let input = InputStream(url: readURL),
                      let output = OutputStream(url: dest, append: false) else {
                    throw LocalMusicCopyError.unableToOpenStream
                }
                input.open()
                defer { input.close() }
                output.open()
                defer { output.close() }
                var buffer = [UInt8](repeating: 0, count: 256 * 1024)
                while input.hasBytesAvailable {
                    if Task.isCancelled { throw CancellationError() }
                    let read = input.read(&buffer, maxLength: buffer.count)
                    if read < 0 {
                        throw input.streamError ?? LocalMusicCopyError.streamFailed
                    }
                    if read == 0 { break }
                    var written = 0
                    while written < read {
                        if Task.isCancelled { throw CancellationError() }
                        let count = buffer.withUnsafeBytes { raw in
                            output.write(
                                raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + written,
                                maxLength: read - written)
                        }
                        if count < 0 {
                            throw output.streamError ?? LocalMusicCopyError.streamFailed
                        }
                        written += count
                    }
                }
            } catch {
                copyError = error
            }
        }
        if let error = copyError {
            if error is CancellationError {
                try? FileManager.default.removeItem(at: dest)
            }
            throw error
        }
        if let error = coordinatorError { throw error }
    }
}

private struct LocalMusicCopyTimeout: LocalizedError {
    var errorDescription: String? { "拷贝超时（180 秒）" }
}

private enum LocalMusicCopyError: LocalizedError {
    case unableToOpenStream
    case streamFailed

    var errorDescription: String? {
        switch self {
        case .unableToOpenStream: return "无法打开文件流"
        case .streamFailed: return "文件流读写失败"
        }
    }
}
