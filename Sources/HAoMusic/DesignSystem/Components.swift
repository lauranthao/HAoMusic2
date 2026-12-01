import SwiftUI

// MARK: - Skeletons

struct SkeletonView: View {
    var cornerRadius: CGFloat = Theme.Radius.standard

    var body: some View {
        // Deliberately static: a page can show dozens of placeholders, and
        // a 30 Hz shimmer loop forces the whole window to composite at
        // 30 Hz while loading (the macOS skeleton stays static for the
        // same reason).
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.quaternary.opacity(0.5))
    }
}

struct SkeletonCardView: View {
    var size: CGFloat = Theme.Layout.cardSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            SkeletonView().frame(width: size, height: size)
            SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: size * 0.8, height: 12)
            SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: size * 0.5, height: 10)
        }
    }
}

struct SkeletonShelf: View {
    /// Fixed card size when the shelf it mirrors uses one (home shelves
    /// use 160pt cards); nil keeps the fitted size.
    var cardSize: CGFloat? = nil
    /// Row height of the shelf it mirrors (home cover shelves: 224/232).
    var rowHeight: CGFloat = Theme.Layout.coverShelfHeight
    /// Title-line height of the shelf it mirrors (home 22pt titles: 28).
    var titleHeight: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: 120, height: titleHeight)
            GeometryReader { geometry in
                let cardSize = cardSize ?? Theme.Layout.fittedShelfCardSize(availableWidth: geometry.size.width, leadingInset: 0)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.component) {
                        ForEach(0..<6, id: \.self) { _ in
                            SkeletonCardView(size: cardSize)
                        }
                    }
                }
            }
            .frame(height: rowHeight)
        }
    }
}

// MARK: - Staggered entrance

private enum AnimationCache {
    nonisolated(unsafe) static var animated = Set<String>()

    static func hasAnimated(_ key: String) -> Bool { animated.contains(key) }

    static func markAnimated(_ key: String) {
        if animated.count > 600 { animated.removeAll() }
        animated.insert(key)
    }
}

struct StaggeredAppearanceModifier: ViewModifier {
    let index: Int
    var itemID: String

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : Theme.Spacing.component)
            .onAppear {
                if Platform.isReduceMotionEnabled
                    || AnimationCache.hasAnimated(itemID) {
                    isVisible = true
                    return
                }
                withAnimation(AppAnimation.spring.delay(AppAnimation.stagger(for: index))) {
                    isVisible = true
                }
                AnimationCache.markAnimated(itemID)
            }
    }
}

extension View {
    func staggeredAppearance(index: Int, id: String) -> some View {
        modifier(StaggeredAppearanceModifier(index: index, itemID: id))
    }
}

// MARK: - Section header

/// Home-only type sizes (W1 visual leg): 22pt section titles and 17pt
/// cover-card titles. Kept as Theme tokens so the sizes stay in one
/// place; the shared defaults (`sectionTitle` 22pt, `cardTitle` 17pt)
/// are untouched, so Explore / Search / Library / detail pages do not
/// move. Only home call sites opt in, via `SectionHeader(largeTitle:)`
/// and `CoverCardBody(titleFont:)`.
extension Theme.Typography {
    /// Home section titles: 22pt bold (Apple Music section headers).
    static let homeSectionTitle: Font = .title2.bold()
    /// Home cover-card titles: 17pt semibold.
    static let homeCardTitle: Font = .headline.weight(.semibold)
}

struct SectionHeader: View {
    let title: LocalizedStringKey
    var subtitle: String?
    var action: (() -> Void)?
    /// Home pages use the 22pt bold title; everywhere else keeps the
    /// 22pt default. Opt-in only — existing call sites pass nothing
    /// and render exactly as before.
    var largeTitle: Bool = false

    @State private var isHovering = false

    private var titleFont: Font {
        largeTitle ? Theme.Typography.homeSectionTitle
            : Theme.Typography.sectionTitle.weight(.semibold)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let action {
                Button(action: action) {
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(title)
                            .font(titleFont)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: largeTitle ? 15 : 13, weight: .semibold))
                            // Deliberate: the chevron is a quiet affordance,
                            // not an accent action.
                            .foregroundStyle(.tertiary)
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(AppAnimation.quick) { isHovering = hovering }
                }
            } else {
                Text(title)
                    .font(titleFont)
            }
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Badges

struct PlayCountBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: Theme.Spacing.tight) {
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
            Text(Formatters.playCount(count))
                .font(Theme.Typography.badge.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, Theme.Spacing.small)
        .padding(.vertical, Theme.Spacing.tight)
        // One static fill, not a stacked scrim + live material: shelves show
        // dozens of these, and each backdrop blur is re-sampled every frame
        // while the window scales (one shared .black 0.45 overlay).
        .background(.black.opacity(0.45), in: Capsule())
    }
}

