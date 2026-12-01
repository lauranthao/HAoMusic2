import CoreText
import QuartzCore
import SwiftUI

/// The active lyric line, drawn imperatively.
///
/// The wipe used to ride a `TimelineView`: a SwiftUI value changed on every
/// display frame, so SwiftUI re-measured the line — and the page's whole
/// layout chain above it — for as long as a verbatim line was on screen,
/// worth ~40% of a core to fade a handful of glyphs (the vinyl learnt the
/// same lesson). A display link now advances the per-character opacities and
/// redraws the Core Text line directly: the geometry never changes, so the
/// layout above it never hears a frame.
struct KaraokeLyricLine: PlatformViewRepresentable {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var color: Color = .white
    var alignment: NSTextAlignment = .left
    var rounded: Bool = false
    /// The wipe only advances while this reads true; otherwise the line stays
    /// frozen exactly where it was.
    let playing: Bool

    #if os(macOS)
    func makeNSView(context: Context) -> KaraokeLineView {
        let view = KaraokeLineView()
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing)
        return view
    }

    func updateNSView(_ view: KaraokeLineView, context: Context) {
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: KaraokeLineView, context: Context) -> CGSize? {
        KaraokeLineView.fittedSize(line: line, size: size, weight: weight,
                                   alignment: alignment, rounded: rounded,
                                   width: proposal.width)
    }
    #else
    func makeUIView(context: Context) -> KaraokeLineView {
        let view = KaraokeLineView()
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing)
        return view
    }

    func updateUIView(_ view: KaraokeLineView, context: Context) {
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: KaraokeLineView, context: Context) -> CGSize? {
        KaraokeLineView.fittedSize(line: line, size: size, weight: weight,
                                   alignment: alignment, rounded: rounded,
                                   width: proposal.width)
    }
    #endif
}

/// What the line draws, shared by both platforms' hosts: rebuilds the
/// attributed line from the current playback time, one wipe step at a time.
@MainActor
private struct KaraokeLineContent {
    private var line: LyricLine?
    private var words: [LyricWord] = []
    private var style: RubyAttributedString.Style?
    private var lastQuantizedAlphas: [Int] = []
    /// The inputs the live style was built from. SwiftUI re-evaluates the
    /// host on every state change above it and calls `update` with the same
    /// values; rebuilding the style and clearing the wipe's dedup state on
    /// each of those calls would throw away the 1/64-step check and force a
    /// full redraw of a line that has not moved. Only a real input change
    /// rebuilds.
    private var lastLine: LyricLine?
    private var lastWords: [LyricWord] = []
    private var lastSize: CGFloat = 0
    private var lastWeight: PlatformFont.Weight?
    private var lastColor: PlatformColor?
    private var lastAlignment: NSTextAlignment = .left
    private var lastRounded = false

    /// Rebuilds the style when any input moved; returns whether it did.
    @discardableResult
    mutating func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                         weight: Font.Weight, color: PlatformColor,
                         alignment: NSTextAlignment, rounded: Bool) -> Bool {
        let platformWeight = weight.platform
        guard line != lastLine || words != lastWords || size != lastSize
                || lastWeight.map({ $0 != platformWeight }) ?? true
                || lastColor.map({ $0 != color }) ?? true
                || alignment != lastAlignment || rounded != lastRounded
        else { return false }
        lastLine = line
        lastWords = words
        lastSize = size
        lastWeight = platformWeight
        lastColor = color
        lastAlignment = alignment
        lastRounded = rounded
        self.line = line
        self.words = words
        lastQuantizedAlphas = []
        style = RubyAttributedString.Style(
            size: size,
            weight: weight.platform,
            color: color,
            rubyColor: color.withAlphaComponent(color.cgColor.alpha * 0.72),
            rubyScale: 0.5,
            alignment: alignment,
            rounded: rounded
        )
        return true
    }

    func attributed(at time: TimeInterval) -> NSAttributedString? {
        guard let line, let style else { return nil }
        let alphas = LyricMainText.alphas(for: line, words: words, at: time)
        return RubyAttributedString.make(segments(for: line), style: style, alphas: alphas)
    }

    /// Whether the wipe has visibly moved since the last redraw, judged in
    /// 1/64 alpha steps: the line holds still for whole seconds at a time, and
    /// there is no reason to rebuild the Core Text line on those frames.
    mutating func wipeHasMoved(at time: TimeInterval) -> Bool {
        guard let line, !words.isEmpty else { return false }
        let quantized = LyricMainText.alphas(for: line, words: words, at: time)
            .map { Int(($0 * 64).rounded()) }
        guard quantized != lastQuantizedAlphas else { return false }
        lastQuantizedAlphas = quantized
        return true
    }

    func fittedSize(width: CGFloat?) -> CGSize? {
        guard let line, let style else { return nil }
        let attributed = RubyAttributedString.make(segments(for: line), style: style)
        guard let proposed = width, proposed.isFinite, proposed > 0 else {
            let fitted = RubyAttributedString.fittedSize(attributed, width: .greatestFiniteMagnitude)
            return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        }
        let fitted = RubyAttributedString.fittedSize(attributed, width: proposed)
        return CGSize(width: proposed, height: ceil(fitted.height))
    }

    /// The line's runs — the furigana segments when the reader has chosen
    /// them, else the plain text; the wipe rides either.
    private func segments(for line: LyricLine) -> [RubySegment] {
        if SettingsManager.shared.lyricsAnnotation == .furigana, let furigana = line.furigana {
            return furigana
        }
        return [RubySegment(line.text)]
    }
}

