#if os(iOS)
import CoreMotion
import UIKit

/// Shake to rotate (Phase 10, N12): shaking the phone toggles portrait /
/// landscape — the same rotation the system applies when the phone is
/// turned, so it works with the orientation lock on. iPhone only, off by
/// default (`settings.shakeToRotate`); enabling it takes over the shake
/// gesture, so the system shake-to-undo stops working while it is on —
/// the toggle says so. The motion manager stops when the app backgrounds.
@MainActor
final class ShakeToRotate: ObservableObject {
    static let shared = ShakeToRotate()

    /// A shake is two jolts inside this window.
    static let shakeWindow: TimeInterval = 0.6
    /// A shake can't fire again until this long after the last toggle.
    static let cooldown: TimeInterval = 1.2
    /// One jolt: gravity-free acceleration past this magnitude (g).
    static let joltThreshold: Double = 1.1

    private let motion = CMMotionManager()
    private var joltTimes: [Date] = []
    private var lastToggle = Date.distantPast
    private var running = false

    /// Pure jolt check, so tests can drive it without motion hardware:
    /// `userAcceleration` already excludes gravity, so its magnitude is
    /// the shake itself.
    nonisolated static func isJolt(userAcceleration: CMAcceleration,
                                   threshold: Double = joltThreshold) -> Bool {
        let magnitude = (userAcceleration.x * userAcceleration.x
            + userAcceleration.y * userAcceleration.y
            + userAcceleration.z * userAcceleration.z).squareRoot()
        return magnitude > threshold
    }

    /// Drops jolts older than the window; the caller counts what remains.
    nonisolated static func recentJolts(_ times: [Date], at now: Date,
                                        window: TimeInterval = shakeWindow) -> [Date] {
        times.filter { now.timeIntervalSince($0) <= window }
    }

    func start() {
        guard !running, motion.isDeviceMotionAvailable else { return }
        running = true
        joltTimes = []
        motion.deviceMotionUpdateInterval = 1 / 50
        motion.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            // The pure jolt check runs here, off the actor; only a real
            // jolt hops back to the actor to count.
            guard Self.isJolt(userAcceleration: motion.userAcceleration) else { return }
            let now = Date()
            Task { @MainActor [weak self] in self?.registerJolt(at: now) }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        motion.stopDeviceMotionUpdates()
        joltTimes = []
    }

    private func registerJolt(at date: Date) {
        guard date.timeIntervalSince(lastToggle) >= Self.cooldown else { return }
        joltTimes = Self.recentJolts(joltTimes + [date], at: date)
        guard joltTimes.count >= 2 else { return }
        joltTimes = []
        lastToggle = date
        toggleOrientation()
    }

    /// Asks the window scene for the opposite orientation — the same path
    /// as physically turning the phone, so the player's own landscape
    /// handling (Cover Flow overlay, landscape chrome) behaves identically.
    /// No KVO pinning: under the orientation lock the request sticks, and
    /// without the lock a physical turn correctly overrides it.
    private func toggleOrientation() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let target: UIInterfaceOrientationMask =
            scene.interfaceOrientation.isLandscape ? .portrait : .landscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in
            // The system keeps the current orientation; the next shake retries.
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}
#endif