struct VIPBadge: View {
    var body: some View {
        // Was an accent #EC4949 outline with accent text (~3.7:1 on white,
        // below 4.5:1 for small text). Now white text on a solid accentDeep
        // fill: ~5.5:1 in both light and dark mode (the fill, not the page
        // background, is what the text sits on).
        Text("VIP")
            .font(Theme.Typography.badge.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, Theme.Spacing.tight)
            .padding(.vertical, Theme.Spacing.micro)
            .background(Theme.accentDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
    }
}

struct QualityTag: View {
    let text: String

    var body: some View {
        // Same fix as VIPBadge: accent text on a light surface was ~3.7:1.
        // White text on solid accentDeep is ~5.5:1 in both modes.
        Text(text)
            .font(Theme.Typography.badge.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, Theme.Spacing.tight)
            .padding(.vertical, Theme.Spacing.micro)
            .background(Theme.accentDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
    }
}

// MARK: - Hover play overlay

struct PlayOverlayButton: View {
    var visible: Bool
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Theme.accent.opacity(0.92), in: Circle())
                .shadow(color: Theme.Shadow.elevated.color, radius: Theme.Shadow.elevated.radius, x: Theme.Shadow.elevated.x, y: Theme.Shadow.elevated.y)
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        #else
        EmptyView()
        #endif
    }
}

// MARK: - Marquee

/// Scrolls text horizontally when it overflows, with faded edges.
///
/// Driven by Core Animation rather than SwiftUI. This view sits permanently in
/// the player bar, and a `repeatForever` SwiftUI animation keeps the entire view
/// graph re-rendering for as long as it runs — measured at ~15% of a core, for
/// as long as the current title happened to be long enough to scroll. A
/// `CABasicAnimation` is handed to the render server once and then costs this
/// process nothing.
struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 13
    var fontWeight: PlatformFont.Weight = .medium
    /// Takes only the width the text needs, up to what it is offered, so a
    /// view placed after it follows the text instead of the far edge.
    var hugsText = false

    var body: some View {
        MarqueeTextView.Representable(
            text: text, fontSize: fontSize, weight: fontWeight, hugsText: hugsText
        )
    }
}

final class MarqueeTextView: PlatformView {
    /// Gap between the two copies of the text.
    private static let gap: CGFloat = 32
    /// Points per second.
    private static let speed: CGFloat = 24
    /// Pause before a new title starts travelling, so it can be read first.
    private static let leadIn: CFTimeInterval = 1.6
    private static let fadeFraction = 0.06

    private let scroller = CALayer()
    private let first = CATextLayer()
    private let second = CATextLayer()
    private let fade = CAGradientLayer()

    private var text: String
    private var fontSize: CGFloat
    private var weight: PlatformFont.Weight
    private var textWidth: CGFloat = 0
    /// Guards against re-running layout on every display cycle: the host view
    /// calls layout() each frame while an animation is in flight, and tearing
    /// the animation down and rebuilding it there costs more than the SwiftUI
    /// version ever did.
    private var laidOutFor: CGSize = .zero
    private var needsMarquee: Bool { textWidth > bounds.width + 1 }

    /// `NSView.layer` is optional (needs `wantsLayer`); `UIView.layer` is not.
    /// A single optional accessor lets the shared setup code work on both.
    private var hostLayer: CALayer? { layer }

