import Foundation

/// What a page offers Cover Flow: its queue, in the order it shows it,
/// with the cover to fall back on when a track has none of its own and
/// the source/context a card play starts from.
struct PhoneFlowSongs: Equatable {
    /// Shown centered above the row.
    let title: String
    let tracks: [Track]
    /// More than these may still come; without it an empty page has nothing to lay out.
    let isLoading: Bool
    /// The page's own cover (album art, playlist cover); a track's own
    /// cover wins over it.
    let cover: String?
    let source: PlaySource
    let context: PlayContext?
}

/// Publishes the queue a page has sorted, keyed by that page, for the
/// landscape Cover Flow (Phase 9). Pages publish through the
/// `.phoneCoverFlow(...)` modifier; the landscape host reads from here.
///
/// The liked page published first (Phase 5, key "liked"); Phase 9
/// replaces the string-keyed placeholder with the destination-keyed
/// center the host actually reads, and adds the collections albums row
/// and per-row focus memory.
@MainActor
final class CoverFlowQueueCenter: ObservableObject {
    static let shared = CoverFlowQueueCenter()

    /// The detail pages' songs, by navigation entry.
    @Published private(set) var songs: [Destination: PhoneFlowSongs] = [:]
    /// The collections albums row, by navigation entry. Presence of the
    /// key means the row exists (the collections page only publishes
    /// while its albums tab is showing); an empty array is an empty row.
    @Published private(set) var albums: [Destination: [CoverFlowItem]] = [:]
    /// Where each row stopped.
    var focus: [PhoneCoverFlow.Page: String] = [:]

    private var order: [Destination] = []
    private var cards: [Destination: [CoverFlowItem]] = [:]

    /// Laid out once per list, so turning a long one stays smooth.
    func cards(of destination: Destination) -> [CoverFlowItem] {
        if let known = cards[destination] { return known }
        guard let songs = songs[destination] else { return [] }
        let built = CoverFlowItem.songs(songs)
        cards[destination] = built
        return built
    }

    func publish(_ value: PhoneFlowSongs, for destination: Destination) {
        order.removeAll { $0 == destination }
        order.append(destination)
        // Only pages still on a navigation stack are asked for; the rest fade out of use.
        while order.count > 12 {
            let oldest = order.removeFirst()
            songs[oldest] = nil
            cards[oldest] = nil
        }
        guard songs[destination] != value else { return }
        if songs[destination]?.tracks != value.tracks || songs[destination]?.cover != value.cover { cards[destination] = nil }
        songs[destination] = value
    }

    func publishAlbums(_ items: [CoverFlowItem], for destination: Destination) {
        albums[destination] = items
    }

    func clearAlbums(for destination: Destination) {
        albums[destination] = nil
    }
}
