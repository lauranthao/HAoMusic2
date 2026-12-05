#if os(iOS)
import SwiftUI

/// The playback source picker (Phase 7, N15, "音源优选"): the current
/// platform's official tiers and every probed custom source, side by
/// side. Tapping a row switches the playing song to that source from
/// the current position. A row is marked "当前" when it is the source
/// playing now, "最佳" when the probe measured it as the best custom
/// source. The automatic-preference toggle lives here too, so the
/// listener meets it at the moment they pick a source by hand.
struct PlaybackSourcePicker: View {
    let track: Track

    @ObservedObject private var player = PlayerService.shared
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var officialTiers: [(quality: AudioQuality, servedQuality: AudioQuality)]?
    @State private var customRows: [DownloadSourceSearch.Row]?

    private var bestPin: CustomSourcePin? {
        customRows.map(DownloadSourceSearch.bestPin(in:)) ?? nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("播放时自动优选", isOn: $settings.autoPreferSource)
                    Text("开启后，播放中的歌曲低于 Hi-Res 时，HAo 会自动切换到音质更高的自定义音源。已下载的歌曲不受影响。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                Section("官方音源") {
                    if let officialTiers {
                        if officialTiers.isEmpty {
                            Text("当前平台没有官方音源。")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(officialTiers, id: \.quality) { tier in
                            Button {
                                choose(.official(tier.quality))
                            } label: {
                                HStack {
                                    Text(tier.servedQuality.displayName)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if isCurrentOfficial(tier.quality) {
                                        badge("当前")
                                    }
                                }
                            }
                            .disabled(player.isSwitchingAudioQuality)
                        }
                    } else {
                        HStack {
                            ProgressView()
                            Text("正在探测官方音源…")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("自定义音源") {
                    if let customRows {
                        if customRows.isEmpty {
                            Text("没有启用的自定义音源。")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(customRows) { row in
                            sourceRow(row)
                        }
                    } else {
                        HStack {
                            ProgressView()
                            Text("正在探测自定义音源…")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if player.isSwitchingAudioQuality {
                    Section {
                        HStack {
                            ProgressView()
                            Text("正在切换音源…")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("音源优选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                await probe()
            }
        }
    }

    @ViewBuilder
    private func sourceRow(_ row: DownloadSourceSearch.Row) -> some View {
        switch row.result {
        case .found:
            Button {
                choose(.custom(row.pin))
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(row.sourceName)
                                .foregroundStyle(.primary)
                            if row.pin == bestPin {
                                badge("最佳")
                            }
                            if player.pinnedSource?.pin == row.pin {
                                badge("当前")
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
            .disabled(player.isSwitchingAudioQuality)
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

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.caption)
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Theme.accent.opacity(0.12), in: Capsule())
    }

    /// The row is the source playing now: no pin, no custom source,
    /// and the serving tier is this one.
    private func isCurrentOfficial(_ quality: AudioQuality) -> Bool {
        player.pinnedSource == nil
            && player.currentUnblockSourceID == nil
            && player.servedQuality == quality.rawValue
    }

    /// A row tap switches from the current position and closes the
    /// picker on success. A track change while the picker is open
    /// closes it instead: the pin belongs to the old track.
    private func choose(_ choice: PlaybackSourceChoice) {
        guard player.currentTrack?.id == track.id else {
            dismiss()
            return
        }
        Task {
            if await player.switchSource(to: choice) { dismiss() }
        }
    }

    private func probe() async {
        async let official = probeOfficial()
        async let custom = DownloadSourceSearch.search(track: track, quality: .hires)
        officialTiers = await official
        customRows = await custom
    }

    /// Every tier the track's own platform actually serves, highest
    /// first. The probe asks for the tier and takes only what the
    /// server returns — a tier that refuses simply is not offered.
    private func probeOfficial() async -> [(quality: AudioQuality, servedQuality: AudioQuality)] {
        await withTaskGroup(of: (AudioQuality, AudioQuality)?.self) { group in
            for quality in AudioQuality.allCases {
                group.addTask {
                    guard let stream = await PlayerService.officialStreamURL(track: track, quality: quality) else { return nil }
                    return (quality, stream.servedQuality ?? quality)
                }
            }
            var found: [(AudioQuality, AudioQuality)] = []
            for await item in group {
                if let item { found.append(item) }
            }
            return found.sorted { $0.0.rank > $1.0.rank }
        }
    }
}
#endif
