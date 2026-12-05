// Account management section: saved accounts, guest cards, add / import / export.
//
// Licence attribution: see ThirdPartyNotices. The card row uses a plain
// horizontal ScrollView.
import SwiftUI

/// Presentation state for the account section. Sheets, alerts and dialogs are
/// hosted on the settings Form (see `MusicAccountsPresenter`): on iOS a
/// presentation attached to a Section/row is torn down when the List re-renders.
@MainActor
final class MusicAccountsPresentation: ObservableObject {
    @Published var addingProvider: MusicProvider?
    @Published var errorMessage: String?
    @Published var pendingRemoval: MusicAccount?
    @Published var showingPlatformOrder = false
}

struct MusicAccountsSection: View {
    @ObservedObject private var manager = MusicAccountManager.shared
    @ObservedObject var presentation: MusicAccountsPresentation
    /// Aggregate mode (Phase 5, N2): the cards' switches enable/disable
    /// each account for aggregate browsing.
    @ObservedObject private var mode = AggregateMode.shared
    /// The listener's platform order (Phase 4, N17): the card row
    /// follows it, so reordering in 排序与优选 moves the cards.
    @ObservedObject private var orderStore = PlatformOrderStore.shared

    /// iPhone page inset (Theme.Spacing.section = 20) on
    /// iOS, Theme.Layout.contentInset (24) on macOS.
    private var pageInset: CGFloat {
        #if os(iOS)
        Theme.Spacing.section
        #else
        Theme.Layout.contentInset
        #endif
    }
    /// Account-card width: 112pt on compact (3 cards visible on iPhone),
    /// 132pt on regular width.
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var cardWidth: CGFloat { horizontalSizeClass == .compact ? 112 : 132 }
    #else
    private var cardWidth: CGFloat { 132 }
    #endif

