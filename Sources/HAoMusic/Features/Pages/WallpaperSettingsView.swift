import PhotosUI
import SwiftUI

#if os(iOS)

/// Pick a photo as the app background. The photo is copied into the app
/// sandbox (`Documents/wallpapers/`), so it survives restarts and the
/// photo-library permission is only needed while picking.
struct WallpaperSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @StateObject private var loader = WallpaperImageLoader.shared
    @State private var photoItem: PhotosPickerItem?
    @State private var showingImportFailedAlert = false

    private var hasWallpaper: Bool { !settings.wallpaperCurrent.isEmpty }

    /// Preview and placeholder share one height (208pt, the QR-tile size):
    /// the placeholder must never be taller than the preview it replaces.
    static let previewHeight: CGFloat = 208

    var body: some View {
        Form {
            Section {
                preview
                if hasWallpaper {
                    Toggle("使用壁纸", isOn: $settings.wallpaperEnabled)
                }
            }

            // The photo sits behind every card title; at full sharpness a
            // busy shot wins the contrast fight (review 2026-12-05).
            if hasWallpaper && settings.wallpaperEnabled {
                Section {
                    HStack(spacing: Theme.Spacing.small) {
                        Text("清晰")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: $settings.wallpaperBlur,
                            in: SettingsManager.wallpaperBlurRange,
                            step: 1
                        )
                        Text("模糊")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button("恢复默认") {
                        settings.wallpaperBlur = SettingsManager.defaultWallpaperBlur
                    }
                    .foregroundStyle(Theme.accentText)
                } header: {
                    Text("壁纸模糊")
                } footer: {
                    Text("模糊一点，壁纸上的文字更容易看清；拖到最左就是原图。")
                }
            }

            Section {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("从相册选择", systemImage: "photo")
                        .labelStyle(AccountActionLabelStyle())
                }
                .onChange(of: photoItem) { item in
                    guard let item else { return }
                    importPhoto(item)
                }
                if hasWallpaper {
                    Button("关闭壁纸（保留照片）", role: .destructive) {
                        settings.wallpaperEnabled = false
                        loader.refresh()
                    }
                    .foregroundStyle(Theme.destructiveText)
                    Button("删除壁纸及照片", role: .destructive) {
                        WallpaperStore.delete(settings.wallpaperCurrent)
                        settings.wallpaperCurrent = ""
                        settings.wallpaperEnabled = false
                        loader.refresh()
                    }
                    .foregroundStyle(Theme.destructiveText)
                }
            }
        }
        .navigationTitle("壁纸")
        .navigationBarTitleDisplayMode(.inline)
        .alert("导入失败", isPresented: $showingImportFailedAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("这张图片无法导入，请换一张试试。")
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let image = loader.image {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(height: Self.previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                .accessibilityLabel("当前壁纸")
        } else if hasWallpaper {
            placeholderRow(
                systemImage: "photo.badge.exclamationmark",
                title: "壁纸找不到了",
                subtitle: "之前选的壁纸文件已不在，请重新选择一张。"
            )
        } else {
            placeholderRow(
                systemImage: "photo",
                title: "还没有壁纸",
                subtitle: "从相册选一张照片作为应用背景。"
            )
        }
    }

    private func placeholderRow(systemImage: String, title: String, subtitle: String) -> some View {
        VStack(spacing: Theme.Spacing.small) {
            Image(systemName: systemImage)
                .font(.system(size: Theme.Layout.emptyStateIconSize))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(Theme.Typography.cardTitle)
            Text(subtitle)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: Self.previewHeight, maxHeight: Self.previewHeight)
    }

    private func importPhoto(_ item: PhotosPickerItem) {
        photoItem = nil
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let name = WallpaperStore.importImage(data: data) else {
                showingImportFailedAlert = true
                return
            }
            let previous = settings.wallpaperCurrent
            settings.wallpaperCurrent = name
            settings.wallpaperEnabled = true
            if !previous.isEmpty, previous != name {
                WallpaperStore.delete(previous)
            }
            loader.refresh()
        }
    }
}

#endif
