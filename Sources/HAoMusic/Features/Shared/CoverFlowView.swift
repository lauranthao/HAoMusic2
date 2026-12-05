import SwiftUI

struct CoverFlowItem: Identifiable, Equatable {
    let id: String
    /// Resolved into a URL only for the covers in sight.
    let cover: String?
    /// Finds the cover of a playlist listed without one.
    var playlistID: Int? = nil
    let title: String
    let subtitle: String
    let providers: [MusicProvider]
    let target: CoverFlowTarget

    var coverURL: URL? { cover?.resizedImageURL(768) }
}

/// The iPod's row of covers. It draws on black, whatever the app's appearance.
struct CoverFlowView: View {
    let items: [CoverFlowItem]
    /// The cover to start from.
    let initial: String?
    /// Kept free below the row for floating controls.
    var bottomInset: CGFloat = 0
    /// The caption and the play control; hidden while one row turns into another.
    var showsControls = true
    /// The centered cover. Told rather than bound, so passing covers redraws only this view.
    let onFocus: (String) -> Void
    let onPlay: (CoverFlowItem) -> Void
    let onOpen: (CoverFlowItem) -> Void

    @State private var selection: String?
    @State private var selectedIndex = 0
    @GestureState private var isTouching = false
    @State private var isVisible = false
    @State private var position: CGFloat = 0
    @State private var motion = CoverFlowMotion()
    @State private var dragOrigin: CGFloat?
    @State private var isPlaced = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    /// Black in dark mode, white in light.
    private var floor: CGFloat { CoverFlowReflection.floor(colorScheme) }

    var body: some View {
        GeometryReader { proxy in
            let geometry = CoverFlowGeometry(size: CGSize(width: proxy.size.width, height: max(1, proxy.size.height - bottomInset)))
            ZStack(alignment: .top) {
                CoverFlowStage(position: position, showsControls: showsControls, items: items, geometry: geometry, motion: motion, floor: floor,
                               onPlay: { index in if items.indices.contains(index) { onPlay(items[index]) } },
                               onTap: tap)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                caption
                    .frame(maxWidth: max(0, proxy.size.width - 160))
                    .padding(.top, geometry.center.y + geometry.side / 2 + 14)
                    .opacity(showsControls ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(drag(geometry))
        }
        .background(Color(white: floor))
        .clipped()
        .onAppear {
            isVisible = true
            place()
        }
        .onDisappear { isVisible = false }
        .onChange(of: isTouching) { touching in
            // A cancelled touch never reports its end.
            guard !touching, dragOrigin != nil else { return }
            DispatchQueue.main.async {
                guard dragOrigin != nil else { return }
                dragOrigin = nil
                settle(velocity: 0)
            }
        }
        .onChange(of: items) { _ in place() }
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            move(to: motion.target.rounded() + (direction == .increment ? 1 : -1))
        }
    }

    private var selected: CoverFlowItem? { items.indices.contains(selectedIndex) ? items[selectedIndex] : items.first }

    /// Follows the row frame by frame, coasting included, naming each cover as it passes
    /// the center rather than the one the coast will end on.
    private var caption: some View {
        CoverFlowLiveCaption(position: position, items: items)
            .accessibilityElement(children: .combine)
    }

    private var lastIndex: CGFloat { CGFloat(max(0, items.count - 1)) }

    private func place() {
        let start = isPlaced ? selection : initial
        let index = items.firstIndex { $0.id == start } ?? (isPlaced ? Int(min(lastIndex, max(0, motion.target.rounded()))) : 0)
        isPlaced = true
        guard dragOrigin == nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { position = CGFloat(index) }
        motion.rest(at: CGFloat(index))
        publish(CGFloat(index))
    }

    private func tap(_ index: Int) {
        guard items.indices.contains(index) else { return }
        if abs(motion.presented - CGFloat(index)) < 0.5 { onOpen(items[index]) } else { move(to: CGFloat(index)) }
    }

    private func drag(_ geometry: CoverFlowGeometry) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                let origin = dragOrigin ?? motion.presented
                if dragOrigin == nil { motion.prepareFeedback() }
                dragOrigin = origin
                follow(origin - value.translation.width / geometry.dragStep)
            }
            .onEnded { value in
                dragOrigin = nil
                // SwiftUI predicts a quarter second ahead of the release.
                settle(velocity: -(value.predictedEndTranslation.width - value.translation.width) / geometry.dragStep / 0.25)
            }
    }

    /// Past either end the row follows reluctantly.
    private func follow(_ next: CGFloat) {
        let bounded = min(lastIndex, max(0, next))
        let target = bounded + (next - bounded) * 0.25
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { position = target }
        motion.jump(to: target)
        motion.tick(count: items.count)
        publish(target)
    }

    /// Coasts to the cover the release speed reaches.
    private func settle(velocity: CGFloat) {
        let from = motion.presented
        move(to: (from + velocity * 0.22).rounded(), velocity: velocity)
    }

    private func move(to target: CGFloat, velocity: CGFloat = 0) {
        let target = min(lastIndex, max(0, target))
        let from = motion.presented
        motion.target = target
        publish(target)
        if reduceMotion {
            follow(target)
            return
        }
        let distance = target - from
        guard distance != 0 else { position = target; return }
        // Critically damped, so the row never swings past its cover.
        let frequency: Double = abs(distance) > 4 ? 7 : 10
        let initial = max(-frequency, min(frequency, Double(velocity / distance)))
        withAnimation(.interpolatingSpring(mass: 1, stiffness: frequency * frequency, damping: 2 * frequency, initialVelocity: initial)) {
            position = target
        }
    }

    private func publish(_ position: CGFloat) {
        guard !items.isEmpty else { return }
        let index = min(items.count - 1, max(0, Int(position.rounded())))
        let id = items[index].id
        if selectedIndex != index { selectedIndex = index }
        guard selection != id else { return }
        selection = id
        onFocus(id)
    }
}

