import SwiftUI

/// Shared collection header (layout follows the reference design, with
/// chen's approval; code written for HAo Music's types).
/// Phone only: iPad/desktop keep their own wide headers (DetailWideHeader).
/// Cover color bleeds behind the whole page: the detail tint is a
/// page-background layer (.detailArtworkBackground, applied to the page),
/// and the scheme flip applies to the whole page.
struct PlaylistDetailHero<Actions: View>: View {
    let coverURL: String?
    let title: String
    /// Nil/empty hides the subtitle row (and its avatar) instead of
    /// inventing a creator or a generic type word.
    let subtitle: String?
    let avatarURL: String?
    /// Nil/empty hides the metadata line.
    let metadataText: String?
    var circularArtwork = false
    var showsAvatar = true
    /// False hides the artwork entirely (e.g. the logged-out 我的 hero,
    /// which has no avatar at all and must not show a grey circle).
    var showsArtwork = true
    /// When set, the subtitle is a tappable link to this destination.
    var subtitleDestination: Destination? = nil
    /// While loading, the hero keeps its geometry and shows skeletons
    /// (title / subtitle / metadata / actions) instead of popping in late.
    var isLoading = false
    @ViewBuilder var actions: () -> Actions

    @State private var availableWidth: CGFloat = 320

    private var heroSize: CGFloat { min(availableWidth * 0.68, 340) }

    var body: some View {
        VStack(spacing: 0) {
            if isLoading {
                loadingBody
            } else {
                loadedBody
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.section)
        .padding(.bottom, Theme.Spacing.section)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }

    private var loadedBody: some View {
        Group {
            if showsArtwork {
                artwork
                    .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
                    .accessibilityHidden(true)
            }

            Text(title)
                .font(Theme.Typography.detailHeroTitle)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, Theme.Spacing.group)
                .padding(.horizontal, Theme.Layout.contentInset)

            if let subtitle, !subtitle.isEmpty {
                HStack(spacing: Theme.Spacing.small) {
                    if showsAvatar, let avatarURL {
                        CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                    }
                    if let subtitleDestination {
                        NavigationLink(value: subtitleDestination) {
                            Text(subtitle)
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(subtitle)
                    }
                }
                .font(Theme.Typography.secondary)
                .lineLimit(1)
                .padding(.top, Theme.Spacing.small)
                .padding(.horizontal, Theme.Layout.contentInset)
            }

            if let metadataText, !metadataText.isEmpty {
                Text(metadataText)
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.top, Theme.Spacing.small)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }

            actions()
                .padding(.top, Theme.Spacing.component)
        }
    }

    private var loadingBody: some View {
        Group {
            if showsArtwork {
                SkeletonView(cornerRadius: circularArtwork ? heroSize / 2 : Theme.Radius.large)
                    .frame(width: heroSize, height: heroSize)
                    .accessibilityHidden(true)
            }

            // Bar heights match the real line heights (22pt title ≈ 28,
            // 15pt secondary ≈ 20) so the hero does not jump when it loads.
            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 180, height: 28)
                .padding(.top, Theme.Spacing.group)
                .padding(.horizontal, Theme.Spacing.component)

            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 120, height: 20)
                .padding(.top, Theme.Spacing.small)

            SkeletonView(cornerRadius: Theme.Radius.badge)
                .frame(width: 160, height: 20)
                .padding(.top, Theme.Spacing.small)

            VStack(spacing: Theme.Spacing.control) {
                HStack(spacing: Theme.Spacing.control) {
                    SkeletonView(cornerRadius: 30).frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60)
                    SkeletonView(cornerRadius: 30).frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60)
                }
                HStack(spacing: Theme.Spacing.control) {
                    SkeletonView(cornerRadius: 30).frame(width: 60, height: 60)
                    SkeletonView(cornerRadius: 30).frame(width: 60, height: 60)
                    SkeletonView(cornerRadius: 30).frame(width: 60, height: 60)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .frame(maxWidth: 328)
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.top, Theme.Spacing.component)
        }
    }

    private var artwork: some View {
        let size = heroSize
        let shape = RoundedRectangle(cornerRadius: circularArtwork ? size / 2 : Theme.Radius.large,
                                     style: .continuous)
        return RetryableArtworkImage(url: coverURL?.resizedImageURL(1536))
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
    }
}

