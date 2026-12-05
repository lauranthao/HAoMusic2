import SwiftUI

struct SidebarView: View {
    @Binding var selection: SidebarItem
    @Binding var showLogin: Bool

    @EnvironmentObject private var account: AccountStore
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var avatarImage: PlatformImage?
#if os(iOS)
    // iPad renders this sidebar layout (IOSMainWindow routes .pad to MainWindow)
    // and, unlike the iPhone tab bar, had no Settings entry — leaving audio
    // quality and other options unreachable (#67/#59). Surface it in the footer.
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
#endif

    var body: some View {
        List {
            Section {
                row(.home, title: "推荐", icon: "house.fill")
                row(.explore, title: "精选", icon: "square.grid.2x2.fill")
                row(.fm, title: "漫游", icon: "wave.3.right.circle.fill")
            }

            Section("我的") {
                if account.hasAuthCookie {
                    row(.likedSongs, title: "我喜欢的音乐", icon: "heart.fill")
                }
                row(.downloaded, title: "已下载", icon: "arrow.down.circle.fill")
                // Device-local smart playlists work without login, like
                // downloads — so the row sits outside the auth gate.
                row(.smartPlaylists, title: "智能歌单", icon: "wand.and.stars")
                if account.hasAuthCookie {
                    row(.daily, title: "每日推荐", icon: "calendar")
                    row(.recents, title: "最近播放", icon: "clock.fill")
                    row(.collections, title: "我的收藏", icon: "star.fill")
                    row(.cloud, title: "音乐云盘", icon: "icloud.fill")
                }
            }

            if account.hasAuthCookie {
                if !account.createdPlaylists.isEmpty {
                    Section {
                        ForEach(account.createdPlaylists) { playlist in
                            playlistRow(playlist)
                        }
                    } header: {
                        HStack {
                            Text("创建的歌单")
                            Spacer()
                            Button {
                                showNewPlaylist = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 16, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            // One shared row inset (Theme.Spacing.small): the
                            // header's trailing edge aligns with the rows'.
                            .padding(.trailing, Theme.Spacing.small)
                        }
                    }
                }

                if !account.subscribedPlaylists.isEmpty {
                    Section("收藏的歌单") {
                        ForEach(account.subscribedPlaylists) { playlist in
                            playlistRow(playlist)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
#if os(macOS)
        // Unlike .hidden, .never also applies when a mouse is connected.
        .scrollIndicators(.never)
#endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            accountFooter
        }
        .task(id: account.profile?.avatarUrl) {
            if let url = account.profile?.avatarUrl?.resizedImageURL(96) {
                avatarImage = await ImageCache.shared.image(for: url)
            } else {
                avatarImage = nil
            }
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        try await MusicAPI.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
    }

    private func row(_ item: SidebarItem, title: LocalizedStringKey, icon: String) -> some View {
        SidebarRow(
            title: title, icon: icon, isSelected: selection == item,
            action: { selection = item }
        )
    }

    private func playlistRow(_ playlist: PlaylistSummary) -> some View {
        SidebarPlaylistRow(
            playlist: playlist,
            isSelected: selection == .playlist(playlist.id),
            action: { selection = .playlist(playlist.id) }
        )
        .contextMenu {
            Button("播放") {
                Task {
                    if let detail = try? await MusicAPI.playlistDetail(id: playlist.id) {
                        await playPlaylist(detail)
                    }
                }
            }
            Divider()
            if playlist.creator?.userId == account.profile?.userId {
                Button("删除歌单", role: .destructive) {
                    Task {
                        do {
                            try await MusicAPI.deletePlaylist(id: playlist.id)
                        } catch {
                            ToastCenter.shared.show(error.localizedDescription)
                        }
                        await account.refreshLibrary()
                    }
                }
            } else {
                Button("取消收藏") {
                    Task {
                        do {
                            try await MusicAPI.subscribePlaylist(id: playlist.id, subscribe: false)
                        } catch {
                            ToastCenter.shared.show(error.localizedDescription)
                        }
                        await account.refreshLibrary()
                    }
                }
            }
        }
    }

    private func playPlaylist(_ detail: MusicAPI.PlaylistDetailResponse) async {
        var tracks = detail.playlist.tracks
        if tracks.count < detail.playlist.trackCount {
            let ids = detail.playlist.trackIds.map(\.id)
            if let full = try? await MusicAPI.songDetails(ids: Array(ids.prefix(1000))) {
                tracks = full.songs
            }
        }
        PlayerService.shared.play(tracks: tracks, source: .playlist(detail.playlist.id))
    }

    @ViewBuilder
    private var accountFooter: some View {
        VStack(spacing: 0) {
            Rectangle().fill(.primary.opacity(0.08)).frame(height: 0.5)
            HStack(spacing: 0) {
                accountEntry
                    .frame(maxWidth: .infinity, alignment: .leading)
#if os(iOS)
                // iPad-only entries (macOS has toolbar search + the Cmd+, scene).
                // The desktop toolbar doesn't surface search/settings on iPad, so
                // put reliable entries in the always-visible footer (#59/#67).
                Button {
                    selection = .search
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("搜索"))

                Button {
                    presentSettingsSheet()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, Theme.Spacing.small)
                .accessibilityLabel(Text("设置"))
#endif
            }
        }
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var accountEntry: some View {
        if let profile = account.profile {
            AccountChip(profile: profile, avatarImage: avatarImage)
                .padding(.horizontal, Theme.Spacing.small)
                .padding(.vertical, Theme.Spacing.small)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                SyncedLoginButtons()
                    .padding(.horizontal, Theme.Spacing.control)
                Button {
                    showLogin = true
                } label: {
                    HStack(spacing: Theme.Spacing.small) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                        Text("登录账号")
                            .font(Theme.Typography.caption.weight(.medium))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.Spacing.control)
                .padding(.vertical, Theme.Spacing.small)
            }
        }
    }
}

// MARK: - Account chip

private struct AccountChip: View {
    let profile: UserProfile
    let avatarImage: PlatformImage?

    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var manager = MusicAccountManager.shared
    @ObservedObject private var mode = AggregateMode.shared
    @State private var showPopover = false
    @State private var showAddLogin = false
    @State private var isHovering = false

    /// Switchable accounts (one row per signed-in provider).
    private var entries: [LibraryAccountEntry] { LibraryAccountEntry.entries() }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: Theme.Spacing.small) {
                avatar(diameter: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.nickname)
                        .font(Theme.Typography.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(Theme.Typography.badge)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if profile.vipType > 0 {
                        Text("黑胶 VIP")
                            .font(Theme.Typography.badge.weight(.medium))
                            .foregroundStyle(Theme.accentText)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.small)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.06) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(AppAnimation.quick) { isHovering = hovering }
        }
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            accountSwitcher
        }
    }

    /// Provider name, plus the account count when more than one account
    /// can be switched to.
    private var subtitle: String {
        let count = entries.count
        return count > 1 ? "\(account.provider.name) · \(count) 个账号" : account.provider.name
    }

    @ViewBuilder
    private func avatar(diameter: CGFloat) -> some View {
        if let avatarImage {
            Image(platformImage: avatarImage.circularCropped(diameter: diameter))
                .resizable()
                .frame(width: diameter, height: diameter)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: diameter - 2))
                .foregroundStyle(.tertiary)
                .frame(width: diameter, height: diameter)
        }
    }

    /// I8: the popover is an account switcher, styled like the settings
    /// account cards — 40pt avatar, platform + nickname, membership
    /// subtitle, validity dot, current checkmark. Tapping a row switches
    /// to that account; the bottom row adds an account or logs out.
    private var accountSwitcher: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                if let item = mode.account(of: entry.provider) {
                    accountRow(entry: entry, item: item)
                }
            }
            Rectangle().fill(.primary.opacity(0.08)).frame(height: 0.5)
            HStack(spacing: Theme.Spacing.small) {
                Button { showAddLogin = true } label: {
                    Label("添加账号", systemImage: "plus.circle")
                        .font(Theme.Typography.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                Spacer()
                Button(role: .destructive) {
                    Task {
                        do {
                            try await account.logout()
                            showPopover = false
                        } catch { ToastCenter.shared.show(error.localizedDescription) }
                    }
                } label: {
                    Text("退出登录")
                        .font(Theme.Typography.caption.weight(.medium))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.vertical, Theme.Spacing.small)
        }
        .frame(width: 280)
        .padding(.vertical, Theme.Spacing.small)
        .sheet(isPresented: $showAddLogin) {
            UnifiedLoginSheet(initialProvider: account.provider, addsAccount: true, onDone: {
                showAddLogin = false
                showPopover = false
            })
        }
    }

    private func accountRow(entry: LibraryAccountEntry, item: MusicAccount) -> some View {
        let isCurrent = manager.currentID == item.id
        return Button {
            guard !isCurrent else { return }
            Task {
                do {
                    try await manager.select(item)
                    showPopover = false
                } catch { ToastCenter.shared.show(error.localizedDescription) }
            }
        } label: {
            HStack(spacing: Theme.Spacing.small) {
                CachedAsyncImage(url: entry.avatarURL) {
                    ZStack {
                        Circle().fill(.quaternary.opacity(0.5))
                        Text(String(entry.nickname.prefix(1)))
                            .font(Theme.Typography.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.nickname)
                        .font(Theme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(entry.provider.name) · \(manager.membershipTitle(for: item))")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                AccountValidityBadge(status: manager.validity(for: item))
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.vertical, Theme.Spacing.small)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityHint(isCurrent ? "使用中" : "轻点切换到此账号")
    }
}

// MARK: - Rows

private struct SidebarRow: View {
    let title: LocalizedStringKey
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } icon: {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(isSelected ? Theme.accentText : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.small)
            .background(selectionBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: Theme.Spacing.small))
    }

    @ViewBuilder
    private var selectionBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }
}

private struct SidebarPlaylistRow: View {
    let playlist: PlaylistSummary
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.small) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(64), animated: false)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(playlist.name)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, 6)
            .background(selectionBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: Theme.Spacing.small))
    }

    @ViewBuilder
    private var selectionBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }
}
