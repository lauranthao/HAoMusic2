import QuartzCore
import SwiftUI

/// Where each cover stands, in multiples of the cover's side.
///
/// The classic Cover Flow layout, rewritten for HAo (Phase 9, N11):
/// the centered cover faces the viewer, the rest turn towards it and
/// overlap. Interpolating one slot in between keeps every position
/// continuous while the row is dragged.
struct CoverFlowGeometry: Equatable {
    /// How tall the reflection under each cover is, as a share of the side.
    static let reflectionRatio: CGFloat = 0.42
    private static let sideAngle: Double = 66
    private static let sideScale: CGFloat = 0.9
    private static let firstGap: CGFloat = 0.62
    private static let step: CGFloat = 0.25
    private static let perspective: CGFloat = 0.24

    let side: CGFloat
    let center: CGPoint
    /// Covers that can be seen on each side of the centered one.
    let reach: Int

    init(size: CGSize) {
        side = max(60, min(size.height * 0.66, size.width * 0.46))
        // The covers and their captions are balanced as one block.
        center = CGPoint(x: size.width / 2, y: max(side / 2 + 8, size.height * 0.46))
        let slots = (size.width / 2 / side - Self.firstGap) / Self.step
        reach = max(2, Int(slots.rounded(.up)) + 2)
    }

    func x(_ distance: CGFloat) -> CGFloat {
        let near = min(1, max(-1, distance))
        return (near * Self.firstGap + (distance - near) * Self.step) * side
    }

    /// The finger's travel that moves the row by one cover.
    var dragStep: CGFloat { side * 0.42 }

    func dimming(_ distance: CGFloat) -> Double {
        let distance = abs(distance)
        return Double(min(0.6, min(1, distance) * 0.16 + max(0, distance - 1) * 0.05))
    }

    /// How far a flip pushes the neighbours of the centered cover aside.
    func spread(_ distance: CGFloat, flip: CGFloat) -> CGFloat {
        min(1, max(-1, distance)) * abs(flip) * side * 0.7
    }

    /// The turn about the cover's own center; the reflection below it follows.
    /// `flip` turns the centered cover further: ±1 is edge-on, ±2 its back.
    func pose(_ distance: CGFloat, flip: CGFloat = 0) -> CATransform3D {
        let near = min(1, max(-1, distance))
        let centered = 1 - abs(near)
        // Like the iPod's, the turning cover comes a little closer.
        let lift = 1 + 0.12 * abs(sin(flip * .pi / 2)) * centered
        let scale = (1 - abs(near) * (1 - Self.sideScale)) * lift
        let angle = Double(flip * centered) * 90 - Double(near) * Self.sideAngle
        var turn = CATransform3DIdentity
        turn.m34 = -Self.perspective / side
        turn = CATransform3DRotate(turn, angle * .pi / 180, 0, 1, 0)
        return CATransform3DScale(turn, scale, scale, 1)
    }

    /// The same turn for a view drawn from its top left corner.
    func transform(_ distance: CGFloat) -> CATransform3D {
        let toOrigin = CATransform3DMakeTranslation(-side / 2, -side / 2, 0)
        let back = CATransform3DMakeTranslation(side / 2, side / 2, 0)
        return CATransform3DConcat(CATransform3DConcat(toOrigin, pose(distance)), back)
    }

    /// The covers worth drawing around `position`.
    func visible(around position: CGFloat, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let middle = min(count - 1, max(0, Int(position.rounded())))
        return max(0, middle - reach)..<min(count, middle + reach + 1)
    }
}

/// The floor's shading, shared by the live row and its turning picture.
enum CoverFlowReflection {
    static let stops: [(opacity: Double, location: Double)] = [(0.55, 0), (0.9, 0.55), (1, 1)]

    /// Black in dark mode, white in light.
    static func floor(_ scheme: ColorScheme) -> CGFloat { scheme == .dark ? 0 : 1 }

    /// A cover still loading, a step off the floor.
    static func placeholder(floor: CGFloat) -> CGFloat { floor < 0.5 ? 0.14 : 0.88 }
}

/// Tells when a cover passes the center. A finger resting between two
/// covers does not repeat it.
struct CoverFlowTicker {
    var index = 0

    mutating func passes(_ position: CGFloat, count: Int) -> Bool {
        guard count > 0, abs(position - CGFloat(index)) > 0.55 else { return false }
        let next = min(count - 1, max(0, Int(position.rounded())))
        guard next != index else { return false }
        index = next
        return true
    }
}

/// Follows the row frame by frame, coasting included, naming each cover
/// as it passes the center rather than the one the coast will end on.
final class CoverFlowMotion {
    var presented: CGFloat = 0
    var target: CGFloat = 0
    private var ticker = CoverFlowTicker()
    #if os(iOS)
    /// Made on first use; SwiftUI builds and drops many of these.
    private lazy var feedback = UISelectionFeedbackGenerator()
    private var lastTick: CFTimeInterval = 0
    #endif

    func jump(to position: CGFloat) {
        presented = position
        target = position
    }

    /// Nothing is felt when the row is merely laid out.
    func rest(at position: CGFloat) {
        jump(to: position)
        ticker.index = Int(position.rounded())
    }

    /// The row as drawn this frame, under the finger or coasting.
    func show(_ position: CGFloat, count: Int) {
        presented = position
        tick(count: count)
    }

    func tick(count: Int) {
        guard ticker.passes(presented, count: count) else { return }
        #if os(iOS)
        // A fast coast keeps single clicks apart instead of one long buzz.
        // This runs on the main actor already (gesture/animation callbacks),
        // so the feedback fires synchronously — no @Sendable closure needed.
        let now = CACurrentMediaTime()
        guard now - lastTick > 0.035 else { return }
        lastTick = now
        feedback.selectionChanged()
        feedback.prepare()
        #endif
    }

    func prepareFeedback() {
        #if os(iOS)
        feedback.prepare()
        #endif
    }
}
