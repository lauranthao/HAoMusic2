import Foundation
import os.log

/// Finds a full-length stream for a track the NetEase service will not play,
/// through the user's imported custom sources (25s per source; no total
/// deadline — there is only one unlock source, so a race has nothing to
/// race against). With no enabled custom source there is nothing to try
/// and the track stays unplayable.
///
/// Licence attribution: see ThirdPartyNotices.
enum UnblockService {
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "audio-source")

    /// Per-source cap. Imported scripts load, search and call their own
    /// servers in turn, so they get longer than a direct lookup.
    static let sourceTimeout: TimeInterval = 25

    struct Resolution {
        let source: ResolvedAudioSource?
        let attemptedSources: Set<AudioSourceID>
        /// One entry per source that failed, in the order they are preferred.
        var failures: [UnblockFailure] = []
    }

    /// - Parameter quality: when set, the unlock provider is asked for
    ///   this tier instead of the playback quality. Downloads pass their
    ///   requested tier; playback leaves it nil and keeps the old path.
    static func resolve(
        _ track: Track,
        excluding attemptedSources: Set<AudioSourceID>,
        quality: AudioQuality? = nil
    ) async -> Resolution {
        guard !Task.isCancelled else { return Resolution(source: nil, attemptedSources: []) }
        let ordered = await orderedSources(excluding: attemptedSources)
        guard !ordered.isEmpty else { return Resolution(source: nil, attemptedSources: []) }

        let (winner, failed, failures) = await race(ordered, track: track, quality: quality)
        var attempted = failed
        if let winner {
            attempted.insert(winner.id)
            return Resolution(source: winner, attemptedSources: attempted, failures: failures)
        }
        return Resolution(source: nil, attemptedSources: attempted, failures: failures)
    }

    /// User-imported custom sources are the only unlock path now: no
    /// built-in mirror or platform provider remains.
    private static func orderedSources(
        excluding: Set<AudioSourceID>
    ) async -> [any AudioSourceProvider] {
        await CustomSourceStore.shared.hasEnabledSources && !excluding.contains(.custom)
            ? [CustomAudioSourceProvider()] : []
    }

    private enum State { case pending, failed, found(ResolvedAudioSource) }
    private enum Event { case finished(Int, Outcome) }
    private enum Outcome: Sendable { case found(ResolvedAudioSource), failed(String), cancelled }

    private static func race(
        _ sources: [any AudioSourceProvider],
        track: Track,
        quality: AudioQuality? = nil
    ) async -> (ResolvedAudioSource?, Set<AudioSourceID>, [UnblockFailure]) {
        await withTaskGroup(of: Event.self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    .finished(index, await attempt(source, track: track, quality: quality))
                }
            }
            defer { group.cancelAll() }

            var states = Array(repeating: State.pending, count: sources.count)
            var failed = Set<AudioSourceID>()
            var failures: [UnblockFailure] = []
            for await event in group {
                guard case .finished(let index, let outcome) = event else { break }
                switch outcome {
                case .found(let resolved):
                    states[index] = .found(resolved)
                case .failed(let reason):
                    states[index] = .failed
                    failed.insert(sources[index].id)
                    failures.append(UnblockFailure(source: sources[index].displayName, reason: reason))
                case .cancelled:
                    states[index] = .failed
                    failed.insert(sources[index].id)
                }
                // The first source in order decides once everything before it failed.
                for (_, state) in states.enumerated() {
                    if case .found(let resolved) = state {
                        return (resolved, failed, failures)
                    }
                    if case .pending = state { break }
                }
                if !states.contains(where: { if case .pending = $0 { return true }; return false }) { break }
            }
            return (nil, failed, failures)
        }
    }

    /// One source's answer, with the reason when it has no stream. Only a
    /// definite miss is remembered: a timeout or an ordinary error means
    /// "try again later", not "this song is not there".
    private static func attempt(
        _ provider: any AudioSourceProvider,
        track: Track,
        quality: AudioQuality? = nil
    ) async -> Outcome {
        if let reason = await UnblockFailureMemory.shared.reason(provider.id, trackID: track.id) {
            return .failed(reason)
        }
        do {
            let resolved = try await withTimeout(sourceTimeout) {
                try await resolveWithCache(provider, track: track, quality: quality)
            }
            guard let resolved else {
                if !Task.isCancelled {
                    await UnblockFailureMemory.shared.remember(.noMatch, source: provider.id, trackID: track.id)
                    return .failed(UnblockMiss.noMatch.errorDescription ?? "")
                }
                return .cancelled
            }
            return .found(resolved)
        } catch {
            if Task.isCancelled { return .cancelled }
            // A definite miss is remembered by kind; a timeout or an
            // ordinary error is not.
            if let miss = error as? UnblockMiss {
                await UnblockFailureMemory.shared.remember(miss, source: provider.id, trackID: track.id)
            }
            logFailure(source: provider.id, operation: "resolve", error: error)
            return .failed(error.localizedDescription)
        }
    }

    /// A cached match (or direct URL) skips the search; a stale cached match
    /// falls back to a fresh search instead of failing the source. The
    /// requested tier threads through both paths, so a cached match still
    /// resolves at the download's tier rather than the playback one.
    private static func resolveWithCache(
        _ provider: any AudioSourceProvider,
        track: Track,
        quality: AudioQuality? = nil
    ) async throws -> ResolvedAudioSource? {
        if let match = await UnblockMatchCache.shared.match(for: provider.id, trackID: track.id) {
            if case .direct(let url) = match {
                return ResolvedAudioSource(id: provider.id, displayName: provider.displayName, url: url, servedQuality: nil)
            }
            if let quality {
                if let resolved = try await provider.resolve(match: match, track: track, quality: quality) {
                    return resolved
                }
            } else if let resolved = try await provider.resolve(match: match, track: track) {
                return resolved
            }
        }
        if let quality {
            return try await provider.resolve(track: track, quality: quality)
        }
        return try await provider.resolve(track: track)
    }

    struct TimeoutError: LocalizedError {
        var errorDescription: String? { String(localized: "查找超时") }
    }

    /// Returns at the deadline even when the operation ignores cancellation,
    /// e.g. while it waits for a shared script load or search.
    /// Internal so one script's work can be capped inside the provider
    /// (see `CustomAudioSourceProvider.perScriptTimeout`).
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                let work = Task {
                    do { gate.finish(.success(try await operation())) }
                    catch { gate.finish(.failure(error)) }
                }
                let timer = Task {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    gate.finish(.failure(TimeoutError()))
                }
                gate.own([work], timer)
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    /// The gate behind `withTimeout`: a lock plus a single-resume
    /// continuation holding the work and timer tasks, so the first of
    /// "work finished", "deadline reached" or "cancelled" wins and the
    /// other two are cancelled.
    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var work: [Task<Void, Never>] = []
        private var timer: Task<Void, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            // Cancelled before it began.
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ work: [Task<Void, Never>], _ timer: Task<Void, Error>) {
            lock.lock()
            self.work = work
            self.timer = timer
            let done = result != nil
            lock.unlock()
            if done { work.forEach { $0.cancel() }; timer.cancel() }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = work
            let timer = timer
            lock.unlock()
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            waiting?.resume(with: value)
        }
    }

    private static func logFailure(source: AudioSourceID, operation: String, error: Error) {
        log.error(
            "source=\(source.rawValue, privacy: .public) operation=\(operation, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
        )
    }
}

