import SwiftUI

/// The 「切换平台」 section inside an album / artist page's "…"
/// menu (Phase 4, N7). Every other platform in the listener's
/// order: a matched page replaces this one in place (no new history
/// entry); a lookup still in flight shows 「查找中…」 and is
/// disabled; a platform with no such page says so on the row, and
/// tapping it toasts instead of navigating anywhere (the page stays
/// put). Rows never pretend a page exists before the lookup says
/// so (inventory §10.65).
struct PlatformPageMenuContent: View {
    let kind: PlatformPages.Kind
    let currentProvider: MusicProvider
    @ObservedObject private var pages = PlatformPages.shared

    /// Called with the matched page when the listener picks one; the
    /// detail page replaces its destination with it.
    let onSelect: (PlatformPages.Page) -> Void

    var body: some View {
        Section(String(localized: "切换平台")) {
            ForEach(otherProviders, id: \.self) { provider in
                if let page = pages.page(for: provider) {
                    Button {
                        onSelect(page)
                    } label: {
                        Text(provider.name)
                    }
                } else if pages.isMissing(provider) {
                    Button {
                        ToastCenter.shared.show(String(localized: "\(provider.name)暂无此\(kindWord)"))
                    } label: {
                        Text("\(provider.name) · \(String(localized: "暂无此\(kindWord)"))")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button {} label: {
                        Text("\(provider.name) · \(String(localized: "查找中…"))")
                            .foregroundStyle(.secondary)
                    }
                    .disabled(true)
                }
            }
        }
    }

    private var kindWord: String {
        kind == .album ? String(localized: "专辑") : String(localized: "歌手")
    }

    private var otherProviders: [MusicProvider] {
        pages.orderedProviders.filter { $0 != currentProvider }
    }
}
