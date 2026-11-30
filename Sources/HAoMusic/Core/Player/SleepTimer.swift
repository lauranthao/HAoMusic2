import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class SleepTimer: ObservableObject {
    enum State: Equatable {
        case inactive
        case countdown(deadline: Date)
        case endOfCurrentTrack

        var isActive: Bool {
            self != .inactive
        }
    }

    /// UserDefaults keys for the persisted timer. The countdown deadline (and
    /// the end-of-track flag) must survive process death: a bare in-memory
    /// `Task.sleep` is frozen when a paused app is suspended and lost
    /// outright when the process is killed (05-F6).
    private enum PersistedKeys {
        static let countdownDeadline = "sleepTimer.countdownDeadline"
        static let endOfCurrentTrack = "sleepTimer.endOfCurrentTrack"
    }

    #if os(macOS)
    @Published private(set) var state: State = .inactive {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    #else
    @Published private(set) var state: State = .inactive
    #endif

    /// Fired when a countdown deadline is reached. Attached by the player
    /// after this object is created; if a deadline persisted from a previous
    /// launch already expired, firing waits for this handler (see `didSet`)
    /// instead of being dropped.
    var onDeadlineReached: (() -> Void)? {
        didSet {
            guard onDeadlineReached != nil, pendingExpiredDeadline else { return }
            pendingExpiredDeadline = false
            // The handler is attached mid-init of the player; firing must
            // wait until that init finishes, so it goes through a task
            // instead of running synchronously here. The state guard covers
            // a new timer scheduled in the meantime superseding this one.
            Task { @MainActor [weak self] in
                guard let self, self.state == .inactive else { return }
                self.fireDeadline()
            }
        }
    }
    #if os(macOS)
    /// Every change of `state`. The player uses it to drop an already-armed
    /// hand-over the moment "stop after this track" is chosen, and to re-arm
    /// one if that is cancelled — a hand-over would otherwise carry playback
    /// past the end the listener asked to stop at.
    var onStateChange: ((State) -> Void)?
    #endif

    private var deadlineTask: Task<Void, Never>?
    private var generation = 0
    /// A persisted countdown whose deadline already passed while the process
    /// was dead. Fired as soon as `onDeadlineReached` is attached.
    private var pendingExpiredDeadline = false
    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var foregroundObserver: NSObjectProtocol?
    #endif

    /// Whether a countdown is armed and its task is still alive. The
    /// remaining-time display should be gated on this, not on the deadline
    /// alone: a stale `.countdown(pastDeadline)` with no live task means the
    /// timer already lapsed while the app was suspended — not "0 left, still
    /// playing". In-process the two cannot diverge (every path that sets
    /// `.countdown` arms the task, every path that drops the task clears the
    /// state), and the restore / foreground paths below keep the state
    /// truthful across suspension and process death, so the menu's
    /// deadline-based display stays correct without a separate flag.
    var isCountdownLive: Bool {
        guard case .countdown = state else { return false }
        return deadlineTask != nil
    }

    init() {
        #if os(iOS)
        // The countdown Task is frozen while the app is suspended, so a
        // deadline that passed in the background must be caught here
        // instead of waiting for the frozen sleep to thaw on its own.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fireIfDeadlinePassedWhileSuspended()
            }
        }
        #endif
        restorePersistedTimer()
    }

    deinit {
        #if os(iOS)
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        #endif
    }

    func schedule(afterMinutes minutes: Int) {
        precondition(minutes > 0, "Sleep timer duration must be positive")

        pendingExpiredDeadline = false
        deadlineTask?.cancel()
        deadlineTask = nil
        #if os(iOS)
        endBackgroundTask()
        #endif

        let seconds = TimeInterval(minutes * 60)
        let deadline = Date.now.addingTimeInterval(seconds)
        persistCountdown(deadline: deadline)
        armCountdown(deadline: deadline, remainingSeconds: seconds)
    }

    func scheduleAtEndOfCurrentTrack() {
        pendingExpiredDeadline = false
        generation += 1
        deadlineTask?.cancel()
        deadlineTask = nil
        #if os(iOS)
        endBackgroundTask()
        #endif
        UserDefaults.standard.set(true, forKey: PersistedKeys.endOfCurrentTrack)
        UserDefaults.standard.removeObject(forKey: PersistedKeys.countdownDeadline)
        state = .endOfCurrentTrack
    }

    func cancel() {
        pendingExpiredDeadline = false
        generation += 1
        deadlineTask?.cancel()
        deadlineTask = nil
        #if os(iOS)
        endBackgroundTask()
        #endif
        UserDefaults.standard.removeObject(forKey: PersistedKeys.countdownDeadline)
        UserDefaults.standard.removeObject(forKey: PersistedKeys.endOfCurrentTrack)
        state = .inactive
    }

    func consumeEndOfCurrentTrack() -> Bool {
        guard state == .endOfCurrentTrack else { return false }
        cancel()
        return true
    }

    // MARK: - Persistence + restore

    /// Rebuilds a timer persisted by an earlier launch. A still-valid
    /// deadline re-arms with the remaining time; an already-expired one is
    /// parked in `pendingExpiredDeadline` and fires as soon as the player's
    /// `onDeadlineReached` is attached — the app stops at once instead of
    /// leaving a stale "0 remaining" countdown on screen.
    private func restorePersistedTimer() {
        let defaults = UserDefaults.standard
        if let deadline = defaults.object(forKey: PersistedKeys.countdownDeadline) as? Date {
            if deadline.timeIntervalSinceNow <= 0 {
                defaults.removeObject(forKey: PersistedKeys.countdownDeadline)
                state = .inactive
                pendingExpiredDeadline = true
            } else {
                armCountdown(deadline: deadline, remainingSeconds: deadline.timeIntervalSinceNow)
            }
            return
        }
        if defaults.bool(forKey: PersistedKeys.endOfCurrentTrack) {
            state = .endOfCurrentTrack
        }
    }

    private func persistCountdown(deadline: Date) {
        let defaults = UserDefaults.standard
        defaults.set(deadline, forKey: PersistedKeys.countdownDeadline)
        defaults.removeObject(forKey: PersistedKeys.endOfCurrentTrack)
    }

    private func clearPersistedCountdown() {
        UserDefaults.standard.removeObject(forKey: PersistedKeys.countdownDeadline)
    }

    // MARK: - Countdown task

    private func armCountdown(deadline: Date, remainingSeconds: TimeInterval) {
        generation += 1
        let scheduledGeneration = generation
        state = .countdown(deadline: deadline)
        #if os(iOS)
        beginBackgroundTask()
        #endif
        deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(remainingSeconds))
            } catch is CancellationError {
                return
            } catch {
                assertionFailure("Unexpected sleep timer failure: \(error)")
                return
            }

            guard let self,
                  !Task.isCancelled,
                  self.generation == scheduledGeneration else {
                return
            }

            self.deadlineTask = nil
            #if os(iOS)
            self.endBackgroundTask()
            #endif
            self.fireDeadline()
        }
    }

    /// Shared fire path: clears the persisted deadline, drops the state, and
    /// stops playback via the player's handler.
    private func fireDeadline() {
        clearPersistedCountdown()
        state = .inactive
        onDeadlineReached?()
    }

    #if os(iOS)
    /// Catches a deadline that passed while the app was suspended (the
    /// countdown Task is frozen until the process thaws). Runs on entering
    /// the foreground, before the stale task gets a chance to fire late.
    private func fireIfDeadlinePassedWhileSuspended() {
        guard case .countdown(let deadline) = state,
              deadline.timeIntervalSinceNow <= 0 else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        endBackgroundTask()
        fireDeadline()
    }

    // MARK: - Background execution window

    /// Gives the deadline a short execution window if the app is backgrounded
    /// with no active audio (paused). The system grants only ~30 seconds of
    /// background execution, so this cannot keep a 60-minute timer alive
    /// while suspended — it only covers a deadline that falls inside the
    /// grace window after backgrounding. The durable guarantees are the
    /// persisted deadline (restored at launch, fired at once if expired) and
    /// the foreground check above. Deliberately NOT swapped for a plain
    /// `Timer`: a Timer is frozen by suspension exactly like `Task.sleep`.
    /// A system-level reminder (local notification at the deadline) would be
    /// the further backstop, but it needs a notification-permission prompt,
    /// so it is not added here.
    private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask { [weak self] in
            Task { @MainActor [weak self] in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
    #endif
}
