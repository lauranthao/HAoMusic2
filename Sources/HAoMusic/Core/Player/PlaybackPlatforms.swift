import Foundation

/// Cross-platform versions of the playing song (Phase 4, N6 — Coda's
/// PlaybackPlatforms, rewritten, not copied): for the current track,
/// which other platforms offer the same song, and which one to prefer
/// when the own copy cannot play.
///
/// Rules (task book §6 Phase 4 + inventory §10.4):
/// - Version lookup uses Phase 3's SearchIdentity (strict song match:
///   album + reciprocal main artist + duration ≤ 3 s).
/// - `preferredVersion` only attempts when the own platform's copy
///   cannot play (Coda's rule — a playable song is never delayed to
///   hunt a preferred one; chen's "first playable source plays
///   immediately" iron law). It searches higher-ranked providers in
///   the listener's order, capped at 2.5 s.
/// - The preference decision is memoized per session with a 1-hour
///   expiry (§10.4a), so a song played daily never re-searches.
/// - A platform the listener opted out as a replacement target
///   (Settings → 账号管理 → 排序 → 优选替换) is never a preferred
///   version (§10.4c).
/// - The speculative menu prefetch skips on a metered connection
///   (§10.4b): the lookup is cheap, but a prefetch nobody opens is
///   still traffic. Opening the menu always looks up.
/// - `continueCurrent` resumes by fraction of duration, not absolute
///   seconds (§10.4d), so switching between versions of different
///   lengths lands at the same musical place.
@MainActor
final class PlaybackPlatforms: ObservableObject {
    static let shared = PlaybackPlatforms()

    /// The 2.5-second cap on the preferred-version fan-out: the play
    /// path must never wait longer than this for a better copy.
    static let preferredVersionTimeout: Duration = .milliseconds(2_500)

    /// Memo entries (hit or miss) live one hour: a platform that
    /// gains the song mid-session is found again on the next play.
    static let memoLifetime: TimeInterval = 3_600

    /// The track these caches describe.
    private(set) var trackID: Int?

    /// Matched versions by provider. The track's own platform is not
    /// looked up — the playing track itself is that copy.
    @Published private(set) var versions: [MusicProvider: Track] = [:]
    /// Providers looked up and found to have no playable version.
    @Published private(set) var missing: Set<MusicProvider> = []
    /// Providers whose lookup is still in flight.
    @Published private(set) var pending: Set<MusicProvider> = []

    /// True once every provider has answered (or the track has no
    /// other provider to ask). The menu renders the indeterminate
    /// state until this is true (inventory §10.65).
    var isReady: Bool { trackID != nil && pending.isEmpty }

    /// Session memo for the preference decision: track id → the
    /// provider whose version was preferred, or nil when no
    /// higher-ranked provider has a playable version.
    private var preferredMemo: [Int: MusicProvider?] = [:]
    private var preferredMemoDate: [Int: Date] = [:]

    private var prepareTask: Task<Void, Never>?

    /// Providers in the listener's order (PlatformOrderStore).
    var orderedProviders: [MusicProvider] {
        PlatformOrderStore.orderedProviders()
    }

    /// Whether `track` can play on `provider` through that platform's
    /// own official copy (no unlock chain — the unlock chain is
    /// platform-agnostic and runs after this decision).
    /// - NetEase: the track's own playability rule (privilege / fee /
    ///   copyright / delisted), with the saved NetEase account's login
    ///   and membership.
    /// - Other platforms: Coda's rule — free (`fee == 0`) or a member
    ///   of that platform.
    static func canPlay(_ track: Track, on provider: MusicProvider) -> Bool {
        if provider == .netease {
            let account = MusicAccountManager.shared.accounts.first { $0.provider == .netease }
            let isMember = account?.membership?.membership.isMember ?? false
            return track.playability(privilege: nil, isLoggedIn: account != nil, vipType: isMember ? 1 : 0) == .playable
        }
        if track.fee == 0 { return true }
        return MusicAccountManager.shared.accounts.first { $0.provider == provider }?.membership?.membership.isMember ?? false
    }

    // MARK: - Menu lookup

    /// Looks up the track's versions on every other provider. Calling
    /// it again for the same track is a no-op while a lookup is in
    /// flight or finished; a new track resets the caches.
    /// - Parameter prefetch: true when this is the automatic prefetch
    ///   on Now Playing appear — skipped on a metered connection.
    ///   False when the listener opened the menu: always looks up.
    func prepare(for track: Track, prefetch: Bool = false) {
        if trackID == track.id { return }
        if prefetch {
            let network = PlayerService.shared.networkState
            if network.expensive || network.constrained { return }
        }
        trackID = track.id
        versions = [:]
        missing = []
        let ownProvider = SongCommentsMenuButton.provider(for: track)
        let others = orderedProviders.filter { $0 != ownProvider }
        pending = Set(others)
        prepareTask?.cancel()
        prepareTask = Task {
            await withTaskGroup(of: (MusicProvider, Track?).self) { group in
                for provider in others {
                    group.addTask {
                        await (provider, Self.lookupVersion(of: track, on: provider))
                    }
                }
                for await (provider, version) in group {
                    guard !Task.isCancelled, self.trackID == track.id else { continue }
                    self.pending.remove(provider)
                    if let version {
                        self.versions[provider] = version
                    } else {
                        self.missing.insert(provider)
                    }
                }
            }
        }
    }

