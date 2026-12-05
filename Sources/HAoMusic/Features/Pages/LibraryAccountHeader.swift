// Library account header (Phase 8, I3).
// The "我的" header after Phase 5's multi-account state: the current
// account's avatar stack (tap or swipe cycles accounts), a platform
// short-name pill + provider name + nickname, and four labelled shortcut
// circles (云盘 / 最近 / 下载 / 更多). HAo's own implementation in Coda's
// shape, HAo's tokens.
import SwiftUI

/// One signed-in account for the header: provider + display name +
/// avatar. Built from the aggregate set (Phase 5), so the stack can
/// hold more than one account.
struct LibraryAccountEntry: Identifiable {
    let provider: MusicProvider
    let nickname: String
    let avatarURL: URL?
    var id: MusicProvider { provider }

    /// Signed-in, enabled platforms in the user's order. The current
    /// provider's entry takes its nickname/avatar from the live
    /// AccountStore profile; the others read their saved MusicAccount.
    @MainActor static func entries() -> [LibraryAccountEntry] {
        let mode = AggregateMode.shared
        return mode.providers.compactMap { provider in
            if provider == AccountStore.shared.provider, let profile = AccountStore.shared.profile {
                return LibraryAccountEntry(provider: provider, nickname: profile.nickname, avatarURL: profile.avatarUrl.flatMap(URL.init(string:)))
            }
            guard let item = mode.account(of: provider) else { return nil }
            return LibraryAccountEntry(provider: provider, nickname: item.nickname, avatarURL: item.avatarURL.flatMap(URL.init(string:)))
        }
    }
}

struct LibraryAccountHeader: View {
    let entries: [LibraryAccountEntry]
    var onSelectProvider: (MusicProvider) -> Void
    var onOpenCloud: () -> Void
    var onOpenRecents: () -> Void
    var onOpenDownloads: () -> Void
    var onOpenSettings: () -> Void
    var onLogout: () -> Void

    @EnvironmentObject private var account: AccountStore

    private var current: LibraryAccountEntry? {
        entries.first { $0.provider == account.provider } ?? entries.first
    }
    /// The next accounts behind the current one in the stack (at most two).
    private var behind: [LibraryAccountEntry] {
        guard let current else { return [] }
        return Array(entries.filter { $0.provider != current.provider }.prefix(2))
    }
    private var nextProvider: MusicProvider? {
        guard entries.count > 1, let current else { return nil }
        let index = entries.firstIndex { $0.provider == current.provider } ?? 0
        return entries[(index + 1) % entries.count].provider
    }
    private var previousProvider: MusicProvider? {
        guard entries.count > 1, let current else { return nil }
        let index = entries.firstIndex { $0.provider == current.provider } ?? 0
        return entries[(index + entries.count - 1) % entries.count].provider
    }
    /// Cloud drive exists only on NetEase / QQ / Kugou.
    private var cloudProviders: String {
        MusicProvider.allCases.filter { $0.supports(.cloud) }.map(\.shortName).joined(separator: "、")
    }
    private var currentSupportsCloud: Bool { current?.provider.supports(.cloud) ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            HStack(alignment: .center, spacing: Theme.Spacing.component) {
                avatarStack
                if let current {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(current.nickname)
                            .font(Theme.Typography.detailTitle)
                            .lineLimit(1)
                        HStack(spacing: Theme.Spacing.tight) {
                            Text(current.provider.shortName)
                                .font(Theme.Typography.caption.weight(.semibold))
                                .padding(.horizontal, Theme.Spacing.small)
                                .padding(.vertical, 2)
                                .background(Theme.accent.opacity(0.12), in: Capsule())
                                .foregroundStyle(Theme.accent)
                            Text(current.provider.name)
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer()
            }

            HStack(spacing: Theme.Spacing.component) {
                shortcutCircle(icon: "icloud", title: "云盘", dimmed: !currentSupportsCloud) {
                    if currentSupportsCloud { onOpenCloud() }
                    else { ToastCenter.shared.show("云盘仅支持\(cloudProviders)") }
                }
                shortcutCircle(icon: "clock", title: "最近") { onOpenRecents() }
                shortcutCircle(icon: "arrow.down", title: "下载") { onOpenDownloads() }
                Menu {
                    Button { onOpenSettings() } label: {
                        Label("账号管理", systemImage: "person.crop.circle")
                    }
                    if account.isLoggedIn {
                        Button(role: .destructive) { onLogout() } label: {
                            Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                } label: {
                    shortcutLabel(icon: "ellipsis", title: "更多")
                }
                Spacer()
            }
        }
        .padding(Theme.Spacing.component)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    /// Current avatar in front, the next accounts peeking out behind it
    /// to the right. Tap cycles to the next account; a horizontal swipe
    /// cycles either way. Switching goes through `manager.select`, the
    /// same path as the settings list.
    private var avatarStack: some View {
        ZStack(alignment: .leading) {
            ForEach(Array(behind.enumerated()), id: \.element.id) { offset, entry in
                avatarImage(for: entry, size: 56)
                    .offset(x: 36 + CGFloat(offset) * 24)
                    .opacity(0.9)
            }
            if let current {
                avatarImage(for: current, size: 72)
            }
        }
        .frame(width: behind.isEmpty ? 72 : 92 + CGFloat(behind.count - 1) * 24, height: 72, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if let next = nextProvider { onSelectProvider(next) }
        }
        .gesture(DragGesture(minimumDistance: 20).onEnded { value in
            if value.translation.width < 0, let next = nextProvider { onSelectProvider(next) }
            else if value.translation.width > 0, let previous = previousProvider { onSelectProvider(previous) }
        })
        .accessibilityLabel(current.map { "\($0.nickname)，\($0.provider.name)" } ?? "账号")
        .accessibilityHint(entries.count > 1 ? "轻点切换账号" : "")
    }

    private func avatarImage(for entry: LibraryAccountEntry, size: CGFloat) -> some View {
        Group {
            if let avatarURL = entry.avatarURL {
                CachedAsyncImage(url: avatarURL.absoluteString.resizedImageURL(256))
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: size))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func shortcutLabel(icon: String, title: String, dimmed: Bool = false) -> some View {
        VStack(spacing: Theme.Spacing.tight) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 48, height: 48)
                .background(.primary.opacity(0.06), in: Circle())
                .foregroundStyle(.primary)
                .opacity(dimmed ? 0.4 : 1)
            Text(title)
                .font(Theme.Typography.caption)
                .foregroundStyle(dimmed ? .tertiary : .secondary)
        }
    }

    private func shortcutCircle(icon: String, title: String, dimmed: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            shortcutLabel(icon: icon, title: title, dimmed: dimmed)
        }
        .buttonStyle(.plain)
    }
}
