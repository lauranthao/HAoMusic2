import SwiftUI

/// One section, one footer: capacity, usage rows and their
/// clear actions all live in a single "存储空间" section. Destructive
/// clears are trailing buttons on their own row, confirmed by dialog.
/// Cache limits are decimal on both platforms — 500 MB / 2 GB / 8 GB /
/// 不限 — labelled through one ByteCountFormatter path.
@MainActor
struct StorageSpaceView: View {
    let onManageDownloads: () -> Void
    @StateObject private var model = StorageSpaceModel()
    @EnvironmentObject private var settings: SettingsManager
    #if os(iOS)
    @State private var automaticLimitMB: Int?
    #endif
    @State private var pendingClear: StorageCategory?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    if let capacity = model.snapshot?.device {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(deviceName).font(Theme.Typography.cardTitle)
                                Spacer()
                                capacityText(capacity)
                            }
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                Text(deviceName).font(Theme.Typography.cardTitle)
                                capacityText(capacity)
                            }
                        }
                        StorageCapacityBar(capacity: capacity, appBytes: model.snapshot?.appBytes ?? 0)
                    } else if model.isLoading {
                        VStack(spacing: Theme.Spacing.component) {
                            ProgressView()
                            Text("正在计算存储空间…").font(Theme.Typography.secondary).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: DownloadedMusicView.stateMinHeight)
                    } else {
                        Text("暂时无法读取设备容量").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, Theme.Spacing.tight)

                LabeledContent(model.snapshot?.partial == true ? String(localized: "已统计的 HAo Music 占用") : String(localized: "HAo Music 占用")) {
                    Text(model.snapshot.map { format($0.appBytes) } ?? "—")
                        .font(Theme.Typography.body.weight(.semibold)).monospacedDigit()
                }

                usageRow("图片缓存", icon: "photo.on.rectangle", category: .imageCache)
                usageRow("歌曲缓存", icon: "music.note", category: .musicCache)
                #if os(macOS)
                Picker("上限", selection: macCacheLimit) {
                    Text(format(500_000_000)).tag(Int64(500_000_000))
                    Text(format(2_000_000_000)).tag(Int64(2_000_000_000))
                    Text(format(8_000_000_000)).tag(Int64(8_000_000_000))
                    Text("不限").tag(Int64(0))
                }
                #else
                Toggle("歌曲缓存", isOn: $settings.enableAudioCache)
                if settings.enableAudioCache {
                    Picker("上限", selection: cacheLimitSelection) {
                        if let automaticLimitMB {
                            Text("自动（\(format(Int64(automaticLimitMB) * 1_000_000))）").tag(0)
                        } else {
                            Text("自动").tag(0)
                        }
                        ForEach(manualCacheLimitsMB, id: \.self) { megabytes in
                            Text(format(Int64(megabytes) * 1_000_000)).tag(megabytes)
                        }
                    }
                }
                #endif

                Button(action: onManageDownloads) {
                    HStack(spacing: Theme.Spacing.control) {
                        Label("已下载", systemImage: "arrow.down.circle")
                            .labelStyle(AccountActionLabelStyle())
                        Spacer()
                        Text(size(.downloads)).foregroundStyle(.secondary).monospacedDigit()
                        Image(systemName: "chevron.right").font(Theme.Typography.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Picker(selection: $settings.downloadQuality) {
                    ForEach(DownloadQuality.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                } label: {
                    Label("下载音质", systemImage: "waveform")
                }
                .accessibilityIdentifier("storageDownloadQuality")

                usageRow("应用数据", icon: "internaldrive", category: .appData)
            } header: {
                Text("存储空间")
            } footer: {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("图片缓存清除后保留已下载歌曲的封面。歌曲缓存暂存最近播放的歌曲，不含已下载音乐。应用数据含应用、歌词、离线封面与账号资料。")
                    if let message = model.message ?? (model.snapshot?.partial == true ? String(localized: "部分存储信息不可用") : nil) {
                        Text(message)
                    }
                }
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("存储空间")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: scenePhase) {
            if scenePhase == .active, !model.isClearing {
                await model.reload()
            }
        }
        .alert("清除缓存？", isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } })) {
            Button("清除", role: .destructive) {
                if let category = pendingClear {
                    Task { await model.clear(category) }
                }
                pendingClear = nil
            }
            Button("取消", role: .cancel) { pendingClear = nil }
        } message: {
            if let category = pendingClear {
                Text(category == .imageCache ? "清除图片缓存，已下载歌曲的封面会保留。" : "清除歌曲缓存，已下载的歌曲不受影响。")
            }
        }
        #if os(macOS)
        .onChange(of: settings.audioCacheLimit) { _, _ in
            Task { await model.reload() }
        }
        #else
        .task(id: [settings.enableAudioCache ? (settings.audioCacheAutomatic ? -1 : settings.audioCacheSizeMB) : 0]) {
            guard settings.enableAudioCache else { await DownloadManager.shared.refreshCachedTracks(); return }
            let limit = await settings.effectiveAudioCacheSizeMB(refresh: true)
            automaticLimitMB = settings.audioCacheAutomatic ? limit : nil
            try? await AudioCache.shared.enforce(maximumSizeMB: limit)
            await DownloadManager.shared.refreshCachedTracks()
            await model.reload()
        }
        #endif
    }

    private var busy: Bool { model.isLoading || model.isClearing }
    #if os(macOS)
    /// Decimal limits; a stored legacy 512 MiB value reads as 500 MB.
    private var macCacheLimit: Binding<Int64> {
        Binding(get: { settings.audioCacheLimit == (Int64(512) << 20) ? 500_000_000 : settings.audioCacheLimit },
                set: { settings.audioCacheLimit = $0 })
    }
    #endif
    #if os(iOS)
    /// Tag 0 is the automatic limit; the rest are megabytes.
    private var cacheLimitSelection: Binding<Int> {
        Binding(get: { settings.audioCacheAutomatic ? 0 : settings.audioCacheSizeMB },
                set: { value in
                    if value == 0 { settings.audioCacheAutomatic = true }
                    else { settings.audioCacheAutomatic = false; settings.audioCacheSizeMB = value }
                })
    }
    private var manualCacheLimitsMB: [Int] {
        var sizes = [500, 1_000, 2_000, 5_000, 10_000]
        // A size chosen on the old slider stays selectable until it is changed.
        if !settings.audioCacheAutomatic, !sizes.contains(settings.audioCacheSizeMB) {
            sizes.append(settings.audioCacheSizeMB)
            sizes.sort()
        }
        return sizes
    }
    #endif
    private var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
    private func size(_ category: StorageCategory) -> String {
        guard let snapshot = model.snapshot, !snapshot.unavailableCategories.contains(category) else { return "—" }
        return format(snapshot[category])
    }
    private func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private func capacityText(_ capacity: DeviceStorageCapacity) -> some View {
        Text("已用 \(format(capacity.used))，共 \(format(capacity.total))")
            .font(Theme.Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
    }
    /// One row: fixed 20pt icon column, title, trailing size, and — for
    /// clearable categories — a trailing destructive "清除" button.
    private func usageRow(_ title: LocalizedStringKey, icon: String, category: StorageCategory) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Label(title, systemImage: icon)
                .labelStyle(AccountActionLabelStyle())
            Spacer()
            Text(size(category)).font(Theme.Typography.secondary).monospacedDigit().foregroundStyle(.secondary)
            if category == .imageCache || category == .musicCache {
                Button("清除") { pendingClear = category }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(Theme.destructiveText)
                    .disabled(busy || (model.snapshot?[category] ?? 0) == 0)
            }
        }
    }
}
