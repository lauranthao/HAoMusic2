import SwiftUI

/// Platform order + preferred-version opt-out (Phase 4, N17).
///
/// A NavigationStack sheet with its own List + EditButton: the
/// reorder list lives here, not in the Settings Form, so its edit
/// mode never collides with the Form's (inventory C.3.1). The
/// sheet is hosted by MusicAccountsPresenter on the Form (a
/// presentation attached to a Section/row is torn down when the
/// List re-renders).
struct PlatformOrderSheet: View {
    @ObservedObject private var orderStore = PlatformOrderStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(orderStore.order, id: \.self) { provider in
                        HStack(spacing: Theme.Spacing.control) {
                            Text(provider.name)
                            Spacer()
                            if provider == MusicProviderContext.shared.current {
                                Text(String(localized: "使用中"))
                                    .font(Theme.Typography.secondary)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { orderStore.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("平台顺序")
                } footer: {
                    Text("顺序决定搜索结果、播放平台菜单与专辑 / 歌手页切换菜单里各平台的排列，以及找不到可播版本时优先尝试哪个平台。")
                }

                Section {
                    ForEach(orderStore.order, id: \.self) { provider in
                        Toggle(provider.name, isOn: Binding(
                            get: { !orderStore.replacementOptOut.contains(provider) },
                            set: { orderStore.setReplacementTarget(provider, allowed: $0) }
                        ))
                    }
                } header: {
                    Text("优选替换")
                } footer: {
                    Text("打开时，当前平台的歌播不了，会优先用这个平台的版本代替。关掉后，这个平台的版本永远不用来代替别的平台的歌。")
                }
            }
            .navigationTitle("排序与优选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
            }
        }
    }
}
