import CryptoKit
import Foundation
import ImageIO

/// Small display data stays separate from audio bytes. A failed lyric refresh
/// never erases the last successful response or makes a complete song unplayable.
actor OfflineMetadataStore {
    static let shared = OfflineMetadataStore(directory: OfflineStore.shared.directory.appendingPathComponent("metadata"))
    nonisolated let directory: URL
    private var lastCleanup = Date.distantPast

    init(directory: URL) { self.directory = directory }

    static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ scope: String) -> URL { directory.appendingPathComponent(Self.key(scope), isDirectory: true) }

    /// One-time migration (Phase 2): folds every account-scoped metadata
    /// folder (track JSON, lyrics, artwork) into the device folder, so
    /// display data survives an account switch with the audio it describes.
    /// A file the device folder already holds wins — the account copy is
    /// dropped, not overwritten.
    func adoptScopes(into target: String) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let destination = folder(target)
        for source in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        where source.lastPathComponent != destination.lastPathComponent
            && (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let to = destination.appendingPathComponent(file.lastPathComponent)
                if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: file) }
                else { try FileManager.default.moveItem(at: file, to: to) }
            }
            try FileManager.default.removeItem(at: source)
        }
    }

    func save(track: Track, scope: String) throws {
        try write(JSONEncoder().encode(track), to: folder(scope).appendingPathComponent("track-\(track.id).json"))
    }

    func track(id: Int, scope: String) -> Track? {
        guard let data = try? Data(contentsOf: folder(scope).appendingPathComponent("track-\(id).json")) else { return nil }
        return try? JSONDecoder().decode(Track.self, from: data)
    }

    func save(lyrics: LyricResponse, trackID: Int, scope: String) throws {
        try write(JSONEncoder().encode(lyrics), to: folder(scope).appendingPathComponent("lyrics-\(trackID).json"))
    }

    func lyrics(trackID: Int, scope: String) -> LyricResponse? {
        guard let data = try? Data(contentsOf: folder(scope).appendingPathComponent("lyrics-\(trackID).json")) else { return nil }
        return try? JSONDecoder().decode(LyricResponse.self, from: data)
    }

    func saveArtwork(_ data: Data, url: URL, scope: String) throws {
        guard data.count <= 12 * 1024 * 1024,
              let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else {
            throw OfflineAudioError.invalidResource
        }
        try write(data, to: artworkURL(url, scope: scope))
    }

    func artwork(url: URL, scope: String) -> Data? { try? Data(contentsOf: artworkURL(url, scope: scope)) }

    func hasDisplayData(track: Track, scope: String) -> Bool {
        let hasLyrics = lyrics(trackID: track.id, scope: scope) != nil
        let hasArtwork = track.album.picUrl.flatMap(URL.init(string:)).map { artwork(url: $0, scope: scope) != nil } ?? true
        return hasLyrics && hasArtwork
    }

    /// Lyrics for offline storage, from the track's own service (§2.3):
    /// QQ via its own lyric call, KuGou / Qishui / Bodian via the platform
    /// call, NetEase via the NetEase call. The old callers used the NetEase
    /// call for every track, which throws `requireNetease` for foreign
    /// tracks — so foreign tracks stored no lyrics at all. Mirrors the
    /// dispatch in `PlayerServiceIOS.loadLyrics`; the QQ mapping is the
    /// same construction it uses.
    static func offlineLyrics(for track: Track) async -> LyricResponse? {
        if let qqMid = track.qqMid, !qqMid.isEmpty {
            guard let qqLyrics = try? await QQMusicAPI.shared.lyric(songmid: qqMid),
                  let original = qqLyrics.original, !original.isEmpty else { return nil }
            return LyricResponse(
                lrc: .init(lyric: original),
                tlyric: qqLyrics.translation.map { LyricResponse.LyricBody(lyric: $0) },
                romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil)
        }
        if let song = track.platformSong, song.source != .qq, song.source != .netease {
            return try? await PlatformMusicAPI.shared.lyric(id: track.id)
        }
        return try? await MusicAPI.lyric(id: track.id)
    }

    func fetchDisplayData(track: Track, scope: String) async {
        guard !Task.isCancelled else { return }
        do { try save(track: track, scope: scope) } catch { return }
        async let response = await Self.offlineLyrics(for: track)
        async let cover = fetchArtwork(track: track)
        if let response = await response { try? save(lyrics: response, trackID: track.id, scope: scope) }
        if let (url, data) = await cover { try? saveArtwork(data, url: url, scope: scope) }
    }

    /// What a song the cache holds needs to show offline like a download: its
    /// record, its lyrics and its artwork. Artwork is fetched once.
    func keepPlaybackData(track: Track, lyrics: LyricResponse?, scope: String) async {
        try? save(track: track, scope: scope)
        if let lyrics { try? save(lyrics: lyrics, trackID: track.id, scope: scope) }
        guard let url = track.album.picUrl.flatMap(URL.init(string:)), artwork(url: url, scope: scope) == nil else { return }
        if let (url, data) = await fetchArtwork(track: track), !Task.isCancelled {
            try? saveArtwork(data, url: url, scope: scope)
        }
    }

    /// Keep display data for audio, pending downloads and the current queue.
    /// Recent writes get a short grace period for in-flight playback/download setup.
    func pruneUnused(audio: OfflineStore, protectedTracks: [String: Set<Int>], force: Bool = false) async throws {
        let now = Date()
        guard force || now.timeIntervalSince(lastCleanup) >= 300 else { return }
        let previousCleanup = lastCleanup
        lastCleanup = now
        do {
            var kept = try await audio.metadataTrackIDs()
            for (scope, ids) in protectedTracks { kept[scope, default: []].formUnion(ids) }
            // 03-F18: the caller only protects pending downloads and
            // cached songs, so the live queue's lyrics and artwork used
            // to be pruned five minutes after they were written. Union
            // the playback session's queue, play-next list and current
            // track under the current account scope here, on this side,
            // instead of trusting every caller to pass them in.
            // `PlayerService` and `AccountStore` are both MainActor, so
            // read them from there; a missing session or scope simply
            // protects nothing extra.
            let live = await MainActor.run { () -> (scope: String?, ids: Set<Int>) in
                guard let session = PlayerService.shared.playbackSession else {
                    return (AccountStore.shared.offlineScope, [])
                }
                var ids = Set(session.queue.map(\.id))
                ids.formUnion(session.orderedQueue.map(\.id))
                ids.formUnion(session.playNext.map(\.id))
                ids.insert(session.currentTrack.id)
                return (AccountStore.shared.offlineScope, ids)
            }
            if let scope = live.scope, !live.ids.isEmpty {
                kept[scope, default: []].formUnion(live.ids)
            }
            var filesToKeep: [String: Set<String>] = [:]
            for (scope, ids) in kept {
                let key = Self.key(scope)
                for id in ids {
                    filesToKeep[key, default: []].formUnion(["track-\(id).json", "lyrics-\(id).json"])
                    if let cover = track(id: id, scope: scope)?.album.picUrl.flatMap(URL.init(string:)) {
                        filesToKeep[key, default: []].insert(artworkURL(cover, scope: scope).lastPathComponent)
                    }
                }
            }
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let protected = filesToKeep[folder.lastPathComponent] ?? []
                for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
                    let name = file.lastPathComponent
                    guard !protected.contains(name), ["track-", "lyrics-", "art-"].contains(where: name.hasPrefix),
                          let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          modified < now.addingTimeInterval(-60) else { continue }
                    try FileManager.default.removeItem(at: file)
                }
                if try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty { try FileManager.default.removeItem(at: folder) }
            }
        } catch {
            lastCleanup = previousCleanup
            throw error
        }
    }

    private func fetchArtwork(track: Track) async -> (URL, Data)? {
        guard let original = track.album.picUrl.flatMap(URL.init(string:)),
              let url = track.album.picUrl?.resizedImageURL(640),
              let (data, response) = try? await URLSession.shared.data(from: url.imageSourceURL),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return (original, data)
    }

    private func artworkURL(_ url: URL, scope: String) -> URL {
        var components = URLComponents(url: url.imageSourceURL, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems?.filter { $0.name != "param" }
        components?.queryItems = queryItems
        if components?.queryItems?.isEmpty == true { components?.queryItems = nil }
        // http/https and thumbnail sizes refer to the same artwork.
        components?.scheme = "https"
        return folder(scope).appendingPathComponent("art-\(Self.key(components?.string ?? url.absoluteString))")
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}