    var body: some View {
        Section("账号管理") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Theme.Spacing.control) {
                    // One pass in platform order: each provider's saved
                    // account card(s), then its guest card when it has
                    // one — so the row itself follows the order, not
                    // "saved first, guests last".
                    ForEach(orderStore.order, id: \.self) { provider in
                        ForEach(manager.accounts.filter { $0.provider == provider }) { item in
                            accountCard(item)
                        }
                        if guestProviders.contains(provider) {
                            guestCard(provider)
                        }
                    }
                }
                .padding(.horizontal, pageInset)
                .padding(.vertical, Theme.Spacing.control)
            }
            .listRowInsets(EdgeInsets())
            .accessibilityIdentifier("musicAccountCards")
            .disabled(manager.isSwitching)
            Button {
                presentation.showingPlatformOrder = true
            } label: {
                actionLabel("排序与优选", systemImage: "arrow.up.arrow.down")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            Menu {
                // Only platforms with a login flow can add an account.
                ForEach(MusicProvider.allCases.filter { $0.supports(.login) }) { provider in
                    Button(provider.name) {
                        // Scanning adds the account to the list; the active platform stays as is.
                        presentation.addingProvider = provider
                    }
                }
            } label: {
                actionLabel("添加账号", systemImage: "person.badge.plus")
            }
            .modifier(AccountActionStyle(isMenu: true))
            .disabled(manager.isSwitching)
            Button {
                do {
                    Platform.copyToPasteboard(string: try manager.exportLoginData())
                    ToastCenter.shared.show("登录数据已复制到剪贴板")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("导出登录数据到剪贴板", systemImage: "square.and.arrow.up")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            Button {
                do {
                    let count = try manager.importLoginData(Platform.pasteboardString() ?? "")
                    ToastCenter.shared.show(count > 0 ? "已导入 \(count) 个账号，可在列表中切换" : "当前账号已登录，无需重复导入")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("从剪贴板导入登录数据", systemImage: "square.and.arrow.down")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            if manager.isSwitching { ProgressView("正在切换账号…") }
        }
        .task(id: "\(manager.currentID ?? "guest")|\(manager.accounts.map { "\($0.id):\($0.credentials.hashValue)" }.sorted().joined(separator: "|"))") {
            do { try manager.rememberCurrent() } catch { presentation.errorMessage = error.localizedDescription }
            await manager.refreshMemberships()
        }
        // F1: fill in real QQ nicknames/avatars for saved accounts that
        // still show the placeholder (runs when the list opens).
        .task { await manager.backfillMissingQQProfiles() }
    }

    /// The card is two tap targets, not one: the top half switches the
    /// base account, the switch below enables/disables this account for
    /// aggregate browsing. (A Toggle inside the card's onTapGesture would
    /// fire both actions on one tap.)
    private func accountCard(_ item: MusicAccount) -> some View {
        let isCurrent = manager.currentID == item.id
        return VStack(spacing: Theme.Spacing.small) {
            Button {
                guard !isCurrent else { return }
                Task { await perform { try await manager.select(item) } }
            } label: {
                VStack(spacing: Theme.Spacing.small) {
                    CachedAsyncImage(url: item.avatarURL.flatMap(URL.init(string:))) {
                        ZStack {
                            Circle().fill(.quaternary.opacity(0.5))
                            Text(String(item.nickname.prefix(1)))
                                .font(Theme.Typography.sectionTitle)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 72, height: 72)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(isCurrent ? Theme.accent : .clear, lineWidth: 2))
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(.white, Theme.accent)
                        }
                    }
                    .padding(.top, Theme.Spacing.tight)
                    Text(item.nickname).font(Theme.Typography.secondary.weight(.semibold)).lineLimit(1)
                    Text(item.provider.name).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(membershipTitle(item))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(item.membership?.membership.isMember == true ? Theme.accentText : .secondary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            Toggle("启用", isOn: Binding(
                get: { mode.isUsing(item) },
                set: { _ in Task { await perform { try await mode.toggle(item) } } }
            ))
            .font(Theme.Typography.caption)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(manager.isSwitching)
        }
        .padding(.bottom, Theme.Spacing.tight)
        .padding(Theme.Spacing.control)
        .frame(width: cardWidth)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous).fill(.quaternary.opacity(isCurrent ? 0.9 : 0.5)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous).strokeBorder(isCurrent ? Theme.accent.opacity(0.6) : .clear, lineWidth: 1))
        .overlay(alignment: .topLeading) {
            AccountValidityBadge(status: manager.validity(for: item)).padding(Theme.Spacing.control)
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
        .contextMenu {
            if !isCurrent { Button("切换到此账号", systemImage: "arrow.left.arrow.right") { Task { await perform { try await manager.select(item) } } } }
            // Removal lives only here now (Phase 5, N2): the red minus
            // button on the card is gone.
            Button("移除账号", systemImage: "minus.circle", role: .destructive) { presentation.pendingRemoval = item }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityHint(isCurrent ? "使用中" : "轻点切换到此账号")
    }

    /// Platforms without a saved account, plus the one currently browsed signed out.
    private var guestProviders: [MusicProvider] {
        let saved = Set(manager.accounts.map(\.provider))
        return orderStore.order.filter { !saved.contains($0) || manager.isBrowsingAsGuest($0) }
    }

    /// A blank card for a platform with no account: tapping browses it as a guest,
    /// and its login button adds an account for that platform. Same two-target
    /// shape as the account card: the top half browses as a guest, the switch
    /// below enables/disables guest browsing for aggregate mode.
    private func guestCard(_ provider: MusicProvider) -> some View {
        let isCurrent = manager.isBrowsingAsGuest(provider)
        return VStack(spacing: Theme.Spacing.small) {
            Button {
                guard !isCurrent else { return }
                Task { await perform { try await manager.browseAsGuest(provider) } }
            } label: {
                VStack(spacing: Theme.Spacing.small) {
                    ZStack {
                        Circle().strokeBorder(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        Image(systemName: "person.fill")
                            .font(Theme.Typography.sectionTitle)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(width: 72, height: 72)
                    .overlay(Circle().strokeBorder(isCurrent ? Theme.accent : .clear, lineWidth: 2))
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(.white, Theme.accent)
                        }
                    }
                    .padding(.top, Theme.Spacing.tight)
                    Text(isCurrent ? "游客" : "未登录").font(Theme.Typography.secondary.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                    Text(provider.name).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            if provider.supports(.login) {
                Button("登录") { presentation.addingProvider = provider }
                    .font(Theme.Typography.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .buttonStyle(.borderless)
                    .lineLimit(1)
            }
            Toggle("启用", isOn: Binding(
                get: { mode.isUsingGuest(provider) },
                set: { _ in mode.toggleGuest(provider) }
            ))
            .font(Theme.Typography.caption)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(manager.isSwitching)
        }
        .padding(.bottom, Theme.Spacing.tight)
        .padding(Theme.Spacing.control)
        .frame(width: cardWidth)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous).fill(.quaternary.opacity(isCurrent ? 0.9 : 0.25)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous)
            .strokeBorder(isCurrent ? Theme.accent.opacity(0.6) : Color.secondary.opacity(0.2),
                          style: StrokeStyle(lineWidth: 1, dash: isCurrent ? [] : [5, 4])))
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.detail, style: .continuous))
        .contextMenu {
            if !isCurrent {
                Button("以游客身份浏览", systemImage: "arrow.left.arrow.right") {
                    Task { await perform { try await manager.browseAsGuest(provider) } }
                }
            }
            if provider.supports(.login) {
                Button("登录\(provider.name)", systemImage: "person.badge.plus") { presentation.addingProvider = provider }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityLabel("\(provider.name)，未登录")
        .accessibilityHint(isCurrent ? "正在以游客身份浏览" : "轻点以游客身份浏览")
    }

    /// The label spans the row so the whole row, not just its text, is tappable.
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func perform(_ action: () async throws -> Void) async {
        do { try await action() } catch { presentation.errorMessage = error.localizedDescription }
    }
    private func membershipTitle(_ item: MusicAccount) -> String { manager.membershipTitle(for: item) }
}

/// Whether the saved login still works on its platform: green valid, red expired,
/// gray while checking or when the platform cannot tell.
struct AccountValidityBadge: View {
    let status: MusicAccountValidity

    var body: some View {
        StatusDot(color: color, isChecking: status == .checking, help: status.rawValue,
                  accessibilityLabel: "登录状态：\(status.rawValue)")
    }

    private var color: Color {
        switch status {
        case .valid: return Theme.success
        case .invalid: return Theme.destructive
        case .checking, .unknown: return .secondary
        }
    }
}

/// An 8 pt status dot. Checking is a static dimmed dot, not a 30 fps pulse:
/// the state change (dim → solid) is the feedback.
struct StatusDot: View {
    let color: Color
    var isChecking = false
    let help: String
    let accessibilityLabel: String

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(isChecking ? 0.5 : 1)
            .animation(AppAnimation.quick, value: color)
            .animation(AppAnimation.quick, value: isChecking)
        #if os(macOS)
        .help(help)
        #endif
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
    }
}

/// macOS Forms draw Buttons bordered and Menus as native pop-up buttons with
/// their own icon metrics; render all account actions through one button style
/// and one label layout so icons share a column and titles line up.
struct AccountActionStyle: ViewModifier {
    var isMenu = false

    func body(content: Content) -> some View {
        #if os(macOS)
        Group {
            if isMenu {
                content.menuStyle(.button).menuIndicator(.hidden)
            } else {
                content
            }
        }
        // Plain lets a Menu render its SwiftUI label instead of a native pop-up button.
        .buttonStyle(.plain)
        .labelStyle(AccountActionLabelStyle())
        .foregroundStyle(Theme.accentText)
        .tint(Theme.accentText)
        #else
        content
            .labelStyle(AccountActionLabelStyle())
            .foregroundStyle(Theme.accentText)
            .tint(Theme.accentText)
        #endif
    }
}

/// Fixed 20pt icon column so row labels start on one line on both platforms
/// (was macOS-only). Shared by Settings/About/Storage rows.
struct AccountActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            configuration.icon
                .frame(width: 20, alignment: .center)
            configuration.title
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// Apply to the settings Form, not to a Section, so presentations survive List updates.
struct MusicAccountsPresenter: ViewModifier {
    @ObservedObject var presentation: MusicAccountsPresentation
    @ObservedObject private var manager = MusicAccountManager.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: $presentation.addingProvider) { provider in
                AccountLoginSheet(provider: provider, addsAccount: true)
            }
            .sheet(isPresented: $presentation.showingPlatformOrder) {
                PlatformOrderSheet()
            }
            .alert("账号操作失败", isPresented: Binding(get: { presentation.errorMessage != nil }, set: { if !$0 { presentation.errorMessage = nil } })) {
                Button("好", role: .cancel) { presentation.errorMessage = nil }
            } message: { Text(presentation.errorMessage ?? "") }
            .confirmationDialog("移除此账号？", isPresented: Binding(get: { presentation.pendingRemoval != nil }, set: { if !$0 { presentation.pendingRemoval = nil } }), titleVisibility: .visible) {
                if let item = presentation.pendingRemoval {
                    Button("移除账号", role: .destructive) {
                        Task {
                            do { try await manager.remove(item) } catch { presentation.errorMessage = error.localizedDescription }
                            presentation.pendingRemoval = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { presentation.pendingRemoval = nil }
            } message: { Text("移除本机保存的登录凭证，之后可以重新登录。") }
    }
}

/// Dispatches the login sheet by provider: one unified sheet for all
/// five providers, opening on the requested one (I2). NetEase still
/// switches to the scanned account (single session by design).
struct AccountLoginSheet: View {
    let provider: MusicProvider
    var addsAccount = false

    var body: some View {
        UnifiedLoginSheet(initialProvider: provider, addsAccount: addsAccount)
    }
}
