import Foundation

struct AccountSnapshot: Codable {
    let authenticationFingerprint: String
    let profile: UserProfile
    let likedTrackIDs: Set<Int>
    let playlists: [PlaylistSummary]
    let savedAt: Date

    func matches(fingerprint: String?) -> Bool { fingerprint != nil && fingerprint == authenticationFingerprint }
}

struct AccountSnapshotStorage {
    static let shared = AccountSnapshotStorage(url: HAoPaths.applicationSupport.appendingPathComponent("account-snapshot.json"))
    let url: URL

    /// One file per provider, so QQ's uin and NetEase's userId never share
    /// an ID space. NetEase keeps the legacy file name, so its existing
    /// snapshot keeps working with no migration.
    static func url(for provider: MusicProvider) -> URL {
        if provider == .netease { return shared.url }
        return HAoPaths.applicationSupport.appendingPathComponent("account-snapshot-\(provider.rawValue).json")
    }

    func load(provider: MusicProvider, fingerprint: String?) -> AccountSnapshot? {
        AccountSnapshotStorage(url: Self.url(for: provider)).load(fingerprint: fingerprint)
    }

    func save(_ snapshot: AccountSnapshot, provider: MusicProvider) throws {
        try AccountSnapshotStorage(url: Self.url(for: provider)).save(snapshot)
    }

    func clear(provider: MusicProvider) { AccountSnapshotStorage(url: Self.url(for: provider)).clear() }

    func load(fingerprint: String?) -> AccountSnapshot? {
        guard let data = try? Data(contentsOf: url), let snapshot = try? JSONDecoder().decode(AccountSnapshot.self, from: data),
              snapshot.matches(fingerprint: fingerprint) else { return nil }
        return snapshot
    }

    func save(_ snapshot: AccountSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    func clear() { try? FileManager.default.removeItem(at: url) }
}
