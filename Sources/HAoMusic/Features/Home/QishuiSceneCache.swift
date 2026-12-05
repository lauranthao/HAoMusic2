// QishuiSceneCache.swift — the last-known Qishui listening scenes,
// kept in UserDefaults so the aggregate home's scenes shelf never opens
// blank while the server list loads.
//
// (Phase 6, N3: the cache is HAo's own shape — key
// "music.qishui.scenes.v1.<userID>", 900s freshness, JSON payload with
// a saved-at stamp. Guests have no userID and are never cached under an
// empty key: a guest home shows the static preferences instead.)
import Foundation

enum QishuiSceneCache {
    /// A cached list younger than this is shown without refetching.
    static let ttl: TimeInterval = 900

    private struct Stored: Codable {
        let savedAt: Date
        let scenes: [QishuiListeningScene]
    }

    private static func key(userID: String) -> String {
        "music.qishui.scenes.v1.\(userID)"
    }

    /// Last-known scenes, or [] when there is nothing cached. A nil or
    /// empty userID (guest) never reads the cache.
    static func load(userID: String?, defaults: UserDefaults = .standard) -> [QishuiListeningScene] {
        guard let userID, !userID.isEmpty,
              let data = defaults.data(forKey: key(userID: userID)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [] }
        return stored.scenes
    }

    static func savedAt(userID: String?, defaults: UserDefaults = .standard) -> Date? {
        guard let userID, !userID.isEmpty,
              let data = defaults.data(forKey: key(userID: userID)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        return stored.savedAt
    }

    /// True when the cached list is still within its TTL. A guest (nil
    /// userID) is never fresh — there is nothing to be fresh about.
    static func isFresh(userID: String?, now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        guard let savedAt = savedAt(userID: userID, defaults: defaults) else { return false }
        return now.timeIntervalSince(savedAt) >= 0 && now.timeIntervalSince(savedAt) < ttl
    }

    /// Stores the list. A nil or empty userID (guest) is a no-op — guests
    /// must never be cached under an empty key.
    static func save(_ scenes: [QishuiListeningScene], userID: String?, now: Date = Date(),
                     defaults: UserDefaults = .standard) {
        guard let userID, !userID.isEmpty else { return }
        guard let data = try? JSONEncoder().encode(Stored(savedAt: now, scenes: scenes)) else { return }
        defaults.set(data, forKey: key(userID: userID))
    }
}