/// Why one source could not serve the song, for the player to show.
/// File scope: the player and the failure toast both name it directly.
struct UnblockFailure: Sendable {
    let source: String
    let reason: String
}

/// A source's definite answer that it cannot serve the song.
enum UnblockMiss: LocalizedError, Equatable, Sendable {
    /// The platform has no copy of the same recording.
    case noMatch
    /// It has the recording but gave no full stream.
    case noStream(String)

    var errorDescription: String? {
        switch self {
        case .noMatch: return String(localized: "没有找到同一首歌")
        case .noStream(let reason): return reason
        }
    }

    /// Whether the platform has the song rarely changes; whether it may
    /// serve a full stream can change at any moment.
    var lifetime: TimeInterval {
        switch self {
        case .noMatch: return 10 * 60
        case .noStream: return 60
        }
    }
}

/// Remembers, for a while, that a source cannot serve a song, so skipping
/// back and forth does not search every platform again. Only definite
/// misses are remembered, graded by kind; timeouts are never remembered.
///
/// The app's only unlock source is the user's imported scripts, so their
/// definite misses are remembered too: without that, the memory would
/// never hold anything and automatic skip would re-ask a dead song every
/// time. A script can still be re-tried by hand — a manual play clears
/// the memory for the song first.
actor UnblockFailureMemory {
    static let shared = UnblockFailureMemory()

    private struct Key: Hashable {
        let source: AudioSourceID
        let trackID: Int
    }

    private var misses: [Key: (reason: String, expiry: Date)] = [:]

    /// The remembered reason a source cannot serve the song, if still fresh.
    func reason(_ source: AudioSourceID, trackID: Int) -> String? {
        let key = Key(source: source, trackID: trackID)
        guard let miss = misses[key] else { return nil }
        if miss.expiry > Date() { return miss.reason }
        misses[key] = nil
        return nil
    }

    func remember(_ miss: UnblockMiss, source: AudioSourceID, trackID: Int) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value.expiry > now } }
        misses[Key(source: source, trackID: trackID)] = (
            miss.errorDescription ?? "", now.addingTimeInterval(miss.lifetime))
    }

    func removeAll() {
        misses.removeAll()
    }

    /// Forgets the miss for one song — used when the user plays it by
    /// hand, so a manual tap always re-asks instead of trusting the memory.
    func remove(source: AudioSourceID, trackID: Int) {
        misses[Key(source: source, trackID: trackID)] = nil
    }

    /// Forgets every miss for one source — used when a custom source is
    /// enabled, so a newly imported script gets tried even if an earlier
    /// script already missed the same song.
    func remove(source: AudioSourceID) {
        misses = misses.filter { $0.key.source != source }
    }
}

/// Caches a provider's search match (or a mirror's direct URL) for 10
/// minutes, so a repeat tap goes straight to the stream URL instead of
/// searching again. (UnblockMatchCache.)
actor UnblockMatchCache {
    static let shared = UnblockMatchCache()
    static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let source: AudioSourceID
        let trackID: Int
    }

    private var entries: [Key: (match: UnblockMatch, expiry: Date)] = [:]

    func match(for source: AudioSourceID, trackID: Int) -> UnblockMatch? {
        let key = Key(source: source, trackID: trackID)
        guard let entry = entries[key] else { return nil }
        if entry.expiry > Date() { return entry.match }
        entries[key] = nil
        return nil
    }

    func store(_ match: UnblockMatch, for source: AudioSourceID, trackID: Int) {
        let now = Date()
        if entries.count > 500 { entries = entries.filter { $0.value.expiry > now } }
        entries[Key(source: source, trackID: trackID)] = (match, now.addingTimeInterval(Self.lifetime))
    }

    func removeAll() {
        entries.removeAll()
    }
}
