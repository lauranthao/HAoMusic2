import Combine
import Foundation

/// The listener's platform order (Phase 4, N17): one ordering that drives
/// merged-search results, the preferred-version rule, the platform
/// menus, and the account cards. Stored in UserDefaults; the order is
/// the user's, not the app's — the built-in default (NetEase, QQ,
/// Kugou, Qishui, Bodian) only applies before the user ever reorders.
///
/// Two readers exist on purpose: the @Published `order` for SwiftUI,
/// and the non-isolated static readers for non-isolated callers
/// (MergedSearch.merge, PlaybackPlatforms lookups). UserDefaults is
/// thread-safe and the store writes through synchronously on every
/// change, so the defaults value always agrees with the published
/// order — there is one source of truth, the defaults key.
@MainActor
final class PlatformOrderStore: ObservableObject {
    static let shared = PlatformOrderStore()

    /// The built-in order: NetEase and QQ first, then Kugou, Qishui,
    /// Bodian — the 0.1.x order extended to all five platforms.
    nonisolated static let defaultOrder: [MusicProvider] = [.netease, .qq, .kugou, .qishui, .bodian]

    private nonisolated static let orderKey = "music.platformOrder.v1"
    private nonisolated static let replacementOptOutKey = "music.preferredReplacementOptOut.v1"

    /// The current order, normalized: every known provider exactly
    /// once, in the user's order; providers missing from storage are
    /// appended in default order, unknown raw values are dropped.
    @Published private(set) var order: [MusicProvider] = PlatformOrderStore.readOrder()

    /// Platforms the listener opted OUT as preferred-version targets:
    /// a song on another platform is never replaced by a version from
    /// one of these, even when it ranks higher (inventory §10.4).
    /// Empty by default — every platform may replace.
    @Published private(set) var replacementOptOut: Set<MusicProvider> = PlatformOrderStore.readOptOut()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.order = Self.readOrder(defaults: defaults)
        self.replacementOptOut = Self.readOptOut(defaults: defaults)
    }

    // MARK: - Non-isolated readers (single source of truth: defaults)

    /// The order for non-isolated callers. Same normalization as the
    /// published `order`.
    nonisolated static func orderedProviders(defaults: UserDefaults = .standard) -> [MusicProvider] {
        readOrder(defaults: defaults)
    }

    /// Whether `provider` may serve as a preferred-version replacement
    /// target for songs on other platforms.
    nonisolated static func isReplacementTarget(_ provider: MusicProvider, defaults: UserDefaults = .standard) -> Bool {
        !readOptOut(defaults: defaults).contains(provider)
    }

    // MARK: - Mutations

    /// Drag-reorder from a List: applies the move and persists it.
    func move(fromOffsets: IndexSet, toOffset: Int) {
        var next = order
        next.move(fromOffsets: fromOffsets, toOffset: toOffset)
        order = next
        persistOrder()
    }

    /// Allow or forbid `provider` as a preferred-version replacement
    /// target, and persist it.
    func setReplacementTarget(_ provider: MusicProvider, allowed: Bool) {
        if allowed {
            replacementOptOut.remove(provider)
        } else {
            replacementOptOut.insert(provider)
        }
        persistOptOut()
    }

    /// Sorts any provider list into the user's order; providers not
    /// in the order (none, after normalization) fall back to default.
    func ordered(_ providers: [MusicProvider]) -> [MusicProvider] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return providers.sorted {
            (rank[$0] ?? order.count) < (rank[$1] ?? order.count)
        }
    }

    // MARK: - Persistence

    private func persistOrder() {
        defaults.set(order.map(\.rawValue), forKey: Self.orderKey)
    }

    private func persistOptOut() {
        defaults.set(replacementOptOut.map(\.rawValue), forKey: Self.replacementOptOutKey)
    }

    private nonisolated static func readOrder(defaults: UserDefaults = .standard) -> [MusicProvider] {
        let stored = (defaults.array(forKey: orderKey) as? [String] ?? []).compactMap(MusicProvider.init(rawValue:))
        var seen = Set<MusicProvider>()
        var order = stored.filter { seen.insert($0).inserted }
        for provider in defaultOrder where !seen.contains(provider) {
            order.append(provider)
        }
        return order
    }

    private nonisolated static func readOptOut(defaults: UserDefaults = .standard) -> Set<MusicProvider> {
        Set((defaults.array(forKey: replacementOptOutKey) as? [String] ?? []).compactMap(MusicProvider.init(rawValue:)))
    }
}