/// Artwork with distinct loading / loaded / failed states. The default
/// placeholder is the same quiet neutral fill + music note as
/// CachedAsyncImage; a failed tile shows a tap-to-retry affordance instead
/// of holding the loading placeholder forever (CachedAsyncImage has no
/// failure state — see ImageCache.swift).
///
/// On a row tile the retry tap also plays the song (the artwork sits inside
/// the row's play button); on a header tile the tap only retries.
struct RetryableArtworkImage: View {
    let url: URL?
    /// Large tiles (hero / wide header / 128pt circles) show icon + "重试";
    /// small row tiles show the icon only.
    var compact = false

    @State private var image: PlatformImage?
    @State private var failed = false
    @State private var attempt = 0
    @State private var loadedURL: URL?

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else if failed {
                Button { retry() } label: {
                    ZStack {
                        Rectangle().fill(.quaternary.opacity(0.5))
                        if compact {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: Theme.Spacing.tight) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Text("重试")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重试加载封面")
            } else {
                ZStack {
                    Rectangle().fill(.quaternary.opacity(0.5))
                    Image(systemName: "music.note")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.quaternary)
                }
            }
        }
        .task(id: taskID) {
            if loadedURL != url {
                image = nil
                failed = false
                loadedURL = url
            }
            guard let url else { return }
            if let hit = ImageCache.shared.cachedImage(for: url) {
                image = hit
                return
            }
            let loaded = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled else { return }
            if let loaded {
                withAnimation(AppAnimation.quick) { image = loaded }
            } else {
                failed = true
            }
        }
    }

    private var taskID: String { "\(url?.absoluteString ?? "")-\(attempt)" }

    private func retry() {
        failed = false
        image = nil
        attempt += 1
    }
}

/// The one play treatment: gradient capsule, label "播放" in
/// Typography.body semibold. Used by every detail header and the
/// Recents / Cloud lists.
struct DetailPlayButton: View {
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("播放", systemImage: "play.fill")
                .font(Theme.Typography.body.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(Theme.accentGradient, in: Capsule())
                .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
        }
        .buttonStyle(.pressable)
        .disabled(disabled)
    }
}

/// Quiet capsule for the secondary header actions (收藏 / 关注 / 心动模式):
/// secondary text on a 6% primary fill.
struct DetailSecondaryButton: View {
    let title: String
    let systemImage: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(Theme.Typography.secondary.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(disabled)
    }
}

/// System share sheet for a wide detail header, styled exactly like
/// DetailSecondaryButton (same font, padding, 6% fill capsule).
struct DetailShareButton: View {
    let shareText: String

