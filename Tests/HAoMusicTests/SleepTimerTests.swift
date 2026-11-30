import Foundation
import XCTest

@testable import HAoMusic

/// Sleep-timer persistence tests (Phase 6, W3).
///
/// Xcode-only: `SleepTimer` imports Combine (and UIKit on iOS), neither of
/// which exists in the Linux Swift toolchain, so these tests cannot compile
/// on Linux. Run them with `xcodebuild test` (see the Bitrise plan in the
/// coordinator's report). No audio is ever played here: the tests only drive
/// `SleepTimer`'s real schedule / cancel / restore API against the real
/// `UserDefaults.standard` keys, and "process death" is simulated by
/// dropping one instance and building a fresh one from the persisted keys —
/// exactly what `init()` does on a real relaunch.
///
/// Test isolation: every test starts and ends with the two persisted keys
/// removed, and every timer created is cancelled in `tearDown`, so no
/// `Task.sleep` outlives the test that armed it.
@MainActor
final class SleepTimerTests: XCTestCase {

    /// The persisted keys, copied from `SleepTimer.PersistedKeys` (private).
    /// The tests assert on the real keys so a rename in production that
    /// forgets the tests would fail here instead of silently passing.
    private enum Keys {
        static let countdownDeadline = "sleepTimer.countdownDeadline"
        static let endOfCurrentTrack = "sleepTimer.endOfCurrentTrack"
    }

    private var timers: [SleepTimer] = []

    override func setUp() {
        super.setUp()
        clearPersistedKeys()
        timers = []
    }

    override func tearDown() {
        for timer in timers { timer.cancel() }
        timers = []
        clearPersistedKeys()
        super.tearDown()
    }

