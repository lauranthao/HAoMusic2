import Foundation

/// Publishes the queue a page has sorted, keyed by that page, for the
/// landscape Cover Flow (Phase 9). Until Phase 9 lands the publisher,
/// this is a no-op: nothing reads these queues yet.
final class CoverFlowQueueCenter {
    static let shared = CoverFlowQueueCenter()
    private var queues: [String: [Track]] = [:]
    private let lock = NSLock()

    func publish(key: String, tracks: [Track]) {
        lock.withLock { queues[key] = tracks }
    }

    func queue(for key: String) -> [Track]? {
        lock.withLock { queues[key] }
    }
}