#if os(macOS)
/// The host for a karaoke line: draws the line, and runs a display link that
/// redraws it at up to 60 fps while the wipe is advancing.
final class KaraokeLineView: NSView {
    private var content = KaraokeLineContent()
    private var playing = false
    private var displayLink: CADisplayLink?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                weight: Font.Weight, color: Color, alignment: NSTextAlignment,
                rounded: Bool, playing: Bool) {
        let changed = content.update(line: line, words: words, size: size, weight: weight,
                       color: PlatformColor(color), alignment: alignment,
                       rounded: rounded)
        let playingChanged = playing != self.playing
        if playingChanged {
            self.playing = playing
            if playing {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        if changed || playingChanged {
            needsDisplay = true
        }
    }

    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool,
                           width: CGFloat?) -> CGSize? {
        var content = KaraokeLineContent()
        content.update(line: line, words: [], size: size, weight: weight,
                       color: .white, alignment: alignment, rounded: rounded)
        return content.fittedSize(width: width)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if playing {
            startDisplayLink()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let attributed = content.attributed(at: PlayerService.shared.livePlaybackTime)
        else { return }
        RubyAttributedString.draw(attributed, in: bounds, context: context)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        // The wipe used to be capped at 30 fps with a hand-rolled 1/30
        // throttle. The throttle is a second pacer on top of the display
        // link: a callback that arrives slightly early gets dropped, and
        // the wipe runs at half rate. Let the link set the pace at up to
        // 60 fps; the 1/64-step check still skips frames whose opacities
        // have not moved.
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        if #available(macOS 14.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard content.wipeHasMoved(at: PlayerService.shared.livePlaybackTime) else { return }
        needsDisplay = true
    }
}
#else
/// The host for a karaoke line: draws the line, and runs a display link that
/// redraws it at up to 60 fps while the wipe is advancing.
final class KaraokeLineView: UIView {
    private var content = KaraokeLineContent()
    private var playing = false
    private var displayLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // The wipe redraws itself through the display link; the view only
        // needs a fresh draw when its size actually changes (see
        // `layoutSubviews`). `.redraw` redrew on every bounds change,
        // including the ones the size animation drives each frame.
        contentMode = .topLeft
        contentScaleFactor = max(2, traitCollection.displayScale)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                weight: Font.Weight, color: Color, alignment: NSTextAlignment,
                rounded: Bool, playing: Bool) {
        let changed = content.update(line: line, words: words, size: size, weight: weight,
                       color: PlatformColor(color), alignment: alignment,
                       rounded: rounded)
        let playingChanged = playing != self.playing
        if playingChanged {
            self.playing = playing
            if playing {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        if changed || playingChanged {
            setNeedsDisplay()
        }
    }

    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool,
                           width: CGFloat?) -> CGSize? {
        var content = KaraokeLineContent()
        content.update(line: line, words: [], size: size, weight: weight,
                       color: .white, alignment: alignment, rounded: rounded)
        return content.fittedSize(width: width)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if playing {
            startDisplayLink()
        }
    }

    /// The size this view last drew at. With `contentMode = .topLeft` the
    /// system no longer redraws on bounds changes, so the view redraws
    /// itself — but only when the size actually moved, not on every layout
    /// pass the highlight animation triggers.
    private var drawnSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != drawnSize else { return }
        drawnSize = bounds.size
        setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        contentScaleFactor = max(2, traitCollection.displayScale)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let attributed = content.attributed(at: PlayerService.shared.livePlaybackTime)
        else { return }
        context.saveGState()
        context.textMatrix = .identity
        // Core Text draws bottom-up; UIKit hands over a top-down context.
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        RubyAttributedString.draw(attributed, in: bounds, context: context)
        context.restoreGState()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        // The wipe used to be capped at 30 fps with a hand-rolled 1/30
        // throttle. The throttle is a second pacer on top of the display
        // link: a callback that arrives slightly early gets dropped, and
        // the wipe runs at half rate. Let the link set the pace at up to
        // 60 fps; the 1/64-step check still skips frames whose opacities
        // have not moved.
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard content.wipeHasMoved(at: PlayerService.shared.livePlaybackTime) else { return }
        setNeedsDisplay()
    }
}
#endif
// MARK: - SwiftUI karaoke line (iOS 17+ / macOS 14+)

