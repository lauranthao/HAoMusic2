import CoreImage.CIFilterBuiltins
import SwiftUI

struct LoginSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case sms = "手机验证码"
        case cookie = "Cookie 登录"

        var id: String { rawValue }
    }

    private enum Phase: Equatable {
        case loading
        case waiting          // 801
        case scanned(String)  // 802, nickname
        case expired          // 800
        case success
        case failed(String)
    }

    @State private var mode: Mode = .qr
    @State private var phase: Phase = .loading
    @State private var qrImage: PlatformImage?
    @State private var unikey: String?
    @State private var pollTask: Task<Void, Never>?

    // SMS login
    @State private var phone = ""
    @State private var code = ""
    @State private var smsCooldown = 0
    @State private var smsSending = false
    @State private var smsLoggingIn = false
    @State private var smsMessage: String?
    @State private var cooldownTask: Task<Void, Never>?
    @State private var cookieHeader = ""
    @State private var cookieMessage: String?
    @State private var cookieTask: Task<Void, Never>?
    @State private var cookieAttempt: UUID?
    @State private var syncedLoggingIn = false
    @State private var isPresented = false

    /// Reported to the unified login switcher (I2): while a login attempt
    /// is in flight the switcher holds still and the sheet cannot close.
    /// `onDone` runs instead of dismissing when the sheet is embedded in
    /// the unified switcher; nil dismisses directly (standalone use).
    @Binding var isBusy: Bool
    var onDone: (() -> Void)? = nil

    init(isBusy: Binding<Bool> = .constant(false), onDone: (() -> Void)? = nil) {
        _isBusy = isBusy
        self.onDone = onDone
    }

    @EnvironmentObject private var account: AccountStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// A login attempt is in flight (QR success is saving via bootstrap):
    /// the unified switcher holds still while this is true.
    private var isLoginBusy: Bool {
        phase == .success || smsLoggingIn || syncedLoggingIn || cookieAttempt != nil
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { mode in
                    Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(smsLoggingIn || syncedLoggingIn)
            .padding(.top, Theme.Spacing.small)
            .padding(.horizontal, Theme.Layout.contentInset)

            switch mode {
            case .qr:
                qrSection
            case .sms:
                smsSection
            case .cookie:
                cookieSection
            }

            SyncedLoginButtons(onStart: {
                syncedLoggingIn = true
                cancelCookieLogin()
                pollTask?.cancel()
            }, onFinished: { signedIn in
                syncedLoggingIn = false
                if signedIn { if let onDone { onDone() } else { dismiss() } }
                else if mode == .qr, !account.isLoggedIn { startLogin(reusingKey: true) }
            })
            .disabled(smsLoggingIn || cookieAttempt != nil)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .onAppear {
            isPresented = true
            startLogin()
        }
        .onDisappear {
            isPresented = false
            cancelCookieLogin()
            pollTask?.cancel()
            cooldownTask?.cancel()
        }
        .onChange(of: isLoginBusy) { isBusy = $0 }
        #if os(iOS)
        // Resume on notifications, not scenePhase: iPadOS 16 does not keep
        // scenePhase current inside presented hosts (F2 lifecycle).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard mode == .qr else { return }
            if case .failed = phase { startLogin(reusingKey: true) }
            else if pollTask == nil || pollTask?.isCancelled == true { startLogin(reusingKey: true) }
        }
        #else
        .onChange(of: scenePhase) { _ in
            guard scenePhase == .active, mode == .qr else { return }
            if case .failed = phase { startLogin(reusingKey: true) }
            else if pollTask == nil || pollTask?.isCancelled == true { startLogin(reusingKey: true) }
        }
        #endif
        .onChange(of: mode) { _ in
            cancelCookieLogin()
            pollTask?.cancel()
            if mode == .qr { startLogin(reusingKey: true) }
        }
    }

    // MARK: - QR

    private var qrSection: some View {
        VStack(spacing: Theme.Spacing.section) {
            Text("使用官方 App 扫码登录")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)

            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                    .fill(.white)
                    .frame(width: 208, height: 208)
                    .shadow(color: Theme.Shadow.card.color, radius: Theme.Shadow.card.radius, x: Theme.Shadow.card.x, y: Theme.Shadow.card.y)
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))

                if let qrImage {
                    Image(platformImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 180, height: 180)
                        .blur(radius: overlayVisible ? 3 : 0)
                } else {
                    ProgressView()
                }

                if overlayVisible {
                    VStack(spacing: Theme.Spacing.small) {
                        switch phase {
                        case .expired:
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(Theme.accentText)
                            Text("二维码已失效")
                                .font(Theme.Typography.caption.weight(.medium))
                            Button("刷新") {
                                startLogin()
                            }
                            .font(Theme.Typography.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.control)
                            .padding(.vertical, Theme.Spacing.small)
                            .background(Theme.accentGradient, in: Capsule())
                            .buttonStyle(.pressable)
                            .controlSize(.small)
                        case .scanned(let nickname):
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(Theme.success)
                            Text("已扫码")
                                .font(Theme.Typography.secondary.weight(.semibold))
                            Text("\(nickname)，请在手机上确认")
                                .font(Theme.Typography.badge)
                                .foregroundStyle(.secondary)
                        default:
                            EmptyView()
                        }
                    }
                    .padding(Theme.Spacing.control)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                }
            }

            Group {
                switch phase {
                case .loading:
                    Text("正在获取二维码…")
                case .waiting:
                    Text("打开官方 App，扫一扫登录")
                case .scanned:
                    Text("等待手机确认…")
                case .expired:
                    Text("二维码已失效，请刷新")
                case .success:
                    Text("登录成功！")
                case .failed(let message):
                    Text(message).foregroundStyle(Theme.accentText)
                }
            }
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)

            #if os(iOS)
            Text("只有一台设备？截图二维码，到官方 App 的扫一扫里从相册识别")
                .font(Theme.Typography.badge)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Layout.contentInset)
            #endif
        }
    }

    private var overlayVisible: Bool {
        switch phase {
        case .expired, .scanned: return true
        default: return false
        }
    }

    /// Starts (or resumes) the QR login. Polling tolerates transient network
    /// errors (the app being backgrounded while the user scans) instead of
    /// giving up on the first failure.
    private func startLogin(reusingKey: Bool = false) {
        guard isPresented, mode == .qr, !smsLoggingIn, !syncedLoggingIn, cookieAttempt == nil else { return }
        pollTask?.cancel()
        let existingKey = reusingKey ? unikey : nil
        if existingKey == nil {
            phase = .loading
            qrImage = nil
        } else {
            phase = .waiting
        }
        pollTask = Task {
            do {
                let key: String
                if let existingKey {
                    key = existingKey
                } else {
                    key = try await MusicAPI.qrKey()
                    try Task.checkCancellation()
                    unikey = key
                    guard let loginURL = MusicAPI.qrLoginURL(unikey: key) else { throw MusicAPIError.notConfigured }
                    qrImage = Self.generateQR(from: loginURL)
                    phase = .waiting
                }

                var consecutiveErrors = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1.2))
                    let check: MusicAPI.QRCheckResponse
                    do {
                        check = try await MusicAPI.qrCheck(unikey: key)
                        consecutiveErrors = 0
                    } catch {
                        // Cancellation is not a transient network error.
                        // Retrying it would keep a stopped poll alive.
                        if Task.isCancelled { throw error }
                        consecutiveErrors += 1
                        if consecutiveErrors >= 15 { throw error }
                        continue
                    }
                    if Task.isCancelled {
                        // qrCheck can finish after this poll was cancelled.
                        // Code 803 has already stored Set-Cookie, so bootstrap
                        // has to run on a task that cancellation will not abort.
                        if check.code == 803 {
                            await Task { @MainActor in await account.bootstrap() }.value
                        }
                        return
                    }
                    switch check.code {
                    case 800:
                        phase = .expired
                        unikey = nil
                        return
                    case 801:
                        if case .waiting = phase {} else { phase = .waiting }
                    case 802:
                        phase = .scanned(check.nickname ?? "")
                    case 803:
                        phase = .success
                        await account.bootstrap()
                        try Task.checkCancellation()
                        ToastCenter.shared.show(String(localized: "欢迎回来，\(account.profile?.nickname ?? "")"))
                        if let onDone { onDone() } else { dismiss() }
                        return
                    default:
                        break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - SMS

    private var smsSection: some View {
        VStack(spacing: Theme.Spacing.component) {
            VStack(spacing: Theme.Spacing.control) {
                HStack(spacing: Theme.Spacing.small) {
                    Image(systemName: "iphone")
                        .font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 20)
                    Text("+86").font(Theme.Typography.secondary.weight(.medium))
                    Rectangle().fill(.quaternary).frame(width: 1, height: 20)
                    TextField("手机号", text: $phone)
                        .textFieldStyle(.plain).font(Theme.Typography.secondary)
                        #if os(iOS)
                        .keyboardType(.phonePad).textContentType(.telephoneNumber)
                        #endif
                }
                .fieldChrome()

                HStack(spacing: Theme.Spacing.small) {
                    TextField("验证码", text: $code)
                        .textFieldStyle(.plain).font(Theme.Typography.secondary)
                        #if os(iOS)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                        #endif
                    Button {
                        sendCode()
                    } label: {
                        Group {
                            if smsSending {
                                ProgressView().controlSize(.small)
                            } else if smsCooldown > 0 {
                                Text("\(smsCooldown)s").monospacedDigit()
                            } else {
                                Text("获取验证码")
                            }
                        }
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(canSendCode ? Theme.accentText : .secondary)
                    }
                    .buttonStyle(.plain).disabled(!canSendCode)
                }
                .fieldChrome()
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            if let smsMessage {
                Text(smsMessage)
                    .font(Theme.Typography.caption).foregroundStyle(Theme.accentText)
                    .multilineTextAlignment(.center).padding(.horizontal, Theme.Layout.contentInset)
            }

            Button {
                loginWithCode()
            } label: {
                Group {
                    if smsLoggingIn {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Text("登录")
                    }
                }
                .font(Theme.Typography.secondary.weight(.semibold)).foregroundStyle(canLogin ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, Theme.Spacing.control)
                .background(
                    Capsule().fill(canLogin ? AnyShapeStyle(Theme.accentGradient)
                                            : AnyShapeStyle(Color.secondary.opacity(0.25)))
                )
            }
            .buttonStyle(.pressable).disabled(!canLogin)
            .padding(.horizontal, Theme.Layout.contentInset).padding(.top, Theme.Spacing.micro)

            // Demoted below the form: SMS is the less reliable path, QR is
            // the default — one short line, no accent banner.
            Text("短信登录可能被风控拦截")
                .font(Theme.Typography.badge)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private var canSendCode: Bool { !smsSending && smsCooldown == 0 && phone.count >= 11 }
    private var canLogin: Bool { !smsLoggingIn && !syncedLoggingIn && cookieAttempt == nil && phone.count >= 11 && code.count >= 4 }


    private func sendCode() {
        smsSending = true
        smsMessage = nil
        Task {
            defer { smsSending = false }
            do {
                try await MusicAPI.sendSMSCode(phone: phone)
                smsMessage = String(localized: "验证码已发送")
                smsCooldown = 60
                cooldownTask?.cancel()
                cooldownTask = Task {
                    while smsCooldown > 0, !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        smsCooldown -= 1
                    }
                }
            } catch {
                smsMessage = error.localizedDescription
            }
        }
    }

    private func loginWithCode() {
        guard canLogin else { return }
        smsLoggingIn = true
        smsMessage = nil
        Task {
            defer { smsLoggingIn = false }
            do {
                try await MusicAPI.loginCellphone(phone: phone, captcha: code)
                pollTask?.cancel()
                await account.bootstrap()
                ToastCenter.shared.show(String(localized: "欢迎回来，\(account.profile?.nickname ?? "")"))
                if let onDone { onDone() } else { dismiss() }
            } catch {
                smsMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Cookie

    private var cookieSection: some View {
        VStack(spacing: Theme.Spacing.component) {
            Text("在浏览器登录网易云音乐后，粘贴包含 MUSIC_U 的 Cookie；可同时包含 __csrf。请勿分享 Cookie。")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)

            SecureField("Cookie 内容", text: $cookieHeader)
                .textFieldStyle(.plain)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .fieldChrome()
                .disabled(cookieAttempt != nil)
                .onSubmit { loginWithCookie() }

            if let cookieMessage {
                Text(cookieMessage)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.accentText)
                    .multilineTextAlignment(.center)
            }

            Button(action: loginWithCookie) {
                Group {
                    if cookieAttempt != nil {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Text("登录")
                    }
                }
                .font(Theme.Typography.secondary.weight(.semibold)).foregroundStyle(cookieAttempt != nil || smsLoggingIn || syncedLoggingIn || cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary : Color.white)
                .frame(maxWidth: .infinity).padding(.vertical, Theme.Spacing.control)
                .background(
                    Capsule().fill(cookieAttempt != nil || smsLoggingIn || syncedLoggingIn || cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? AnyShapeStyle(Color.secondary.opacity(0.25)) : AnyShapeStyle(Theme.accentGradient))
                )
            }
            .buttonStyle(.pressable)
            .disabled(cookieAttempt != nil || smsLoggingIn || syncedLoggingIn || cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func cancelCookieLogin() {
        cookieAttempt = nil
        cookieTask?.cancel()
        cookieTask = nil
        cookieHeader = ""
    }

    private func loginWithCookie() {
        guard isPresented, mode == .cookie, cookieAttempt == nil, !smsLoggingIn, !syncedLoggingIn else { return }
        let attempt = UUID()
        cookieAttempt = attempt
        cookieMessage = nil
        let header = cookieHeader
        cookieTask = Task {
            defer {
                if cookieAttempt == attempt {
                    cookieAttempt = nil
                    cookieTask = nil
                }
            }
            do {
                try await account.importCookieLogin(header) {
                    isPresented && mode == .cookie && cookieAttempt == attempt
                }
                // installLogin clears the previous account's playlists and
                // liked tracks. Fetch them even if this sheet task is cancelled
                // after the credentials are committed.
                await Task { @MainActor in await account.refreshLibrary() }.value
                try Task.checkCancellation()
                guard isPresented, mode == .cookie, cookieAttempt == attempt else { return }
                cookieHeader = ""
                ToastCenter.shared.show(String(localized: "欢迎回来，\(account.profile?.nickname ?? "")"))
                if let onDone { onDone() } else { dismiss() }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, cookieAttempt == attempt else { return }
                cookieMessage = error.localizedDescription
            }
        }
    }

    private static func generateQR(from string: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: 180, height: 180))
        #elseif os(iOS)
        return UIImage(cgImage: cgImage)
        #endif
    }
}

private extension View {
    func fieldChrome() -> some View {
        self
            .padding(.horizontal, Theme.Spacing.control).padding(.vertical, Theme.Spacing.control)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
    }
}
