import SwiftUI

#if os(iOS)
/// One shortcut on the landscape chrome bar: a tab, or a library page.
/// Tab titles and icons come from the tab bar itself, so the two never drift apart.
enum LandscapeShortcut: Hashable {
    case tab(IOSTab)
    case destination(Destination)

    var title: LocalizedStringKey {
        switch self {
        case .tab(let tab):
            return IOSMainWindow.tabItems.first { $0.tab == tab }?.title ?? "推荐"
        case .destination(let destination):
            switch destination {
            case .cloud: return "云盘"
            case .recents: return "最近播放"
            case .downloaded: return "已下载"
            case .collections: return "我的收藏"
            default: return ""
            }
        }
    }

    var icon: String {
        switch self {
        case .tab(let tab):
            return IOSMainWindow.tabItems.first { $0.tab == tab }?.icon ?? "house"
        case .destination(let destination):
            switch destination {
            case .cloud: return "icloud"
            case .recents: return "clock"
            case .downloaded: return "arrow.down.circle"
            case .collections: return "square.stack"
            default: return "square.stack"
            }
        }
    }
}

/// The bar under the landscape row: shortcuts on both sides, the mini
/// player in the middle. 52pt tall, 12pt above the bottom edge, 52pt in
/// from each side — room for the back button's column on the left, and
/// its mirror on the right, so the player stays centered.
struct LandscapeChromeBar: View {
    static let height: CGFloat = 52
    static let bottomInset: CGFloat = 12
    static let sideInset: CGFloat = 52

    /// The tabs on the left. FM and search stay portrait-only.
    static let leading: [LandscapeShortcut] = [.tab(.home), .tab(.explore), .tab(.library)]
    /// The library pages on the right.
    static let trailing: [LandscapeShortcut] = [
        .destination(.cloud), .destination(.recents),
        .destination(.downloaded), .destination(.collections(.albums)),
    ]

    let selectedTab: IOSTab
    let topDestination: Destination?
    let hasCurrentTrack: Bool
    /// Plain navigation, used when no row has attached its own select.
    let onSelect: (LandscapeShortcut) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.leading, id: \.self) { shortcut in
                shortcutButton(shortcut)
            }
            Spacer(minLength: 8)
            if hasCurrentTrack {
                IOSMiniPlayerBar(presentation: .legacyOverlay)
                    .frame(maxWidth: 440)
            }
            Spacer(minLength: 8)
            ForEach(Self.trailing, id: \.self) { shortcut in
                shortcutButton(shortcut)
            }
        }
        .frame(height: Self.height)
        .padding(.horizontal, Self.sideInset)
        .padding(.bottom, Self.bottomInset)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.primary.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private func shortcutButton(_ shortcut: LandscapeShortcut) -> some View {
        let selected = isSelected(shortcut)
        return Button {
            CoverFlowControls.shared.select?(shortcut) ?? onSelect(shortcut)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: shortcut.icon)
                    .font(.system(size: 20, weight: selected ? .semibold : .regular))
                Text(shortcut.title)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? Theme.accentText : .primary)
            .frame(width: 56, height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isSelected(_ shortcut: LandscapeShortcut) -> Bool {
        switch shortcut {
        case .tab(let tab): return tab == selectedTab
        case .destination(let destination): return topDestination == destination
        }
    }
}
#endif