/// The caption of whichever cover is centered this frame. Animatable like the row, so a
/// coast that moves the row moves the caption through the same covers at the same time.
private struct CoverFlowLiveCaption: View, Animatable {
    var position: CGFloat
    let items: [CoverFlowItem]

    var animatableData: CGFloat {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        if !items.isEmpty {
            let item = items[min(items.count - 1, max(0, Int(position.rounded())))]
            CoverFlowCaption(title: item.title, subtitle: item.subtitle)
        }
    }
}

/// What the row shows this frame; a new touch takes over from here.
private struct CoverFlowStage: View, Animatable {
    var position: CGFloat
    let showsControls: Bool
    let items: [CoverFlowItem]
    let geometry: CoverFlowGeometry
    let motion: CoverFlowMotion
    let floor: CGFloat
    let onPlay: (Int) -> Void
    let onTap: (Int) -> Void

    var animatableData: CGFloat {
        get { position }
        set {
            position = newValue
            motion.show(newValue, count: items.count)
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(entries, id: \.item.id) { entry in
                let distance = CGFloat(entry.index) - position
                CoverFlowCover(item: entry.item, side: geometry.side, floor: floor)
                    .equatable()
                    .overlay(Color(white: floor).opacity(geometry.dimming(distance)).allowsHitTesting(false))
                    // Touches go through the turn as well, so overlapping covers take their own.
                    .contentShape(Rectangle())
                    .onTapGesture { onTap(entry.index) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: "\(entry.item.title), \(entry.item.subtitle)"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onTap(entry.index) }
                    .overlay(alignment: .topTrailing) {
                        if abs(distance) < 0.5 {
                            CoverFlowPlayButton(target: entry.item.target, side: geometry.side) { onPlay(entry.index) }
                                .opacity(showsControls ? Double(1 - abs(distance) * 2) : 0)
                        }
                    }
                    .projectionEffect(ProjectionTransform(geometry.transform(distance)))
                    .offset(x: geometry.center.x - geometry.side / 2 + geometry.x(distance),
                            y: geometry.center.y - geometry.side / 2)
                    .zIndex(-Double(abs(distance)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var entries: [(index: Int, item: CoverFlowItem)] {
        geometry.visible(around: position, count: items.count).map { ($0, items[$0]) }
    }
}

/// A cover standing on a dark, polished floor. Only its transform changes while
/// the row moves.
private struct CoverFlowCover: View, Equatable {
    let item: CoverFlowItem
    let side: CGFloat
    let floor: CGFloat

    var body: some View {
        VStack(spacing: 1) {
            face
                .overlay(alignment: .topLeading) { CoverFlowProviderMarks(providers: item.providers, side: side) }
            Color(white: floor)
                .frame(width: side, height: side * CoverFlowGeometry.reflectionRatio)
                .overlay(alignment: .top) { face.scaleEffect(x: 1, y: -1) }
                .overlay {
                    LinearGradient(stops: CoverFlowReflection.stops.map {
                                       .init(color: Color(white: floor).opacity($0.opacity), location: $0.location)
                                   },
                                   startPoint: .top, endPoint: .bottom)
                }
                .clipped()
                .allowsHitTesting(false)
        }
        .frame(width: side)
        .background(Color(white: floor))
    }

    private var face: some View {
        CoverFlowArtwork(item: item) {
            ZStack {
                Color(white: CoverFlowReflection.placeholder(floor: floor))
                Image(systemName: "music.note")
                    .font(.system(size: side * 0.2, weight: .medium))
                    .foregroundStyle(Color(white: Double(1 - floor)).opacity(0.25))
            }
        }
        .frame(width: side, height: side)
        .clipped()
    }
}

private struct CoverFlowArtwork<Placeholder: View>: View {
    let item: CoverFlowItem
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        CachedAsyncImage(url: item.coverURL, animated: false, placeholder: placeholder)
    }
}

/// HAo's own platform marks: one small text pill per platform, with the
/// platform's short name. No glyph paths — text only, drawn in HAo's style.
struct CoverFlowProviderMarks: View {
    let providers: [MusicProvider]
    var side: CGFloat = 200

    var body: some View {
        if !providers.isEmpty {
            HStack(spacing: 4) {
                ForEach(providers, id: \.self) { provider in
                    Text(provider.shortName)
                        .font(.system(size: max(9, side * 0.045), weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.45), in: Capsule())
                }
            }
            .padding(6)
        }
    }
}

struct CoverFlowCaption: View {
    let title: String
    let subtitle: String
    @Environment(\.colorScheme) private var colorScheme

    /// The captions' grays on a floor of the given gray.
    static func ink(floor: CGFloat) -> (title: Double, subtitle: Double) {
        floor < 0.5 ? (1, 0.65) : (0, 0.4)
    }

    var body: some View {
        let floor = CoverFlowReflection.floor(colorScheme)
        let ink = Self.ink(floor: floor)
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color(white: ink.title))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Color(white: ink.subtitle))
        }
        .lineLimit(1)
        .shadow(color: Color(white: floor).opacity(0.8), radius: 4)
    }
}

extension CoverFlowItem {
    /// One card per song, in the page's order. A song listed twice keeps two
    /// cards, so the row never collapses a repeat onto the first one.
    static func songs(_ songs: PhoneFlowSongs) -> [CoverFlowItem] {
        var seen: [Int: Int] = [:]
        return songs.tracks.map { track in
            let repeats = seen[track.id, default: 0]
            seen[track.id] = repeats + 1
            let cover = track.album.picUrl?.isEmpty == false ? track.album.picUrl : songs.cover
            return CoverFlowItem(id: repeats == 0 ? String(track.id) : "\(track.id)#\(repeats)", cover: cover,
                                 title: track.name, subtitle: track.artistNames, providers: [], target: .track(track.id))
        }
    }
}
