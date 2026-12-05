import SwiftUI

/// The import/export/reorder state for the 自定义音源 section. It lives on
/// `AudioSourcesPage`, not on the section: a Form section re-renders on
/// every settings change, and a presentation hosted inside it (file picker
/// host, alert, sheet) would be dismissed by that re-render.
@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var isImportingFile = false
    /// A file import is running (picker answered, files being read).
    /// A second tap while this is set only toasts, it never starts a
    /// second import.
    @Published var isImportingFiles = false
    @Published var showsLinkSheet = false
    @Published var linkText = ""
    @Published var importError: String?
    @Published var pendingDeletion: CustomSource?
}

/// The user-imported scripts, listed with their status. HAo Music ships no
/// scripts; every row here is one the user imported.
struct CustomSourcesSection: View {
    @ObservedObject var store: CustomSourceStore
    @ObservedObject var presentation: CustomSourcesPresentation
    @Environment(\.editMode) private var editMode

    private static let platformNames = [
        "wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗音乐",
    ]
    private static let qualityNames = [
        "128k": "标准", "320k": "高音质", "flac": "无损", "flac24bit": "Hi-Res",
    ]

    var body: some View {
        Section("自定义音源") {
            if store.sources.isEmpty {
                Text("还没有导入音源。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.sources) { source in
                HStack(spacing: Theme.Spacing.small) {
                    Circle()
                        .fill(statusColor(for: source))
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(source.name)
                            latency(source)
                        }
                        if !source.version.isEmpty || !source.author.isEmpty {
                            Text([source.version.isEmpty ? nil : "v\(source.version)",
                                  source.author.isEmpty ? nil : source.author]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(statusText(for: source))
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                        if case .failed(let reason) = store.latencies[source.id],
                           showsLatencyFailure(for: source) {
                            Text(reason)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.destructiveText)
                        }
                        if let notice = store.updateNotices[source.id], !notice.log.isEmpty {
                            Text(notice.log)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { source.isEnabled },
                        set: { store.setEnabled(source.id, $0) }
                    ))
                    .labelsHidden()
                }
                .contextMenu {
                    if editMode?.wrappedValue != .active {
                        Button("重新加载") {
                            Task { await store.reload(source.id) }
                        }
                        if source.sourceURL != nil {
                            Button("重新下载") {
                                Task { _ = try? await store.importOnline(source.sourceURL!) }
                            }
                        }
                        if source.isEnabled {
                            Button {
                                store.measureLatency(source.id)
                            } label: {
                                Label("检测延迟", systemImage: "speedometer")
                            }
                        }
                        Button("上移") { store.moveSource(source.id, by: -1) }
                            .disabled(store.sources.first?.id == source.id)
                        Button("下移") { store.moveSource(source.id, by: 1) }
                            .disabled(store.sources.last?.id == source.id)
                        Divider()
                        Button("删除", role: .destructive) {
                            presentation.pendingDeletion = source
                        }
                    }
                }
            }
            .onMove { store.move(fromOffsets: $0, toOffset: $1) }

            if store.hasEnabledSources {
                Button {
                    store.measureLatencies()
                } label: {
                    Label(store.isMeasuringLatency ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer")
                }
                .buttonStyle(.plain)
                .disabled(store.isMeasuringLatency)
            }

            Button("从文件导入") { presentation.isImportingFile = true }
            Button("从链接导入") {
                presentation.linkText = ""
                presentation.showsLinkSheet = true
            }
            Button("从剪贴板导入") {
                Task {
                    guard let text = Platform.pasteboardString(),
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else {
                        presentation.importError = String(localized: "剪贴板为空")
                        return
                    }
                    do {
                        let count = try await store.importData(text)
                        ToastCenter.shared.show(count == 1 ? "已导入 1 个音源" : "已导入 \(count) 个音源")
                    } catch {
                        presentation.importError = error.localizedDescription
                    }
                }
            }
            Button("导出到剪贴板") {
                do {
                    Platform.copyToPasteboard(string: try store.exportData())
                    ToastCenter.shared.show("已复制到剪贴板")
                } catch {
                    presentation.importError = error.localizedDescription
                }
            }
            .disabled(store.sources.isEmpty)

            Text(DownloadConsent.notice)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func statusColor(for source: CustomSource) -> Color {
        switch store.statuses[source.id] ?? .idle {
        case .idle: .secondary
        case .loading: .secondary
        case .ready: Theme.success
        case .failed: Theme.destructive
        }
    }

    /// The latency result, at the right of the source name: a spinner
    /// while measuring, the time once measured, "检测失败" on failure.
    @ViewBuilder
    private func latency(_ source: CustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
        case .measured(let milliseconds):
            latencyText(milliseconds: milliseconds)
        case .failed:
            Text("检测失败")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.destructiveText)
        case nil:
            EmptyView()
        }
    }

    private func latencyText(milliseconds: Int) -> some View {
        let text = Text("\(milliseconds) ms")
            .font(Theme.Typography.caption.monospacedDigit())
            .foregroundStyle(latencyColor(milliseconds: milliseconds))
            .accessibilityLabel("延迟 \(milliseconds) 毫秒，从请求播放地址到收到音频数据的时间")
        #if os(macOS)
        return text.help("从请求播放地址到收到音频数据的时间")
        #else
        return text
        #endif
    }

    private func latencyColor(milliseconds: Int) -> Color {
        if milliseconds < 1000 { return Theme.success }
        if milliseconds < 3000 { return .orange }
        return Theme.destructive
    }

    /// The failure reason only shows under the row while the script
    /// itself is idle or ready. While it is loading the row already
    /// says "加载中…", and a load failure already shows its own error —
    /// the latency reason must not cover either.
    private func showsLatencyFailure(for source: CustomSource) -> Bool {
        switch store.statuses[source.id] ?? .idle {
        case .idle, .ready: true
        case .loading, .failed: false
        }
    }

    private func statusText(for source: CustomSource) -> String {
        switch store.statuses[source.id] ?? .idle {
        case .idle:
            capabilitySummary(for: source) ?? String(localized: "未加载")
        case .loading:
            String(localized: "加载中…")
        case .ready:
            capabilitySummary(for: source) ?? String(localized: "已就绪")
        case .failed(let message):
            message
        }
    }

    /// "网易云、QQ 音乐 · 最高 flac" from the last successful load.
    private func capabilitySummary(for source: CustomSource) -> String? {
        guard let capabilities = source.capabilities, !capabilities.isEmpty else { return nil }
        let platforms = capabilities.keys.sorted()
            .map { Self.platformNames[$0] ?? $0 }
            .joined(separator: "、")
        let tokens = Set(capabilities.values.flatMap { $0 })
        let highest = ["flac24bit", "flac", "320k", "128k"].first { tokens.contains($0) }
        if let highest, let quality = Self.qualityNames[highest] {
            return "\(platforms) · 最高 \(quality)"
        }
        return platforms
    }
}