    init(text: String, fontSize: CGFloat, weight: PlatformFont.Weight) {
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        #endif
        hostLayer?.addSublayer(scroller)
        scroller.addSublayer(first)
        scroller.addSublayer(second)
        hostLayer?.mask = fade
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        for textLayer in [first, second] {
            textLayer.contentsScale = 2
            textLayer.truncationMode = .none
            textLayer.isWrapped = false
        }
        applyText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(text: String, fontSize: CGFloat, weight: PlatformFont.Weight) {
        guard text != self.text || fontSize != self.fontSize || weight != self.weight else { return }
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        applyText()
        relayout()
    }

    private var font: PlatformFont { .systemFont(ofSize: fontSize, weight: weight) }

    private var labelColor: CGColor {
        #if os(macOS)
        return NSColor.labelColor.cgColor
        #else
        return UIColor.label.cgColor
        #endif
    }

    static func textWidth(_ text: String, fontSize: CGFloat, weight: PlatformFont.Weight) -> CGFloat {
        let font = PlatformFont.systemFont(ofSize: fontSize, weight: weight)
        return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    private func applyText() {
        let font = self.font
        textWidth = Self.textWidth(text, fontSize: fontSize, weight: weight)
        for textLayer in [first, second] {
            textLayer.string = text
            textLayer.font = font
            textLayer.fontSize = fontSize
            textLayer.foregroundColor = labelColor
        }
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // A CGColor is a snapshot; unlike a dynamic NSColor it won't follow the
        // appearance on its own.
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let scale = window?.screen.scale ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #endif

    private func relayout() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        laidOutFor = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let lineHeight = ceil(font.ascender - font.descender)
        let y = ((bounds.height - lineHeight) / 2).rounded()
        first.frame = CGRect(x: 0, y: y, width: textWidth, height: lineHeight)
        second.frame = CGRect(x: textWidth + Self.gap, y: y, width: textWidth, height: lineHeight)
        second.isHidden = !needsMarquee
        scroller.anchorPoint = .zero
        scroller.bounds = CGRect(x: 0, y: 0,
                                 width: textWidth * 2 + Self.gap, height: bounds.height)
        scroller.position = .zero
        fade.frame = bounds
        fade.colors = fadeColors()
        fade.locations = fadeLocations()

        CATransaction.commit()
        restartAnimation()
    }

    private func fadeColors() -> [CGColor] {
        let opaque = PlatformColor.black.cgColor
        let clear = PlatformColor.black.withAlphaComponent(0).cgColor
        guard needsMarquee else { return [opaque, opaque, opaque, opaque] }
        return [clear, opaque, opaque, clear]
    }

    private func fadeLocations() -> [NSNumber] {
        guard needsMarquee else { return [0, 0, 1, 1] }
        return [0, NSNumber(value: Self.fadeFraction),
                NSNumber(value: 1 - Self.fadeFraction), 1]
    }

    private func restartAnimation() {
        scroller.removeAnimation(forKey: "marquee")
        guard needsMarquee, !Platform.isReduceMotionEnabled else { return }

        let distance = textWidth + Self.gap
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.byValue = -distance
        animation.duration = CFTimeInterval(distance / Self.speed)
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.beginTime = CACurrentMediaTime() + Self.leadIn
        scroller.add(animation, forKey: "marquee")
    }

    // MARK: Bridge

    struct Representable: PlatformViewRepresentable {
        let text: String
        let fontSize: CGFloat
        let weight: PlatformFont.Weight
        let hugsText: Bool

        #if os(macOS)
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarqueeTextView, context: Context) -> CGSize? {
            hugging(proposal)
        }
        #else
        func sizeThatFits(_ proposal: ProposedViewSize, uiView: MarqueeTextView, context: Context) -> CGSize? {
            hugging(proposal)
        }
        #endif

        private func hugging(_ proposal: ProposedViewSize) -> CGSize? {
            guard hugsText else { return nil }
            let needed = MarqueeTextView.textWidth(text, fontSize: fontSize, weight: weight)
            let width = proposal.width.map { min($0, needed) } ?? needed
            return CGSize(width: width, height: proposal.height ?? fontSize * 1.3)
        }

        #if os(macOS)
        func makeNSView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight)
        }
        func updateNSView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight)
        }
        #else
        func makeUIView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight)
        }
        func updateUIView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight)
        }
        #endif
    }
}

// MARK: - Shelf states

/// Inline load-failure row for a shelf section: quiet "加载失败" label +
/// the failure detail + a small bordered retry button.
///
/// The same shape the home slots used inline (HomeDiscoverySections,
/// QishuiHomeView, ExploreView): the label and the detail share
/// `Typography.secondary`, the button is `.bordered` + `.controlSize(.small)`
/// with a 44pt minimum hit area, and the row is inset to
/// `Layout.contentInset` on both sides so the label sits on the section
/// title line and the button on the column edge. Callers do not add
/// their own horizontal padding.
struct ShelfErrorRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Text("加载失败")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
            Text(message)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button("重试", action: retry)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

/// Compact empty state for a shelf section: one centred secondary line.
/// Completes the loading / error / empty trio for cover shelves and song
/// columns (loading is SkeletonShelf / SongRowsSkeleton, error is
/// ShelfErrorRow). Playlist shelves that want the full centred state use
/// EmptyStateView instead.
struct ShelfEmptyRow: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.section)
    }
}

// MARK: - Home greeting

/// Time-of-day greeting + profile entry for the home page header.
///
/// Left: the greeting in `Typography.pageTitle` (34pt bold on iOS,
/// already the Apple Music size — the font is not changed by the W1
/// visual leg) with the signed-in name / platform line under it in
/// `Typography.body`; signed out there is no second line and no login
/// slogan. Right: a 56pt circular avatar — the account photo when there
/// is a URL, otherwise the `person.crop.circle.fill` glyph in tertiary —
/// the whole circle is the tap target. Horizontal insets come from the
/// caller, like SectionHeader.
struct HomeGreetingHeader: View {
    let greeting: String
    let avatarURL: URL?
    let onPersonalTap: () -> Void