    private func clearPersistedKeys() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Keys.countdownDeadline)
        defaults.removeObject(forKey: Keys.endOfCurrentTrack)
    }

    private func makeTimer() -> SleepTimer {
        let timer = SleepTimer()
        timers.append(timer)
        return timer
    }

    // MARK: - Schedule persists

    func testSchedulePersistsDeadlineToUserDefaults() {
        let timer = makeTimer()
        timer.schedule(afterMinutes: 30)

        guard case .countdown(let deadline) = timer.state else {
            XCTFail("schedule(afterMinutes:) must leave state == .countdown, got \(timer.state)")
            return
        }
        XCTAssertEqual(deadline.timeIntervalSinceNow, 30 * 60, accuracy: 10,
                       "countdown deadline must be ~30 minutes in the future")
        XCTAssertTrue(timer.isCountdownLive, "a freshly scheduled countdown must have a live task")

        guard let persisted = UserDefaults.standard.object(forKey: Keys.countdownDeadline) as? Date else {
            XCTFail("schedule(afterMinutes:) must persist the deadline to UserDefaults under \(Keys.countdownDeadline)")
            return
        }
        XCTAssertEqual(persisted.timeIntervalSince(deadline), 0, accuracy: 1,
                       "persisted deadline must be the deadline the timer is counting down to")
    }

    // MARK: - Restore across "process death"

    func testCountdownRestoresAfterRecreation() {
        // Simulate process death: schedule on one instance, then let that
        // instance deallocate WITHOUT cancelling (a real kill never calls
        // cancel(), so the persisted key must survive) and build a fresh
        // timer, which must rebuild from the persisted key alone.
        // The first instance's Task.sleep holds only a weak reference, so
        // it exits harmlessly once its owner is gone.
        let firstDeadline: Date
        do {
            let first = makeTimer()
            first.schedule(afterMinutes: 60)
            guard case .countdown(let deadline) = first.state else {
                XCTFail("setup failed: first timer did not enter .countdown, got \(first.state)")
                return
            }
            firstDeadline = deadline
            timers.removeAll { $0 === first }
        }

        let restored = makeTimer()

        guard case .countdown(let restoredDeadline) = restored.state else {
            XCTFail("a persisted, still-valid deadline must restore to .countdown, got \(restored.state)")
            return
        }
        XCTAssertEqual(restoredDeadline.timeIntervalSince(firstDeadline), 0, accuracy: 1,
                       "restored deadline must be the deadline that was persisted")
        XCTAssertTrue(restored.isCountdownLive, "a restored countdown must re-arm its task")
    }

    func testEndOfCurrentTrackRestoresAfterRecreation() {
        // Same "process death" shape as the countdown test: no cancel(),
        // the flag must survive in UserDefaults for the fresh instance.
        do {
            let first = makeTimer()
            first.scheduleAtEndOfCurrentTrack()
            timers.removeAll { $0 === first }
        }
        let restored = makeTimer()

        XCTAssertEqual(restored.state, .endOfCurrentTrack,
                       "a persisted end-of-track flag must restore to .endOfCurrentTrack")
    }

    // MARK: - Expired deadline

    func testExpiredDeadlineRestoresToInactiveWithoutStaleCountdown() {
        UserDefaults.standard.set(Date(timeIntervalSinceNow: -120), forKey: Keys.countdownDeadline)

        let timer = makeTimer()

        XCTAssertEqual(timer.state, .inactive,
                       "an already-expired deadline must NOT restore as a live .countdown")
        XCTAssertFalse(timer.isCountdownLive, "an expired deadline must not leave a live task")
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.countdownDeadline),
                     "restoring an expired deadline must clear the persisted key")
    }

    func testExpiredDeadlineFiresExactlyOnceWhenHandlerAttaches() {
        UserDefaults.standard.set(Date(timeIntervalSinceNow: -120), forKey: Keys.countdownDeadline)
        let timer = makeTimer()
        XCTAssertEqual(timer.state, .inactive, "precondition: expired deadline parks as .inactive")

        let fired = expectation(description: "onDeadlineReached fires for the parked expired deadline")
        fired.expectedFulfillmentCount = 1
        timer.onDeadlineReached = { fired.fulfill() }

        waitForExpectations(timeout: 5) { error in
            XCTAssertNil(error, "the parked expired deadline must fire once the handler is attached: \(error as Any)")
        }
        XCTAssertEqual(timer.state, .inactive, "state must be .inactive after the deadline fires")
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.countdownDeadline),
                     "firing must not leave a residual persisted deadline")
    }

    func testNoDeadlineMeansHandlerNeverFires() {
        let timer = makeTimer()
        XCTAssertEqual(timer.state, .inactive, "precondition: no timer scheduled")

        let fired = expectation(description: "onDeadlineReached must NOT fire without a deadline")
        fired.isInverted = true
        timer.onDeadlineReached = { fired.fulfill() }

        waitForExpectations(timeout: 1) { error in
            XCTAssertNil(error, "inverted expectation must not be fulfilled: \(error as Any)")
        }
    }

    // MARK: - Cancel

    func testCancelLeavesNoResidualDeadline() {
        let timer = makeTimer()
        timer.schedule(afterMinutes: 30)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: Keys.countdownDeadline),
                        "precondition: schedule persists a deadline")

        timer.cancel()

        XCTAssertEqual(timer.state, .inactive, "cancel() must leave state == .inactive")
        XCTAssertFalse(timer.isCountdownLive, "cancel() must drop the countdown task")
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.countdownDeadline),
                     "cancel() must remove the persisted countdown deadline")
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.endOfCurrentTrack),
                     "cancel() must remove the persisted end-of-track flag")

        // A fresh instance must not resurrect anything.
        let restored = makeTimer()
        XCTAssertEqual(restored.state, .inactive,
                       "no timer may be restored after cancel() cleared the persisted keys")
    }

    func testConsumeEndOfCurrentTrackClearsPersistence() {
        let timer = makeTimer()
        timer.scheduleAtEndOfCurrentTrack()

        XCTAssertTrue(timer.consumeEndOfCurrentTrack(),
                      "consumeEndOfCurrentTrack() must return true while .endOfCurrentTrack is armed")
        XCTAssertEqual(timer.state, .inactive, "consuming must leave state == .inactive")
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.endOfCurrentTrack),
                     "consuming must clear the persisted end-of-track flag")
        XCTAssertFalse(timer.consumeEndOfCurrentTrack(),
                       "a second consume must return false — the flag is single-shot")
    }
}
