#if os(macOS)
import Foundation

@MainActor
final class AutoMixDebugModel: ObservableObject {
    static let shared = AutoMixDebugModel()

    /// How many finished seams the panel keeps.
    static let seamHistoryLimit = 3

    /// The panel window is open. False is the normal case, and then every
    /// recorder below writes `live` and returns without touching the published
    /// snapshot — no observable change, so SwiftUI schedules nothing for a
    /// window nobody has opened, and no timer exists to stop.
    private(set) var isActive = false

    /// What the panel draws.
    @Published private(set) var snapshot = AutoMixDebugSnapshot()

    /// The copy the recorders write. Kept up to date even while closed, so
    /// opening the window shows the truth immediately rather than blank fields
    /// waiting for the next state change.
    private var live = AutoMixDebugSnapshot()

    /// The pre-render state as the panel prints it, readable whether or not the
    /// window is open — the seam recorder freezes it into its history row, and
    /// history has to be right even for seams heard before the panel opened.
    var currentPrerenderLabel: String { live.prerender.label }

    /// Test hook: the history as recorded, without opening a window to publish it.
    var currentSeamsForTesting: [AutoMixDebugSeam] { live.seams }

    // MARK: - Debug overrides

    /// **Force beat switch**: plan every following seam as if the pair had
    /// cleared the admission gates, so a listening test can hear a beat match
    /// on demand instead of hunting the library for a pair that passes.
    ///
    /// Published because these are controls, not mirrors — flipping one must
    /// move its checkbox and its badge.
    ///
    /// **Persisted across launches** (a reversal of the original design, at the
    /// listening owner's request 2026-08-31: a week of package swaps kept
    /// silently resetting the score toggle, and hours of listening were spent
    /// on a configuration nobody had chosen). The original worry — an override
    /// surviving a relaunch being mistaken for an organic result — is covered
    /// by the badges: every seam mark and every panel row names the overrides
    /// that were live when it was made.
    @Published private(set) var overrides = AutoMixDebugModel.restoredOverrides()

    private static let overridesKey = "automix.debug.overrides"

    private static func restoredOverrides() -> AutoMixOverrides {
        #if DEBUG
        guard let data = UserDefaults.standard.data(forKey: overridesKey),
              let stored = try? JSONDecoder().decode(AutoMixOverrides.self, from: data)
        else {
            // First run (nothing stored): the listening machine wants the
            // score path audible by default — that is what the panel exists
            // to evaluate. Everything else starts off, as always.
            var fresh = AutoMixOverrides()
            fresh.enableScore = true
            fresh.enableIntent = true
            // Nothing about playback changes; what changes is whether the next
            // "the deck went quiet" report can be answered at all.
            fresh.verboseEngineTrace = true
            // The level pair ships on here for the same reason: the listening
            // machine is where "everything sounds underwater" was reported, so
            // it is where the fix has to be the default and the *old* behaviour
            // the thing you have to ask for.
            fresh.enableBodyLevel = true
            fresh.enableSeamLevel = true
            // Third of the level trio, and the one that gives the other two
            // back the headroom they spent: without it the deepened pads make
            // seams 3 dB quieter than the bodies the raised target just
            // brightened.
            fresh.enableMasterLimiter = true
            return fresh
        }
        return stored
        #else
        // Release builds have no panel to change these from, so a stored value
        // would be a setting nobody can reach: always start from the tuned
        // audible defaults, with the diagnostic trace (a ring spill per seam
        // and an output capture per track) off.
        var shipped = AutoMixOverrides()
        shipped.enableScore = true
        shipped.enableIntent = true
        shipped.enableBodyLevel = true
        shipped.enableSeamLevel = true
        shipped.enableMasterLimiter = true
        return shipped
        #endif
    }

