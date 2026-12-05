import SwiftUI

/// The download source picker (Phase 7, N14): what each enabled
/// custom source actually serves for this song, probed side by side,
/// plus the automatic choice. A row shows the tier the probe actually
/// measured — never the tier that was asked for — with the format,
/// size, bitrate and probe time; a row that could not serve the song
/// shows its reason instead of a tier. Picking a row pins the download
/// to that script, platform and tier: a retry re-asks the same pin.
struct DownloadSourcePicker: View {
    let track: Track

    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var rows: [DownloadSourceSearch.Row]?
    @State private var isSubmitting = false
    @State private var showConsent = false
    @State private var pendingPin: CustomSourcePin?

    private var bestPin: CustomSourcePin? {
        rows.map(DownloadSourceSearch.bestPin(in:)) ?? nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        choose(pin: nil)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动选择")
                                    .foregroundStyle(.primary)
                                Text("由 HAo 按当前音质自动匹配")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(settings.preferredDownloadQuality.displayName)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(isSubmitting)
                }
                Section("自定义音源") {
                    if let rows {
                        if rows.isEmpty {
                            Text("没有找到可用音源。请检查已导入的音源是否启用。")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(rows) { row in
                            sourceRow(row)
                        }
                    } else {
                        HStack {
                            ProgressView()
                            Text("正在探测音源…")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("选择下载音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSubmitting)
                }
            }
            .task {
                rows = await DownloadSourceSearch.search(
                    track: track, quality: settings.preferredDownloadQuality)
            }
            .alert("下载前请确认", isPresented: $showConsent) {
                Button("确认") {
                    DownloadConsent.confirmed = true
                    proceed(pin: pendingPin)
                }
                Button("取消", role: .cancel) { pendingPin = nil }
            } message: {
                Text(DownloadConsent.notice)
            }
        }
    }

    @ViewBuilder
    private func sourceRow(_ row: DownloadSourceSearch.Row) -> some View {
        switch row.result {
        case .found:
            Button {
                choose(pin: row.pin)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(row.sourceName)
                                .foregroundStyle(.primary)
                            if row.pin == bestPin {
                                Text("最佳")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(Theme.accentText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Theme.accent.opacity(0.12), in: Capsule())
                            }
                        }
                        Text(row.detailLine)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(row.pin.platformName)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(isSubmitting)
        case .failed(let reason):
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.sourceName)
                        .foregroundStyle(.primary)
                    Text(reason)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(row.pin.platformName)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// A row tap, or the automatic choice: the consent notice runs
    /// once before the first download from this picker, then the
    /// metered-network prompt, then the enqueue. A pinned row
    /// enqueues at the pin's tier; the automatic choice at the
    /// download setting's tier.
    private func choose(pin: CustomSourcePin?) {
        guard !isSubmitting else { return }
        if !DownloadConsent.confirmed {
            pendingPin = pin
            showConsent = true
            return
        }
        proceed(pin: pin)
    }

    private func proceed(pin: CustomSourcePin?) {
        MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                let quality = pin?.quality ?? settings.preferredDownloadQuality
                await DownloadManager.shared.enqueue(track: track, quality: quality.rawValue,
                                                     allowsMetered: metered, pin: pin)
                dismiss()
            }
        }
    }
}
