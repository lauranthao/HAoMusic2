import Foundation

/// A successful response alone makes a resource fresh. Tickets prevent
/// superseded or cancelled work from committing, including changes
/// within the same account.
/// (Phase 5, N2: per-account refresh gate for aggregate loads — one
/// gate per provider, so a slow platform never holds back the rest
/// and a stale response never overwrites a newer one.)
@MainActor
final class PanelRefreshGate {
    struct Ticket: Equatable { let id = UUID(); let key: String }
    private var current: Ticket?
    private var successfulKey: String?
    private var fetchedAt: Date?

    /// Starts a load for `key`, or returns nil when an identical load
    /// is already in flight or a fresh success is still within its
    /// lifetime. `force` skips both checks.
    func begin(key: String, lifetime: TimeInterval, force: Bool = false, now: Date = Date()) -> Ticket? {
        if !force {
            if current?.key == key { return nil }
            if successfulKey == key, let fetchedAt, now.timeIntervalSince(fetchedAt) < lifetime { return nil }
        }
        let ticket = Ticket(key: key)
        current = ticket
        return ticket
    }

    var isBusy: Bool { current != nil }
    func isCurrent(_ ticket: Ticket) -> Bool { current == ticket }
    func accepts(_ ticket: Ticket) -> Bool { isCurrent(ticket) && !Task.isCancelled }
    func finish(_ ticket: Ticket, success: Bool) {
        guard current == ticket else { return }
        if success && !Task.isCancelled { successfulKey = ticket.key; fetchedAt = Date() }
        current = nil
    }
    func invalidate() { successfulKey = nil; fetchedAt = nil; current = nil }
}