    /// Go through `PlayerService.setOverrides` instead of calling this: the
    /// flags alone leave the seam that is *already* armed on its old plan, and
    /// the whole point of an override is to hear the next one.
    func writeOverrides(_ new: AutoMixOverrides) {
        guard overrides != new else { return }
        overrides = new
        if !new.forceBeatMatch { setForceNote(nil) }
        if let data = try? JSONEncoder().encode(new) {
            UserDefaults.standard.set(data, forKey: Self.overridesKey)
        }
    }

    /// How the seam a replay just re-planned differs from the one it was asked
    /// to reproduce. Nil when they match, which is the expected case — the
    /// analyses are cached, so the planner should decide identically.
    @Published private(set) var replayDiff: String?

    func setReplayDiff(_ diff: String?) { replayDiff = diff }

    /// Feedback lines written this session. Published so the count next to the
    /// mark buttons moves as they are pressed.
    @Published private(set) var markCount = 0

    func countMark() { markCount += 1 }

    /// Set by the planner path when the override was on. See `snapshot.forceNote`.
    func setForceNote(_ note: String?) {
        guard live.forceNote != note else { return }
        live.forceNote = note
        publish()
    }

    private init() {}

    func activate() {
        isActive = true
        snapshot = live
    }

    func deactivate() {
        isActive = false
    }

    private func publish() {
        guard isActive else { return }
        snapshot = live
    }

    // MARK: - Recorders

    func setNow(_ now: AutoMixDebugNow) {
        guard live.now != now else { return }
        live.now = now
        publish()
    }

    func setNextTitle(_ title: String?, stage: AutoMixPrefetchStage) {
        // A new target wipes whatever the previous one's analysis said; the
        // fields are only meaningful together with the title above them.
        if live.next.title != title { live.next = AutoMixDebugNext(title: title) }
        live.next.stage = stage
        publish()
    }

    func setOrder(_ order: AutoMixDebugOrder) {
        guard live.order != order else { return }
        live.order = order
        publish()
    }

    func setNextStage(_ stage: AutoMixPrefetchStage) {
        live.next.stage = stage
        publish()
    }

    func setNextAnalysis(_ analysis: TrackAnalysis?, localURL: URL?) {
        live.next.stage = analysis == nil
            ? .deferred("no analysis — AutoMix off, or the analyzer declined")
            : .analyzed
        live.next.bpm = analysis?.bpm
        live.next.bpmConfidence = analysis?.bpmConfidence
        live.next.key = analysis.flatMap(AutoMixDebugFormat.key)
        live.next.lufs = analysis?.referenceLoudness
        live.next.sectionCount = analysis?.sections.count
        live.next.structureConfidence = analysis?.structureConfidence
        live.next.hasLyricSidecar = localURL.map(AutoMixDebugFormat.hasLyricSidecar) ?? false
        publish()
    }

    func clearNext() {
        live.next = AutoMixDebugNext()
        publish()
    }

    func setPlan(_ plan: AutoMixDebugPlan?) {
        guard live.plan != plan else { return }
        live.plan = plan
        publish()
    }

    /// The arm-time score verdict. `nil` is "the score compiled", or "there was
    /// no score" — both of which the row prints from the plan instead.
    func setScoreRefusal(_ reason: String?) {
        guard live.scoreRefusal != reason else { return }
        live.scoreRefusal = reason
        publish()
    }

    /// The splice's alignment, mirrored from `SeamLatencyStore`. Pushed by
    /// `PlayerService`'s observer rather than pulled, because the numbers are
    /// produced on the engine's queue and a measurement hop, minutes apart,
    /// with nothing else ticking between them.
    func setSeamLatency(_ report: SeamLatencyStore.Report) {
        guard live.seamLatency != report else { return }
        live.seamLatency = report
        publish()
    }

    func setPrerender(_ state: AutoMixPrerenderState) {
        guard live.prerender != state else { return }
        live.prerender = state
        publish()
    }

    func recordSeam(_ seam: AutoMixDebugSeam) {
        live.seams.insert(seam, at: 0)
        if live.seams.count > Self.seamHistoryLimit {
            live.seams.removeLast(live.seams.count - Self.seamHistoryLimit)
        }
        publish()
    }
}
#endif
