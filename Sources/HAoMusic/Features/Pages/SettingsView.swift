import SwiftUI
#if os(macOS)
import Combine
#endif

#if os(iOS)
/// The iOS Settings sheet: its navigation stack, title and 完成 button around
/// `SettingsView`. Present it from the app's root (`presentSettingsSheet`).
///
/// Presented from inside the Library tab, the sheet was re-hosted whenever
/// the tab view updated, so changing a setting from a pushed page (picking a
/// sound effect, say) reset the stack and popped the page back to the root.
/// It also keeps the stack apart from `SettingsView`, which re-renders on
/// every settings change.
struct SettingsSheet: View {
    // Large, not inline: a Form cannot host the in-content
    // PageTitleHeader the browsing pages use (a title row above the Form
    // would be pinned chrome, not a scrolling title, and the brief
    // forbids changing Form sizes) — so the sheet keeps the system large
    // title, which is Apple's own pattern over a grouped Form (the Form's
    // inset matches the title's edge there). No avatar: this sheet IS the
    // account avatar's destination, and a system large title cannot carry
    // a trailing avatar.
    var titleDisplayMode: NavigationBarItem.TitleDisplayMode = .large
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openDestination) private var openDestination
    @State private var path: [SettingsView.SettingsPage] = []

    var body: some View {
        NavigationStack(path: $path) {
            SettingsView()
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(titleDisplayMode)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
                .navigationDestination(for: SettingsView.SettingsPage.self) { page in
                    switch page {
                    case .storage:
                        StorageSpaceView {
                            dismiss()
                            openDestination(.downloaded)
                        }
                    case .audioSources:
                        AudioSourcesPage()
                    case .soundEffects:
                        SoundEffectsPage()
                    case .licenses:
                        OpenSourceLicensesView()
                    case .wallpaper:
                        WallpaperSettingsView()
                    }
                }
        }
    }
}
#endif

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.openDestination) private var openDestination
    @State private var showsDisclaimer = false
    @StateObject private var customSources = CustomSourceStore.shared
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    #if os(macOS)
    @AppStorage(SettingsManager.Keys.menuBarPlayer) private var showMenuBarPlayer = false
    @State private var navigationPath: [SettingsPage] = []
    #endif

    enum SettingsPage: Hashable {
        case storage
        case audioSources
        case licenses
        #if os(iOS)
        case soundEffects
        case wallpaper
        #endif
        #if os(macOS)
        case shortcuts
        #endif
    }

    var body: some View {
        #if os(macOS)
        NavigationStack(path: $navigationPath) { settingsForm }
            .toolbar {
                if !navigationPath.isEmpty {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            _ = navigationPath.popLast()
                        } label: {
                            Label("返回", systemImage: "chevron.backward")
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
            .background(SettingsWindowToolbar(onClose: { navigationPath.removeAll() }))
            .overlay(alignment: .top) { SettingsToastOverlay() }
            // F2: the presenter (which owns the login sheets) sits on the
            // NavigationStack, not on the Form, so a background/foreground
            // cycle cannot rebuild the sheet's host out from under it.
            .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        #else
        // Navigation lives in `SettingsSheet`, which observes no settings.
        // F2: same rule as macOS — the presenter sits on a plain VStack
        // around the Form, never on the Form itself.
        VStack { settingsForm }
            .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        #endif
    }

    private var settingsForm: some View {
        Form {
            MusicAccountsSection(presentation: accountsPresentation)

            Section("播放设置") {
                Picker("音质", selection: $settings.audioQuality) {
                    ForEach(AudioQuality.allCases) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
                Text("无损与 Hi-Res 需要黑胶 VIP，未开通时自动回落到可用音质")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                #if os(iOS)
                NavigationLink(value: SettingsPage.soundEffects) {
                    HStack {
                        Text("音效")
                        Spacer()
                        Text(settings.soundEffectPreset.displayName)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityValue(settings.soundEffectPreset.displayName)
                .accessibilityIdentifier("settingsSoundEffectsButton")
                Toggle("播放页常亮", isOn: $settings.keepNowPlayingAwake)
                Text("停留在播放页时屏幕不会自动锁定")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Toggle("摇一摇切换横竖屏", isOn: $settings.shakeToRotate)
                Text("摇动手机切换横竖屏，方向锁定时同样有效；开启后，系统的摇一摇撤销将不可用")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Toggle("允许与其他应用同时播放", isOn: $settings.mixWithOtherApps)
                Text("锁屏、控制中心与车载将不显示播放的歌曲")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Toggle("播放时自动优选", isOn: $settings.autoPreferSource)
                Text("播放中的歌曲低于 Hi-Res 时，自动切换到音质更高的自定义音源。已下载的歌曲不受影响")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                #endif
            }
            #if os(macOS)
            AutoMixSettingsSection()
            #endif
            Section("音乐来源") {
                Toggle("灰色歌曲解锁", isOn: $settings.enableUnblock)
                Text("需要已导入的自定义音源")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                NavigationLink(value: SettingsPage.audioSources) {
                    HStack {
                        Text("音源")
                        Spacer()
                        Text(audioSourcesSummary)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settingsAudioSourcesButton")
            }

            Section("外观设置") {
                Picker("主题", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.displayName).tag(appearance)
                    }
                }
                // 强调色 (chen 2026-12-02): the app's accent — play buttons,
                // selected states, highlights, progress. Default red; a custom
                // color re-tints the whole app at once. Destructive actions
                // stay red (Theme.destructive does not follow the accent).
                ColorPicker("强调色", selection: Binding(
                    get: { settings.accentColor },
                    set: { settings.customAccentHex = $0.toHexString() }
                ), supportsOpacity: false)
                HStack(spacing: 14) {
                    ForEach(Theme.accentPresets, id: \.hex) { preset in
                        Button {
                            settings.customAccentHex = preset.hex
                        } label: {
                            Circle()
                                .fill(Color(hex: preset.hex) ?? .clear)
                                .frame(width: 28, height: 28)
                                .overlay(
                                    Circle().stroke(Color.primary, lineWidth: 2)
                                        .opacity(
                                            (settings.customAccentHex?.uppercased() == preset.hex
                                                || (settings.customAccentHex == nil
                                                    && preset.hex == Theme.defaultAccentHex))
                                                ? 1 : 0
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preset.name)
                    }
                    if settings.hasCustomAccent {
                        Button("恢复默认") { settings.customAccentHex = nil }
                            .font(Theme.Typography.caption)
                    }
                }
                #if os(iOS)
                // App 图标 (chen 2026-12-04): six presets, A1 primary.
                AppIconPickerSection()
                #endif
                #if os(macOS)
                // macOS only renders two now-playing layouts — 黑胶 and the
                // regular page; the iOS 沉浸/简洁 options all fall back to the
                // regular page here, so offering four was misleading (#105).
                // Map any non-vinyl value onto 经典模式 so a stored default (e.g.
                // 沉浸模式) still shows a valid selection.
                Picker("播放页模式", selection: Binding(
                    get: { settings.nowPlayingMode == .vinyl ? .vinyl : .classic },
                    set: { settings.nowPlayingMode = $0 }
                )) {
                    Text(NowPlayingMode.vinyl.displayName).tag(NowPlayingMode.vinyl)
                    Text(NowPlayingMode.classic.displayName).tag(NowPlayingMode.classic)
                }
                #else
                Picker("播放页模式", selection: $settings.nowPlayingMode) {
                    ForEach(NowPlayingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Picker("横屏播放页样式", selection: $settings.landscapeNowPlayingStyle) {
                    ForEach(LandscapeNowPlayingStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                #endif
                // Audio visualizer (Phase 4, 0.2.0; regrouped Phase 7).
                Toggle("显示可视化", isOn: $settings.visualizerEnabled)
                Picker("可视化模式", selection: $settings.visualizerMode) {
                    ForEach(VisualizerMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(!settings.visualizerEnabled)
                Picker("可视化位置", selection: $settings.visualizerPosition) {
                    ForEach(VisualizerPosition.allCases) { position in
                        Text(position.displayName).tag(position)
                    }
                }
                .disabled(!settings.visualizerEnabled)
                Toggle("点击封面打开专辑", isOn: $settings.openAlbumOnArtworkClick)
                #if os(iOS)
                Toggle("左滑歌词查看评论", isOn: $settings.swipeToComments)
                Text("关闭后仍可在播放页菜单中「查看评论」")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                #endif
                Toggle("显示歌词翻译", isOn: $settings.showLyricsTranslation)
                Toggle("逐字歌词（卡拉OK）", isOn: $settings.verbatimLyrics)
                Picker("日文歌词读音", selection: $settings.lyricsAnnotation) {
                    ForEach(LyricsAnnotation.allCases) { annotation in
                        Text(annotation.displayName).tag(annotation)
                    }
                }
                Toggle("主界面环境色", isOn: $settings.showMainWindowAmbientBackground)
                if settings.showMainWindowAmbientBackground {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        HStack {
                            Text("背景色强度")
                            Spacer()
                            Text("\(Int(settings.mainWindowAmbientBackgroundIntensity * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: $settings.mainWindowAmbientBackgroundIntensity,
                            in: SettingsManager.mainWindowAmbientBackgroundIntensityRange,
                            step: 0.1
                        )
                        HStack {
                            Text("50%")
                            Spacer()
                            Text("150%")
                        }
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
                #if os(iOS)
                NavigationLink(value: SettingsPage.wallpaper) {
                    HStack {
                        Text("壁纸")
                        Spacer()
                        Text(wallpaperSummary)
                            .foregroundStyle(.secondary)
                    }
                }
                #endif
                #if os(macOS)
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
                #endif
            }

            Section("智能歌单") {
                Picker("智能歌单排序", selection: $settings.smartPlaylistSort) {
                    ForEach(SmartPlaylistSortOrder.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }
            }

            Section("存储设置") {
                NavigationLink(value: SettingsPage.storage) {
                    Label("存储空间", systemImage: "internaldrive")
                }
            }

            #if os(macOS)
            Section("通用") {
                Toggle("在菜单栏显示", isOn: $showMenuBarPlayer)
                NavigationLink(value: SettingsPage.shortcuts) {
                    Label("快捷键", systemImage: "keyboard")
                }
            }
            #endif

            SyncSettingsSection()

            AboutSections(
                info: HAoAboutInfo(version: appVersion, build: appBuild ?? "—"),
                showsDisclaimer: $showsDisclaimer
            )
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        #if os(macOS)
        .navigationDestination(for: SettingsPage.self) { page in
            Group {
                switch page {
                case .storage:
                    StorageSpaceView {
                        openDestination(.downloaded)
                    }
                case .audioSources:
                    AudioSourcesPage()
                case .shortcuts:
                    ShortcutSettingsView()
                case .licenses:
                    OpenSourceLicensesView()
                }
            }
            .navigationBarBackButtonHidden()
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    switch page {
                    case .storage: Text("存储空间").font(Theme.Typography.cardTitle)
                    case .audioSources: Text("音源").font(Theme.Typography.cardTitle)
                    case .shortcuts: Text("快捷键").font(Theme.Typography.cardTitle)
                    case .licenses: Text("开源许可与致谢").font(Theme.Typography.cardTitle)
                    }
                }
            }
        }
        #endif
    }

    /// "自定义 2 个" / "未导入" for the 音源 row.
    private var audioSourcesSummary: String {
        let custom = customSources.enabledSources.count
        if custom == 0 { return "未导入" }
        return "自定义 \(custom) 个"
    }

    /// "已开启" / "已关闭" / "未设置" for the wallpaper row.
    private var wallpaperSummary: String {
        if settings.wallpaperEnabled { return "已开启" }
        return settings.wallpaperCurrent.isEmpty ? "未设置" : "已关闭"
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private var appBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

}

#if os(macOS)
private struct SettingsToastOverlay: View {
    @ObservedObject private var toasts = ToastCenter.shared

    var body: some View {
        Group {
            if let toast = toasts.current {
                ToastView(toast: toast)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, Theme.Spacing.control)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(AppAnimation.spring, value: toasts.current)
        .allowsHitTesting(false)
    }
}

/// Keep navigation and the title in the native, compact titlebar toolbar.
/// Settings scenes retain their view state when closed, so reset the path here.
struct SettingsWindowToolbar: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> ToolbarHost {
        let view = ToolbarHost()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ nsView: ToolbarHost, context: Context) {
        nsView.onClose = onClose
        nsView.updateToolbar()
    }

    final class ToolbarHost: NSView {
        var onClose: () -> Void = {}
        private var closeObserver: AnyCancellable?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            closeObserver = window.map { window in
                NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
                    .sink { [weak self] _ in self?.onClose() }
            }
            updateToolbar()
        }

        func updateToolbar() {
            guard let window, window.toolbarStyle != .unifiedCompact else { return }
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, window.toolbarStyle != .unifiedCompact else { return }
                window.toolbarStyle = .unifiedCompact
            }
        }
    }
}
#endif