    var body: some View {
        // Top-aligned like PageTitleHeader: the greeting's top edge is
        // the row's top edge, so home sits at the same height as every
        // other page (chen 2026-12-01: the nickname under the greeting is
        // gone, and the title must line up with the other pages).
        HStack(alignment: .top, spacing: Theme.Spacing.component) {
            Text(greeting)
                .font(Theme.Typography.pageTitle)
                .lineLimit(1)
            Spacer()
            Button(action: onPersonalTap) {
                AccountAvatarImage(avatarURL: avatarURL)
            }
            .buttonStyle(.plain)
            .frame(width: 56, height: 56)
            .contentShape(Circle())
            .accessibilityLabel("个人")
            .contextMenu { AvatarPlatformMenu() }
        }
    }
}

/// The 56pt circular account avatar the home greeting and every page
/// title use: the account photo when there is a URL, otherwise the
/// `person.crop.circle.fill` glyph in tertiary. One shared view so the
/// two never drift apart (same size, same fallback, same ring).
struct AccountAvatarImage: View {
    let avatarURL: URL?

    var body: some View {
        if let avatarURL {
            CachedAsyncImage(url: avatarURL) {
                fallbackAvatar
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        } else {
            fallbackAvatar
        }
    }

    private var fallbackAvatar: some View {
        Image(systemName: "person.crop.circle.fill")
            .font(.system(size: 56))
            .foregroundStyle(.tertiary)
            .frame(width: 56, height: 56)
            .clipShape(Circle())
    }
}

/// Long-press menu on the account avatar: switch platform (chen 2026-12-01).
/// The avatar sits on every page, so it is the fastest way to switch — no
/// trip into Settings. `selectProvider` restores the platform's saved
/// account when there is one, otherwise the platform opens as guest; the
/// current platform carries the checkmark and tapping it is a no-op.
/// A failed switch (e.g. a saved session that no longer restores) shows
/// the error as a toast, the same way the manager reports a double-switch.
private struct AvatarPlatformMenu: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var manager = MusicAccountManager.shared

    var body: some View {
        ForEach(MusicProvider.allCases) { provider in
            Button {
                Task {
                    do { try await manager.selectProvider(provider) }
                    catch { ToastCenter.shared.show(error.localizedDescription) }
                }
            } label: {
                Label {
                    Text(provider.name)
                } icon: {
                    if provider == account.provider {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
    }
}

/// Big in-content page title + account avatar — the uniform title row
/// for every browsing page (the home greeting variant is
/// HomeGreetingHeader). The title sits on the content's leading edge
/// (`Theme.Layout.contentInset`, 24pt) because it lives inside the scroll
/// content: the system large title's frame starts at the navigation bar's
/// 16pt layout margin, which put its ink ~4pt left of the content
/// (measured 21.3pt vs 24pt, 2026-12-01), and no supported API moves that
/// frame — so the big title is this row, not the system one. The page
/// keeps its `.navigationTitle` + `.inline`, so the small title still
/// shows in the collapsed bar (and macOS still reads the band title from
/// (and macOS still reads the band title from
/// it). The avatar is the same 56pt account avatar as home, and taps to
/// the same place: the Settings sheet when signed in, the login sheet
/// when signed out. The row is top-aligned: the title's top edge sits on
/// the row's top edge, exactly where home's greeting starts — a centred
/// row put the single-line title ~9pt below the greeting (measured on
/// chen's phone, 2026-12-01: 我的 top 413px vs 下午好 top 386px). Set
/// `showAvatar` false on 我的: its profile card below already carries
/// the 72pt avatar, and the title keeps its height either way — the
/// row top is the title top, avatar or not.
struct PageTitleHeader: View {
    let title: String
    var showAvatar: Bool = true

    @EnvironmentObject private var account: AccountStore
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @Environment(\.openLogin) private var openLogin

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.component) {
            Text(title)
                .font(Theme.Typography.pageTitle)
                .lineLimit(1)
            Spacer()
            if showAvatar {
                Button(action: onPersonalTap) {
                    AccountAvatarImage(avatarURL: account.profile?.avatarUrl.flatMap { URL(string: $0) })
                }
                .buttonStyle(.plain)
                .frame(width: 56, height: 56)
                .contentShape(Circle())
                .accessibilityLabel("个人")
                .contextMenu { AvatarPlatformMenu() }
            }
        }
    }

    private func onPersonalTap() {
        if account.isLoggedIn {
            presentSettingsSheet()
        } else {
            openLogin()
        }
    }
}

/// Time-of-day greeting text only — never carries a name.
enum HomeGreeting {
    static func text(for date: Date = Date()) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<12:
            return "早上好"
        case 12..<18:
            return "下午好"
        default:
            return "晚上好"
        }
    }
}