    // MARK: - Ranked preference

    /// The preferred version of `track`: the first playable copy on a
    /// provider ranked above the track's own, in the listener's
    /// order. Nil when the own copy can play, when no higher-ranked
    /// provider has a playable copy, or when the 2.5-second cap hits.
    /// The decision is memoized (hit or miss) for an hour.
    func preferredVersion(of track: Track) async -> Track? {
        // Memo hit: the decision stands for an hour. A hit returns the
        // cached version when prepare() already found it; otherwise
        // look it up again (the memo stores the decision, not the
        // track — a nil here only means "play the own copy", never a
        // wrong version). A miss (memoized nil provider) returns nil.
        // Note: preferredMemo's value type is MusicProvider?, so the
        // assignment in memoize stores an explicit nil for a miss
        // instead of removing the key.
        if let memo = preferredMemo[track.id],
           let date = preferredMemoDate[track.id], Date().timeIntervalSince(date) < Self.memoLifetime {
            guard let provider = memo else { return nil }
            if let cached = versions[provider] { return cached }
            return await Self.lookupVersion(of: track, on: provider)
        }
        let ownProvider = SongCommentsMenuButton.provider(for: track)
        guard !Self.canPlay(track, on: ownProvider) else {
            memoize(trackID: track.id, provider: nil)
            return nil
        }
        let order = orderedProviders
        guard let ownRank = order.firstIndex(of: ownProvider) else {
            memoize(trackID: track.id, provider: nil)
            return nil
        }
        let higher = order[..<ownRank].filter { PlatformOrderStore.isReplacementTarget($0) }
        guard !higher.isEmpty else {
            memoize(trackID: track.id, provider: nil)
            return nil
        }
        let found = await Self.searchHigherRanked(track, providers: Array(higher))
        memoize(trackID: track.id, provider: found?.provider)
        return found?.track
    }

    private func memoize(trackID: Int, provider: MusicProvider?) {
        preferredMemo[trackID] = provider
        preferredMemoDate[trackID] = Date()
    }

    // MARK: - Lookup

    /// The first identity-matching, playable copy of `track` on
    /// `provider`, or nil. Searches by "title artist" and matches
    /// with Phase 3's strict song identity.
    static func lookupVersion(of track: Track, on provider: MusicProvider) async -> Track? {
        let keyword = "\(track.name) \(track.artistNames)"
        guard let result = try? await PlatformMusicAPI.shared.search(
            provider: provider, keyword: keyword, type: .songs, limit: 5, offset: 0),
              let songs = result.songs,
              let identity = SearchIdentity.song(track) else { return nil }
        for candidate in songs {
            guard let candidateIdentity = SearchIdentity.song(candidate),
                  identity.matches(candidateIdentity),
                  canPlay(candidate, on: provider) else { continue }
            return candidate
        }
        return nil
    }

    /// Fans out to `providers` in parallel and returns the first
    /// playable version found within the window — first arrival wins,
    /// so playback never waits out the cap for a "better" copy of the
    /// same song. Rank order decides the eligible set (providers
    /// ranked above the own one) and the menu order, not the race.
    /// The 2.5-second cap ends the search with nil.
    private static func searchHigherRanked(_ track: Track, providers: [MusicProvider]) async -> (provider: MusicProvider, track: Track)? {
        let deadline = ContinuousClock.now + preferredVersionTimeout
        return await withTaskGroup(of: (MusicProvider, Track?).self) { group in
            for provider in providers {
                group.addTask {
                    await (provider, lookupVersion(of: track, on: provider))
                }
            }
            group.addTask {
                try? await Task.sleep(for: preferredVersionTimeout)
                // Timeout marker: a nil result for the first provider.
                // The loop ends on the deadline check, never on this
                // marker alone, so a provider miss is never mistaken
                // for the timeout.
                return (providers.first ?? .netease, nil)
            }
            var found: [MusicProvider: Track] = [:]
            for await (provider, version) in group {
                if let version {
                    found[provider] = version
                    group.cancelAll()
                    break
                }
                if ContinuousClock.now >= deadline {
                    group.cancelAll()
                    break
                }
            }
            for provider in providers {
                if let track = found[provider] { return (provider, track) }
            }
            return nil
        }
    }

    // MARK: - In-place switch

    /// Switches the playing song to `version` in place, keeping the
    /// current position (as a fraction of duration) and the queue.
    /// No-op when nothing is playing or the version is the playing
    /// track itself.
    func switchCurrent(to version: Track) {
        guard PlayerService.shared.currentTrack?.id != version.id else { return }
        PlayerService.shared.continueCurrent(as: version)
    }

    /// Position to resume at on `newTrack` so the switch lands at the
    /// same musical place: the fraction through the old song, applied
    /// to the new song's length, clamped to its last second (§10.4d).
    /// Pure, so the tests can pin it without a player.
    static func clampedResumePosition(currentPosition: TimeInterval, currentDuration: TimeInterval, newDuration: TimeInterval) -> TimeInterval {
        guard currentDuration > 0, newDuration > 0 else { return 0 }
        let fraction = max(0, min(1, currentPosition / currentDuration))
        return min(fraction * newDuration, max(0, newDuration - 1))
    }
}