    var body: some View {
        ShareLink(item: shareText) {
            Label("分享", systemImage: "square.and.arrow.up")
                .font(Theme.Typography.secondary.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("分享")
    }
}

/// The one wide (iPad / desktop) detail header:
/// one cover size (min(280, max(233, width * 0.3))), Radius.detail (16),
/// detailHeroTitle (22), group / small spacing, shared gradient play capsule.
/// No fixed height: the cover and the text block size it. The description
/// popover is owned here so the three pages share one presentation.
struct DetailWideHeader<Actions: View>: View {
    let coverURL: String?
    var circularArtwork = false
    var isLoading = false
    var eyebrow: String?
    let title: String
    var artistName: String? = nil
    var artistDestination: Destination? = nil
    var alias: String? = nil
    var creatorName: String? = nil
    var creatorAvatarURL: String? = nil
    var metadataText: String? = nil
    var description: String? = nil
    @ViewBuilder var actions: () -> Actions

    @State private var availableWidth: CGFloat = 800
    @State private var showDescription = false

    private var coverSize: CGFloat { min(280, max(233, availableWidth * 0.3)) }

    var body: some View {
        Group {
            if isLoading { loadingBody } else { loadedBody }
        }
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }

    private var loadedBody: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.group) {
            cover

            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                if let eyebrow, !eyebrow.isEmpty {
                    Text(eyebrow)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                }
                Text(title)
                    .font(Theme.Typography.detailHeroTitle)
                    .lineLimit(2)

                if let artistName, !artistName.isEmpty {
                    if let artistDestination {
                        NavigationLink(value: artistDestination) {
                            Text(artistName)
                                .font(Theme.Typography.secondary.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(artistName)
                            .font(Theme.Typography.secondary.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                if let alias, !alias.isEmpty {
                    Text(alias)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                }

                if let creatorName, !creatorName.isEmpty {
                    HStack(spacing: Theme.Spacing.small) {
                        if let creatorAvatarURL {
                            CachedAsyncImage(url: creatorAvatarURL.resizedImageURL(48), animated: false)
                                .frame(width: 18, height: 18)
                                .clipShape(Circle())
                        }
                        Text(creatorName)
                            .font(Theme.Typography.secondary.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                if let metadataText, !metadataText.isEmpty {
                    Text(metadataText)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.tertiary)
                }

                if let description, !description.isEmpty {
                    Button { showDescription = true } label: {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showDescription, arrowEdge: .bottom) {
                        ScrollView {
                            Text(description)
                                .font(Theme.Typography.secondary)
                                .padding(Theme.Spacing.component)
                                .frame(width: 380, alignment: .leading)
                        }
                        .frame(maxHeight: 400)
                    }
                }

                Spacer(minLength: Theme.Spacing.tight)

                actions()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cover: some View {
        let size = coverSize
        let shape = RoundedRectangle(cornerRadius: circularArtwork ? size / 2 : Theme.Radius.detail,
                                     style: .continuous)
        return Group {
            if circularArtwork {
                RetryableArtworkImage(url: coverURL?.resizedImageURL(768))
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                RetryableArtworkImage(url: coverURL?.resizedImageURL(768))
                    .frame(width: size, height: size)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            }
        }
        // The wide-header artwork has no shadow; the tinted header needs
        // a little separation in both modes, so the quiet token shadow.
        .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius,
                x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
    }

    private var loadingBody: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.group) {
            Group {
                if circularArtwork {
                    SkeletonView(cornerRadius: coverSize / 2)
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(Circle())
                } else {
                    SkeletonView(cornerRadius: Theme.Radius.detail)
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
                }
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: 80, height: 14)
                SkeletonView(cornerRadius: Theme.Radius.badge)
                    .frame(maxWidth: 220, minHeight: 28, maxHeight: 28)
                SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: 140, height: 14)
                Spacer(minLength: Theme.Spacing.tight)
                HStack(spacing: Theme.Spacing.control) {
                    SkeletonView(cornerRadius: 19).frame(width: 120, height: 38)
                    SkeletonView(cornerRadius: 19).frame(width: 96, height: 38)
                    SkeletonView(cornerRadius: 19).frame(width: 34, height: 38)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The capsule glass search bar that sits above a phone hero (44pt).
/// The one search surface: ListSearchBar is built on this bar.
struct PlaylistSearchBar: View {
    @Binding var text: String
    var placeholder: String = String(localized: "在歌单中搜索")
    /// One hint wording for every in-list search.
    var hint: String = String(localized: "按歌名、歌手或专辑搜索")
    var identifier: String = "playlistSearchBar"
    /// When set, the bar follows this focus state (Cloud's pull-to-reveal
    /// search); otherwise it manages focus itself.
    var isFocused: Binding<Bool>? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.primary)
            TextField(placeholder, text: $text)
                .focused($focused)
                .font(Theme.Typography.secondary)
                .accessibilityHint(hint)
                .accessibilityIdentifier(identifier)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Spacing.component)
        .frame(height: 44)
        .compatGlass(interactive: true, in: Capsule())
        .accessibilityIdentifier("playlistSearchBar")
        .onChange(of: focused) { newValue in isFocused?.wrappedValue = newValue }
        .onChange(of: isFocused?.wrappedValue ?? false) { newValue in
            if newValue != focused { focused = newValue }
        }
        .onAppear { if isFocused?.wrappedValue == true { focused = true } }
    }
}

/// Search above the hero, static page chrome (PlaylistHeader).
struct PlaylistHeader<Hero: View>: View {
    @Binding var filter: String
    var placeholder: String = String(localized: "在歌单中搜索")
    @ViewBuilder var hero: () -> Hero

    var body: some View {
        VStack(spacing: 0) {
            PlaylistSearchBar(text: $filter, placeholder: placeholder)
                // Same 24pt line as the rows below and the home hero.
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, Theme.Spacing.small)
            hero()
        }
    }
}

/// Two-row action area, Apple Music detail-page layout: row one is the
/// Play / Shuffle pair (two equal 60pt capsules, gradient Play + glass
/// Shuffle); row two is the centred 60pt glass circles — save, share,
/// more. All four actions are top-level; none is buried in the menu.
struct PlaylistPrimaryActions<More: View>: View {
    let isSaved: Bool
    let canSave: Bool
    let canPlay: Bool
    let isSaving: Bool
    let onToggleSaved: () -> Void
    let onPlayAll: () -> Void
    let onShuffle: () -> Void
    let canShuffle: Bool
    /// Plain-text share body (real title / creator / counts, plus the
    /// NetEase web link only when this collection is a NetEase one):
    /// ShareLink opens the system share sheet with it.
    let shareText: String
    var leadingIcon: String? = nil
    var primaryTitle: LocalizedStringKey = "播放"
    var primaryIcon: String? = "play.fill"
    var showsSaveButton = true
    var saveAccessibilityLabel: String? = nil
    @ViewBuilder var more: () -> More

    var body: some View {
        VStack(spacing: Theme.Spacing.control) {
            HStack(spacing: Theme.Spacing.control) {
                Button(action: onPlayAll) {
                    Group {
                        if let primaryIcon {
                            Label(primaryTitle, systemImage: primaryIcon)
                        } else {
                            Text(primaryTitle)
                        }
                    }
                    .font(Theme.Typography.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 60)
                    .foregroundStyle(.white)
                    .background(Theme.accentGradient, in: Capsule())
                    .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .disabled(!canPlay)

                Button(action: onShuffle) {
                    Label("随机播放", systemImage: "shuffle")
                        .font(Theme.Typography.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 60)
                        .foregroundStyle(Theme.accent)
                        .compatGlass(interactive: true, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canShuffle)
                .accessibilityLabel("随机播放")
            }

            HStack(spacing: Theme.Spacing.control) {
                if showsSaveButton {
                    Button(action: onToggleSaved) {
                        Group {
                            if let leadingIcon {
                                Image(systemName: leadingIcon)
                            } else if isSaved {
                                Image(systemName: "checkmark")
                            } else {
                                Image(systemName: "star")
                            }
                        }
                        .font(.system(size: 24, weight: .semibold))
                        .frame(width: 60, height: 60)
                        .compatGlass(interactive: true, in: Circle())
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave || isSaving)
                    .accessibilityLabel(saveAccessibilityLabel
                        ?? (isSaved ? String(localized: "取消收藏") : String(localized: "收藏")))
                }

                ShareLink(item: shareText) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 24, weight: .semibold))
                        .frame(width: 60, height: 60)
                        .compatGlass(interactive: true, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分享")

                more()
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .frame(maxWidth: 328)
        .padding(.horizontal, Theme.Spacing.component)
    }
}

/// The glass "more" button of the action row.
struct PlaylistMoreLabel: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 24, weight: .semibold))
            .frame(width: 60, height: 60)
            .compatGlass(interactive: true, in: Circle())
            .contentShape(Circle())
    }
}
