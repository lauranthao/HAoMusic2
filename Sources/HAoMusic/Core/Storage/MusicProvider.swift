// Music providers. Licence attribution: see ThirdPartyNotices.
// ProviderCredentialDefaults / MusicProviderError / MusicAccountValidity /
// providerLocalized() already exist in HAo (Core/Sources/QQ/HAoSharedTypes.swift).
import Combine
import CryptoKit
import Foundation

enum MusicProvider: String, Codable, CaseIterable, Identifiable {
    case netease, qq, kugou, qishui, bodian
    var id: String { rawValue }
    var supportsFavoriteChanges: Bool { supports(.favoriteChanges) }
    var supportsDownloads: Bool { supports(.downloads) }
    /// NetEase's playlistChanges covers track edits only; renaming is wired per platform.
    var supportsPlaylistRename: Bool { self != .netease && supports(.playlistChanges) }
    var name: String {
        switch self {
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗音乐"
        case .qishui: return "汽水音乐"
        case .bodian: return "波点音乐"
        }
    }
    /// Short name for scope pickers and provider subtitles in merged
    /// results ("网易" / "QQ" / "酷狗" / "汽水" / "波点").
    var shortName: String {
        switch self {
        case .netease: return "网易"
        case .qq: return "QQ"
        case .kugou: return "酷狗"
        case .qishui: return "汽水"
        case .bodian: return "波点"
        }
    }
}

/// Readable by networking code without depending on the UI's executor.
final class MusicProviderContext: @unchecked Sendable {
    static let shared = MusicProviderContext()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var provider: MusicProvider
    init(provider: MusicProvider? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.provider = provider ?? MusicProvider(rawValue: defaults.string(forKey: "music.provider") ?? "") ?? .netease
    }
    private var revision = UUID()
    /// Aggregated loading talks to several platforms at once. Work inside a scope
    /// reads its own platform as `current`; everything else keeps the active one.
    /// (Phase 5, N2: the TaskLocal scoped provider context. The base provider
    /// is untouched — `activate` still moves it, and a scope never does.)
    @TaskLocal static var scoped: MusicProvider?
    var current: MusicProvider { Self.scoped ?? lock.withLock { provider } }

    /// Runs `operation` with `provider` as the current platform, for
    /// aggregate loads that fan out across platforms without switching
    /// the base. The scope only affects `current` lookups inside the
    /// operation; `activate` still changes the stored base.
    static func scope<T>(_ provider: MusicProvider, isolation: isolated (any Actor)? = #isolation,
                         _ operation: () async throws -> T) async rethrows -> T {
        try await $scoped.withValue(provider, operation: operation, isolation: isolation)
    }
    var authenticationKey: String? {
        "\(current.rawValue):\(ticket):\(current == .netease ? MusicClient.shared.authenticationFingerprint ?? "guest" : "platform")"
    }
    var ticket: UUID { lock.withLock { revision } }
    func activate(_ value: MusicProvider) {
        lock.withLock { provider = value; revision = UUID() }
        defaults.set(value.rawValue, forKey: "music.provider")
    }
    func requireNetease() throws {
        guard current == .netease else { throw MusicProviderError.unsupported }
    }
    func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard self.ticket == ticket else { throw CancellationError() }
    }
}

extension Data {
    /// Lowercase hex MD5. Bodian request signing depends on the exact
    /// lowercase form (verified against the upstream test vectors).
    func md5Hex() -> String { Insecure.MD5.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
