import SwiftUI

/// The 「播放平台」 section inside Now Playing's "…" menu (Phase 4,
/// N6): the current track's versions on other platforms, in the
/// listener's order. The playing copy is marked; a matched version
/// switches in place at the same fraction of the song; a platform
/// with no version says 「暂无此歌曲」 on the row, and tapping it
/// toasts instead of doing anything. A lookup still in flight shows
/// 「查找中…」 and is disabled — rows never pretend a version
/// exists before the lookup says so (inventory §10.65).
struct PlaybackPlatformMenuContent: View {
    let track: Track
    @ObservedObject private var platforms = PlaybackPlatforms.shared

    var body: some View {
        Section(String(localized: "播放平台")) {
            ForEach(platforms.orderedProviders, id: \.self) { provider in
                if provider == ownProvider {
                    Button {} label: {
                        Label("\(provider.name) · \(String(localized: "正在播放"))", systemImage: "checkmark")
                    }
                    .disabled(true)
                } else if let version = platforms.versions[provider] {
                    Button {
                        platforms.switchCurrent(to: version)
                    } label: {
                        Text(provider.name)
                    }
                } else if platforms.missing.contains(provider) {
                    Button {
                        ToastCenter.shared.show(String(localized: "\(provider.name)暂无此歌曲"))
                    } label: {
                        Text("\(provider.name) · \(String(localized: "暂无此歌曲"))")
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
        .task(id: track.id) {
            // Opening the menu always looks up (not a prefetch): the
            // listener asked, so a metered connection does not skip it.
            platforms.prepare(for: track, prefetch: false)
        }
    }

    private var ownProvider: MusicProvider {
        SongCommentsMenuButton.provider(for: track)
    }
}