/// The sung line, lit character by character in pure SwiftUI.
///
/// `TextRenderer` draws the line without re-measuring it: the renderer
/// value (the per-character opacities) changes every frame, but the
/// layout above it never hears a frame — the same reason the native
/// host exists. A `TimelineView` drives the wipe at the display rate
/// (up to 60 fps) while the song plays; paused, the line renders once
/// and holds still. Furigana lines never reach this view — SwiftUI
/// Text has no ruby layout, so `LyricMainText` keeps those on the
/// native host.
@available(iOS 17, macOS 14, *)
struct KaraokeSwiftUILine: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var color: Color = .white
    var alignment: NSTextAlignment = .left
    /// The wipe only advances while this reads true; otherwise the line
    /// stays frozen exactly where it was.
    let playing: Bool

    var body: some View {
        Group {
            if playing {
                TimelineView(.animation) { _ in lineText }
            } else {
                lineText
            }
        }
    }

    private var lineText: some View {
        karaokeText
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .multilineTextAlignment(alignment.textAlignment)
            .frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
            .textRenderer(KaraokeCharRenderer(alphas: currentAlphas))
    }

    /// One opacity per character at the live playback time. The floor
    /// here is 0.34 (round 3), not the native host's 0.28.
    private var currentAlphas: [Double] {
        LyricMainText.alphas(
            for: line, words: words,
            at: PlayerService.shared.livePlaybackTime, unsung: 0.34
        )
    }

    /// The line as one `Text` per character, each carrying its own
    /// index so the renderer can light it independently.
    private var karaokeText: Text {
        line.text.enumerated().reduce(Text("")) { partial, pair in
            partial + Text(String(pair.element))
                .customAttribute(KaraokeCharIndex.self, value: pair.offset)
        }
    }
}

/// Marks one character's index inside the karaoke line.
@available(iOS 17, macOS 14, *)
private struct KaraokeCharIndex: TextAttribute {
    typealias Value = Int
}

/// Lights each character from its wipe opacity (0.34 → 1) and lifts it
/// 1.5pt as it lights up. Unsung characters sit at the 0.34 floor.
@available(iOS 17, macOS 14, *)
private struct KaraokeCharRenderer: TextRenderer {
    var alphas: [Double]

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for run in layout.flattenedRuns() {
            guard let index = run[KaraokeCharIndex.self] else {
                run.draw(in: &context)
                continue
            }
            let alpha = index < alphas.count ? alphas[index] : 0.34
            let lift = 1.5 * CGFloat((alpha - 0.34) / 0.66)
            context.opacity = alpha
            context.translateBy(x: 0, y: -lift)
            run.draw(in: &context)
            context.translateBy(x: 0, y: lift)
            context.opacity = 1
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, text: TextProxy) -> CGSize {
        text.sizeThatFits(proposal)
    }
}

@available(iOS 17, macOS 14, *)
private extension NSTextAlignment {
    var textAlignment: TextAlignment {
        switch self {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }
}
