// Bodian (波点音乐) — HAo Music 实现。
//
// 行为照上游波点移植：其上游是 Mintcolour/bodian-music-api 0.1.2
// (AGPL-3.0，请求签名 / 扫码登录 / 播放鉴权 / 逐字歌词解码）与
// ldm0715/bowen_music (GPL-3.0) 的接口笔记（见 BodianCatalog.swift）。
// 以下代码为 HAo Music 重写，不直接复制上游源码。
// 波点播放仅限中国大陆网络：服务端以 code 407 拒绝时映射为
// BodianError.regionRestricted。
import Foundation

/// 指向一首波点歌曲的播放凭证：鉴权时要把 freeSign 原样带上。
struct BodianTrackReference: Codable, Hashable, Sendable {
    let musicID: String
    var freeSign: String? = nil
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

/// 指向一个波点歌单。source 的含义由服务端定：4 公开歌单、5 账号自建、
/// 6 专辑；AI 歌单按位置打开，排行榜走专用的榜单接口。
struct BodianPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    let source: Int
    /// 首页 AI 歌单（个性化 / 主题歌单）在列表里的位置。
    var aiIndex: Int? = nil
    var passRecName: String? = nil
    /// 波波排行榜：曲目来自 `service/bang/{id}/musics`。
    var isChart: Bool? = nil

    static func ai(index: Int, passRecName: String) -> Self {
        .init(playlistID: "ai:\(index):\(passRecName)", source: 0, aiIndex: index, passRecName: passRecName)
    }
}

enum BodianError: LocalizedError, Equatable {
    case authRequired, regionRestricted(String), notPlayable, previewOnly, business(Int), invalidResponse, qrExpired

    var errorDescription: String? {
        switch self {
        case .authRequired: return "波点音乐登录已失效，请使用波点音乐 App 重新扫码"
        case .regionRestricted(let message): return "\(message)，请检查网络环境"
        case .notPlayable: return "波点音乐暂无此歌曲的播放权限"
        case .previewOnly: return "当前波点账号仅可试听此歌曲"
        case .business(let code): return "波点音乐请求被拒绝（\(code)），请稍后重试"
        case .invalidResponse: return "波点音乐返回了无法识别的数据，请稍后重试"
        case .qrExpired: return "二维码已过期，请刷新"
        }
    }
}

@MainActor
final class BodianMusicAPI {
    static let shared = BodianMusicAPI(persistsSession: true)
    /// 只查歌词的匿名客户端：歌词匹配不走登录账号，也不消耗登录态。
    static let lyricsClient = BodianMusicAPI(deviceID: shared.deviceID)

    static let apiOrigin = "https://bd-api.kuwo.cn"
    static let lyricOrigin = "https://mlyric.kuwo.cn"
    private static let credentialKey = "bodian.session.v1"
    private static let deviceKey = "bodian.device.v1"
    private static let qrLifetime: TimeInterval = 5 * 60
    /// 请求签名用的盐，取自桌面端客户端。
    /// 需父 agent 定夺是否保留 —— 见移交报告“签名盐”一节。
    private static let signingSalt = "kuwotest"

    private let session: URLSession
    private let persistsSession: Bool
    private let now: () -> Date
    let deviceID: String
    private(set) var credentials: [String: String] = [:]
    /// 会话每次变化就换一个值：旧账号的迟到响应写不回新账号。
    private(set) var revision = UUID()
    private var pendingQRCodes: [String: (expiresAt: Date, revision: UUID)] = [:]
    /// 当前账号的「我喜欢」歌单 id，从账号曲库里学到后缓存。
    private(set) var favoritesID: String?

    var userID: String { credentials["userid"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    init(configuration: URLSessionConfiguration = .ephemeral, persistsSession: Bool = false,
         deviceID: String? = nil, now: @escaping () -> Date = Date.init) {
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
        self.persistsSession = persistsSession
        self.now = now
        if let deviceID {
            self.deviceID = deviceID
        } else if let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.deviceKey)?["id"] as? String,
                  Self.validDeviceID(saved) {
            self.deviceID = saved
        } else {
            let generated = Self.makeDeviceID()
            if persistsSession { ProviderCredentialDefaults.shared.set(["id": generated], forKey: Self.deviceKey) }
            self.deviceID = generated
        }
        if persistsSession,
           let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            credentials = saved
        }
    }

    // MARK: 会话

    nonisolated static func validDeviceID(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    nonisolated static func makeDeviceID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    nonisolated static func validUserID(_ value: String) -> Bool {
        (1...20).contains(value.count) && value.allSatisfy(\.isASCII)
            && value.allSatisfy(\.isNumber) && value.first != "0"
    }

    nonisolated static func validSession(_ value: [String: String]) -> Bool {
        guard let token = value["token"], validUserID(value["userid"] ?? "") else { return false }
        return !token.isEmpty && token.utf8.count <= 4096
            && !token.contains { $0.isWhitespace || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else { throw BodianError.authRequired }
        if persistsSession, !ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        if credentials["userid"] != value["userid"] || credentials["token"] != value["token"] {
            revision = UUID()
            favoritesID = nil
        }
        credentials = value
    }

    func logout() throws {
        if persistsSession {
            ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
            if let error = ProviderCredentialDefaults.shared.lastError {
                throw MusicProviderError.storage(error)
            }
        }
        credentials = [:]
        pendingQRCodes = [:]
        favoritesID = nil
        revision = UUID()
    }

    /// 服务端拒掉的会话就丢掉——除非账号在此期间已经换过。
    private func expire(_ rejected: [String: String]?) {
        guard persistsSession, let rejected, rejected == credentials else { return }
        try? logout()
    }

    // MARK: 签名与请求

    /// 桌面端签名的算法：取 query 里全部 ASCII 字母数字排好序，前面拼盐；
    /// 有 JSON body 时再拼 `md5(body + 盐)`；最后对“种子 + 路径”取 md5。
    /// 签名向量见上游 bodian-music-api 0.1.2 的 signQuery（测试里有三组期望值）。
    nonisolated static func sign(path: String, query: String, body: String = "") -> String {
        var seed = signingSalt + String(query.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.sorted())
        if !body.isEmpty { seed += md5(body + signingSalt) }
        return md5(seed + path)
    }

    /// 由协调人提供的 Data.md5Hex()（小写十六进制 MD5）实现；这里不自造 md5。
    nonisolated static func md5(_ text: String) -> String {
        Data(text.utf8).md5Hex()
    }

    /// `URLSearchParams` 式编码，签名就是对它算的：空格变 `+`，
    /// 字母数字与 `*-._` 不动，其余字符百分号编码。
    nonisolated static func formEncode(_ items: [(String, String)]) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "*-._")
        func encode(_ value: String) -> String {
            value.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
                .joined(separator: "+")
        }
        return items.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    nonisolated static func headers(deviceID: String) -> [String: String] {
        ["User-Agent": "Dart/3.3 (dart:io)", "plat": "win", "channel": "W1", "ver": "1.1.7",
         "svrver": "13", "api-ver": "application/json", "brand": "Windows", "net": "wifi",
         "devid": deviceID, "qimei36": deviceID, "Content-Type": "application/json"]
    }

    /// 组装一次请求。播放接口是带签名的 GET，桌面端还会把参数再放进 JSON
    /// body；URLSession 发不出带 body 的 GET，query 里已有全部参数，GET
    /// 就只对 query 签名，不带 body。
    func request(_ path: String, params: [(String, String)] = [], body: [String: Any]? = nil,
                 method: String = "GET", signed: Bool = false, anonymous: Bool = false,
                 lyric: Bool = false, account: [String: String]? = nil, platform: String? = nil) throws -> URLRequest {
        guard path.hasPrefix("/"), !path.contains("..") else { throw BodianError.invalidResponse }
        let account = anonymous ? nil : (account ?? (isLoggedIn ? credentials : nil))
        var query = params + [("uid", account?["userid"] ?? "-1"), ("token", account?["token"] ?? "")]
        var bodyText = ""
        if let body, method != "GET" {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            bodyText = String(decoding: data, as: UTF8.self)
        }
        if signed {
            query.append(("timestamp", String(Int64(now().timeIntervalSince1970 * 1000))))
            query.append(("sign", Self.sign(path: path, query: Self.formEncode(query), body: bodyText)))
        }
        guard let url = URL(string: (lyric ? Self.lyricOrigin : Self.apiOrigin) + path + "?" + Self.formEncode(query)) else {
            throw BodianError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in Self.headers(deviceID: deviceID) { request.setValue(value, forHTTPHeaderField: key) }
        if let platform { request.setValue(platform, forHTTPHeaderField: "plat") }
        if let account {
            request.setValue(account["userid"], forHTTPHeaderField: "uid")
            request.setValue(account["token"], forHTTPHeaderField: "token")
        }
        if !bodyText.isEmpty { request.httpBody = Data(bodyText.utf8) }
        return request
    }

    @discardableResult
    func call(_ path: String, params: [(String, String)] = [], body: [String: Any]? = nil, method: String = "GET",
              signed: Bool = false, anonymous: Bool = false, lyric: Bool = false,
              account: [String: String]? = nil, platform: String? = nil) async throws -> [String: Any] {
        let used = anonymous ? nil : (account ?? (isLoggedIn ? credentials : nil))
        let request = try request(path, params: params, body: body, method: method, signed: signed,
                                  anonymous: anonymous, lyric: lyric, account: used, platform: platform)
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw BodianError.invalidResponse }
        if http.statusCode == 401 {
            if account == nil { expire(used) }
            throw BodianError.authRequired
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderRequestError.httpStatus(http.statusCode, "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BodianError.invalidResponse
        }
        do {
            try Self.check(json)
        } catch BodianError.authRequired {
            if account == nil { expire(used) }
            throw BodianError.authRequired
        }
        return json
    }

    /// 服务端会静默丢掉闲置的 keep-alive 连接，第一次请求只在超时时才
    /// 失败。换一条新连接重试一次；写操作都以目标状态命名（收藏 op、
    /// 加歌 / 删歌），重复发是安全的。
    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var attempt = request
        attempt.timeoutInterval = 8
        do {
            return try await session.data(for: attempt)
        } catch let error as URLError where Self.retriesOnFreshConnection(error.code) {
            try Task.checkCancellation()
            attempt.timeoutInterval = 15
            return try await session.data(for: attempt)
        }
    }

    nonisolated static func retriesOnFreshConnection(_ code: URLError.Code) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed].contains(code)
    }

    nonisolated static func check(_ json: [String: Any]) throws {
        let code = int(json["code"]) ?? -1
        guard code != 200 else { return }
        switch code {
        case 407:
            let message = (json["msg"] as? String ?? json["message"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw BodianError.regionRestricted(message.isEmpty ? "由于版权保护，该资源仅限中国大陆地区使用" : message)
        case 11012: throw BodianError.authRequired
        case 20018: throw BodianError.notPlayable
        default: throw BodianError.business(code)
        }
    }

    /// `/api/` 下的接口只取 `data` 一层。
    func data(_ path: String, _ params: [(String, String)] = [], account: [String: String]? = nil,
              signed: Bool = false, platform: String? = nil) async throws -> [String: Any] {
        try await call("/api/\(path)", params: params, signed: signed, account: account, platform: platform)["data"] as? [String: Any] ?? [:]
    }

    /// 分页参数：pn 从 firstPage 起数，rn 每页条数（1...100）。
    nonisolated static func page(limit: Int, offset: Int, firstPage: Int) -> [(String, String)] {
        let size = min(max(limit, 1), 100)
        return [("pn", String(offset / size + firstPage)), ("rn", String(size))]
    }

    /// 按服务端报的 total 一页页取完：服务端会漏掉不可用的歌，所以按
    /// 请求的页边界走、按 total 停，不按每页实际行数停。
    func allPages(_ path: String, extra: [(String, String)] = [], field: String, firstPage: Int,
                  maxItems: Int = 2000) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var page = firstPage
        while rows.count < maxItems {
            let data = try await data(path, extra + [("pn", String(page)), ("rn", "100")])
            let batch = data["resultList"] as? [[String: Any]] ?? data[field] as? [[String: Any]] ?? []
            rows += batch
            let total = Self.int(data["total"])
            let fetched = (page - firstPage + 1) * 100
            guard !batch.isEmpty, total.map({ fetched < $0 }) ?? (batch.count == 100) else { break }
            page += 1
        }
        return rows
    }

    // MARK: 扫码登录

    struct QRCode { let key: String; let scanURL: URL }
    enum QRStatus: Equatable { case waiting, scanned, expired, confirmed([String: String]) }

    func qrCode() async throws -> QRCode {
        pendingQRCodes = pendingQRCodes.filter { $0.value.expiresAt > now() }
        let json = try await call("/api/ucenter/login/qrCode", signed: true, anonymous: true)
        guard let key = (json["data"] as? [String: Any])?["qrCode"] as? String, !key.isEmpty,
              var components = URLComponents(string: "https://bodian-oia.kuwo.cn/bodian/download.html") else {
            throw BodianError.invalidResponse
        }
        components.queryItems = [.init(name: "pageName", value: "login_pc"), .init(name: "pt", value: "3"), .init(name: "id", value: key)]
        guard let url = components.url else { throw BodianError.invalidResponse }
        pendingQRCodes[key] = (now().addingTimeInterval(Self.qrLifetime), revision)
        return QRCode(key: key, scanURL: url)
    }

    func isQRCodeExpired(_ key: String) -> Bool {
        guard let pending = pendingQRCodes[key] else { return true }
        return pending.expiresAt <= now()
    }

    func cancelLogin(_ key: String? = nil) {
        if let key { pendingQRCodes[key] = nil } else { pendingQRCodes = [:] }
    }

    /// 确认后的凭证只返回、不直接采用：调用方决定它是替换当前账号
    /// 还是加入已保存的账号列表。
    func pollQRCode(_ key: String) async throws -> QRStatus {
        guard let pending = pendingQRCodes[key], pending.expiresAt > now() else {
            pendingQRCodes[key] = nil
            return .expired
        }
        let json = try await call("/api/ucenter/login/qrCodeStatus", params: [("qrCode", key)], signed: true, anonymous: true)
        guard pendingQRCodes[key]?.revision == pending.revision else { return .expired }
        switch Self.int((json["data"] as? [String: Any])?["status"]) {
        case 1: return .waiting
        case 2:
            pendingQRCodes[key] = nil
            return .expired
        case 3: break
        default: throw BodianError.invalidResponse
        }
        let login: [String: Any]
        do {
            login = try await call("/api/ucenter/users/login", body: ["authType": 10, "qrCode": key],
                                   method: "POST", signed: true, anonymous: true)["data"] as? [String: Any] ?? [:]
        } catch BodianError.business(11027) {
            return .scanned
        }
        guard pendingQRCodes[key]?.revision == pending.revision else { return .expired }
        let credentials = try Self.loginCredentials(login)
        pendingQRCodes = [:]
        return .confirmed(credentials)
    }

    /// 身份互相矛盾的登录一律拒掉，凭证进门之前先验。
    nonisolated static func loginCredentials(_ login: [String: Any]) throws -> [String: String] {
        let user = login["userInfo"] as? [String: Any] ?? login["user"] as? [String: Any] ?? [:]
        let ids = [login["id"], login["uid"], user["id"], user["uid"]].compactMap { $0 }.compactMap(idString)
        guard let uid = ids.first, validUserID(uid), ids.allSatisfy({ $0 == uid }),
              let token = login["token"] as? String, !token.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw BodianError.invalidResponse
        }
        var credentials = ["userid": uid, "token": token]
        let nickname = string(user["nickname"])
        if !nickname.isEmpty { credentials["nickname"] = nickname }
        let avatar = coverURL(user["headImg"] ?? user["avatarUrl"])?.absoluteString ?? ""
        if !avatar.isEmpty { credentials["avatar"] = avatar }
        guard validSession(credentials) else { throw BodianError.invalidResponse }
        return credentials
    }

    /// 当前账号的「我喜欢」歌单；一次带鉴权的读，顺带证明会话还有效。
    func favoritesPlaylist(account: [String: String]? = nil) async throws -> ProviderPlaylist? {
        let owner = account ?? credentials
        guard Self.validSession(owner) else { throw BodianError.authRequired }
        let uid = owner["userid"] ?? ""
        let data = try await data("service/playlist/fond", [("userId", uid), ("fromUid", uid)], account: account)
        guard data["id"] != nil else { return nil }
        var item = Self.playlist(data, source: 5, ownerID: uid)
        item?.isOwned = true
        if account == nil, owner == credentials { favoritesID = item?.bodian?.playlistID }
        return item
    }

    func validity(credentials: [String: String]) async throws -> MusicAccountValidity {
        guard Self.validSession(credentials) else { return .invalid }
        do {
            _ = try await favoritesPlaylist(account: credentials)
            return .valid
        } catch BodianError.authRequired {
            return .invalid
        }
    }

    // MARK: 歌单与曲库

    func requireAccount() throws -> String {
        guard isLoggedIn else { throw BodianError.authRequired }
        return userID
    }

    func playlistDetail(_ reference: BodianPlaylistReference) async throws -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        let id = reference.playlistID
        async let info = data("service/playlist/info/\(id)", [("source", String(reference.source))])
        async let rows = allPages("service/playlist/\(id)/musicList", extra: [("source", String(reference.source))],
                                  field: "list", firstPage: 1)
        let (metadata, tracks) = try await (try? info, rows)
        return (metadata.flatMap { Self.playlist($0, source: reference.source) }, tracks.compactMap(Self.song))
    }

    func recommendedPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        let data = try await data("service/finds/playlist")
        let groups = data["lists"] as? [[String: Any]] ?? []
        let rows = groups.flatMap { $0["playLists"] as? [[String: Any]] ?? [] }
        var seen = Set<String>()
        return rows.compactMap { Self.playlist($0) }
            .filter { seen.insert($0.bodian?.playlistID ?? "").inserted }
            .prefix(limit).map { $0 }
    }

    /// 首页的“宝藏”歌单（module 2）与“心动”单曲（module 3）走这里取原始数据。
    func homeModule(_ id: Int) async throws -> [String: Any] {
        try await data("service/home/module", [("moduleId", String(id))])
    }

    func homePlaylists() async throws -> [ProviderPlaylist] {
        let rows = try await homeModule(2)["songList"] as? [[String: Any]] ?? []
        return rows.compactMap { Self.playlist($0) }
    }

    func homeSongs() async throws -> [ProviderSong] {
        (try await homeModule(3)["musicList"] as? [[String: Any]] ?? []).compactMap(Self.song)
    }

    func personalFM() async throws -> [ProviderSong] {
        (try await data("service/music/recommendList")["musicList"] as? [[String: Any]] ?? []).compactMap(Self.song)
    }

    func userPlaylists() async throws -> [ProviderPlaylist] {
        let uid = try requireAccount()
        let user = [("userId", uid), ("fromUid", uid)]
        async let owned = data("service/playlist/userCreate", user)
        async let liked = favoritesPlaylist()
        async let collected = allPages("service/collect/4/list", extra: user, field: "playLists", firstPage: 1, maxItems: 1000)
        let (own, favorite, rows) = try await (owned, liked, collected)
        var lists: [ProviderPlaylist] = []
        if let favorite { lists.append(favorite) }
        lists += (own["playLists"] as? [[String: Any]] ?? []).compactMap {
            var item = Self.playlist($0, source: 5, ownerID: uid)
            item?.isOwned = true
            return item
        }
        let ownIDs = Set(lists.compactMap { $0.bodian?.playlistID })
        lists += rows.filter { Self.int($0["sourceType"]) != 6 }.compactMap { row -> ProviderPlaylist? in
            guard var item = Self.playlist(row), !ownIDs.contains(item.bodian?.playlistID ?? "") else { return nil }
            item.isSubscribed = true
            return item
        }
        return lists
    }

    func collectedAlbums() async throws -> [ProviderAlbum] {
        let uid = try requireAccount()
        let rows = try await allPages("service/collect/4/list", extra: [("userId", uid), ("fromUid", uid)],
                                      field: "playLists", firstPage: 1, maxItems: 1000)
        return rows.filter { Self.int($0["sourceType"]) == 6 }.compactMap(Self.album)
    }

    /// 往歌单里加歌 / 删歌（setLiked 的底层；只对当前账号自己的歌单用）。
    private func updatePlaylist(_ playlistID: String, musicIDs: [String], remove: Bool) async throws {
        let account = credentials
        guard Self.validSession(account) else { throw BodianError.authRequired }
        let tracks = Array(Set(musicIDs.compactMap { Int64($0) })).sorted()
        guard let list = Int64(playlistID), !tracks.isEmpty, tracks.count <= 100 else {
            throw BodianError.invalidResponse
        }
        try await call("/api/service/playlist/music\(remove ? "/delete" : "")",
                       body: ["playListId": list, "musicIdList": tracks], method: "POST", signed: true, account: account)
    }

    func setLiked(musicID: String, liked: Bool) async throws {
        // favoritesPlaylist() 会话失效时直接抛 authRequired；只有响应里
        // 缺 id（或解析不出歌单）才到这里，报响应异常，不再报“未找到”。
        guard let favorites = try await favoritesPlaylist(), let id = favorites.bodian?.playlistID else {
            throw BodianError.invalidResponse
        }
        try await updatePlaylist(id, musicIDs: [musicID], remove: !liked)
    }

    // MARK: 搜索

    /// 搜索歌曲：`search/music/list`，匿名可用（未登录时 uid -1、无 token 也能查）。
    func searchSongs(keyword: String, limit: Int, offset: Int) async throws -> (songs: [ProviderSong], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let data = try await data("search/music/list", [("keyword", keyword), ("correct", "1")]
            + Self.page(limit: limit, offset: offset, firstPage: 0))
        let rows = data["resultList"] as? [[String: Any]] ?? []
        let skip = offset % min(max(limit, 1), 100)
        return (rows.dropFirst(skip).compactMap(Self.song), Self.int(data["total"]))
    }

    // MARK: 播放

    struct PlaybackResource {
        let url: String
        let format: String
        let bitrate: Int
        let quality: AudioQuality
        let durationMS: Int
    }

    /// HAo 的 AudioQuality（SettingsManager.swift）到服务端参数的映射：
    /// 标准 / 较高 → 128k mp3；极高 → 320k mp3；无损 / Hi-Res / 未指定 → flac。
    nonisolated static func format(for quality: AudioQuality?) -> (format: String, br: String, quality: AudioQuality) {
        switch quality {
        case .standard?, .higher?: return ("mp3", "128kmp3", .standard)
        case .exhigh?: return ("mp3", "320kmp3", .exhigh)
        default: return ("flac", "2000kflac", .lossless)
        }
    }

    func playback(_ reference: BodianTrackReference, quality: AudioQuality?) async throws -> PlaybackResource {
        let id = reference.musicID
        let freeSign = String((reference.freeSign ?? "").prefix(4096))
        let right = try await call("/api/play/music/v2/checkRight", params: [("musicId", id), ("freeSign", freeSign)],
                                   signed: true)["data"] as? [String: Any]
        // right 为 nil 是响应缺 data（格式异常），不是服务端明确拒绝：
        // 只有 status 明确为 7 时才报无播放权限。
        guard let right else { throw BodianError.invalidResponse }
        switch Self.int(right["status"]) {
        case 3?: throw BodianError.previewOnly
        case 7?: throw isLoggedIn ? BodianError.notPlayable : BodianError.authRequired
        case nil: throw BodianError.invalidResponse
        default: break
        }
        let requested = Self.format(for: quality)
        let audio = try await call("/api/play/music/v2/audioUrl", params: [("devId", deviceID), ("musicId", id),
            ("format", requested.format), ("br", requested.br), ("freeSign", freeSign)], signed: true)["data"] as? [String: Any] ?? [:]
        let address = Self.string(audio["audioHttpsUrl"]).isEmpty ? Self.string(audio["audioUrl"]) : Self.string(audio["audioHttpsUrl"])
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme ?? ""), url.user == nil else {
            throw BodianError.invalidResponse
        }
        let format = Self.string(audio["format"]).lowercased()
        let bitrate = Self.int(audio["bitrate"]) ?? 0
        // 服务端会静默降档：报它实际给的，不报请求的。
        let served: AudioQuality = format == "flac" ? .lossless : bitrate >= 320 ? .exhigh : .standard
        return PlaybackResource(url: address, format: format, bitrate: bitrate * 1000, quality: served,
                                durationMS: (Self.int(audio["duration"]) ?? 0) * 1000)
    }

    // MARK: 歌词

    func lyric(musicID: String) async throws -> LyricResponse {
        guard Self.idString(musicID) != nil else { throw MusicProviderError.missingTrack }
        let query = "type=lyric&req=2&lrcx=1&rid=\(musicID)&songname=&artist=&corp=kuwo&fromchannel=bodian"
        let json = try await call("/mobi.s", params: [("f", "bodian"), ("q", Data(query.utf8).base64EncodedString())],
                                  anonymous: true, lyric: true)
        guard let content = (json["data"] as? [String: Any])?["content"] as? String else {
            throw BodianError.invalidResponse
        }
        let text = Data(base64Encoded: content).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return Self.lyricResponse(text)
    }

    /// 每个词的 `<偏移,时长>` 对用 `[kuwo:NN]` 八进制标签里的两个因子
    /// 混淆过：起点 = |a+b|/(2·s)，时长 = |a−b|/(2·d)。
    nonisolated static func decodeWordTiming(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        let startFactor = factors / 10, durationFactor = factors % 10
        guard startFactor != 0, durationFactor != 0 else { return nil }
        return (abs((a + b) / (2 * startFactor)), abs((a - b) / (2 * durationFactor)))
    }

    nonisolated static func lyricResponse(_ content: String) -> LyricResponse {
        let factors = content.firstMatch(of: #/\[kuwo:([0-7]+)\]/#).flatMap { Int($0.output.1, radix: 8) } ?? 11
        var lrc: [String] = [], translation: [String] = [], yrc: [String] = []
        var seenTimes = Set<Int>()
        var wordTiming = true
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let head = line.firstMatch(of: #/^\[(\d+):(\d+(?:\.\d+)?)\]/#),
                  let minutes = Int(head.output.1), let seconds = Double(head.output.2) else { continue }
            let start = minutes * 60_000 + Int((seconds * 1000).rounded())
            let body = String(line[head.range.upperBound...])
            let words = body.matches(of: #/<(-?\d+),(-?\d+)>([^<]*)/#)
            let plain = words.isEmpty ? body : words.map { String($0.output.3) }.joined()
            let stamp = String(line[head.range])
            // 同一时间戳再出现一次，就是这行的译文。
            if !seenTimes.insert(start).inserted {
                if !plain.trimmingCharacters(in: .whitespaces).isEmpty { translation.append(stamp + plain) }
                continue
            }
            lrc.append(stamp + plain)
            guard wordTiming, !words.isEmpty else {
                if words.isEmpty && !plain.isEmpty { wordTiming = false }
                continue
            }
            var timed: [String] = []
            var end = start
            for word in words {
                guard let a = Int(word.output.1), let b = Int(word.output.2),
                      let timing = decodeWordTiming(a, b, factors: factors) else {
                    wordTiming = false
                    break
                }
                timed.append("(\(start + timing.start),\(timing.duration),0)\(word.output.3)")
                end = max(end, start + timing.start + timing.duration)
            }
            if wordTiming, !timed.isEmpty { yrc.append("[\(start),\(end - start)]\(timed.joined())") }
        }
        let text = lrc.joined(separator: "\n")
        let empty = LyricsParser.parseLRC(text).allSatisfy { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        return LyricResponse(lrc: .init(lyric: text),
                             tlyric: translation.isEmpty ? nil : .init(lyric: translation.joined(separator: "\n")),
                             romalrc: nil,
                             yrc: wordTiming && !yrc.isEmpty ? .init(lyric: yrc.joined(separator: "\n")) : nil,
                             ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil, nolyric: empty, uncollected: nil)
    }

    // MARK: 字段归一化

    nonisolated static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    nonisolated static func string(_ value: Any?) -> String {
        switch value {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    /// 1 到 20 位、不以 0 开头的正整数 id。
    nonisolated static func idString(_ value: Any?) -> String? {
        let text: String
        if let number = value as? NSNumber {
            guard CFNumberIsFloatType(number) == false else { return nil }
            text = number.stringValue
        } else {
            text = string(value)
        }
        return validUserID(text) ? text : nil
    }

    /// 单层 `*.kuwo.cn` 图片走 HTTPS；嵌套 CDN 域名不在证书覆盖内，原样保留。
    nonisolated static func coverURL(_ value: Any?) -> URL? {
        var text = string(value)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://"), text.firstMatch(of: #/^http://[\w-]+\.kuwo\.cn//#) != nil {
            text = "https://" + text.dropFirst("http://".count)
        }
        return URL(string: text)
    }

    nonisolated static func artists(_ item: [String: Any]) -> [ProviderArtist] {
        let rows = item["artists"] as? [[String: Any]] ?? [["id": item["artistId"] as Any, "name": item["artist"] as Any]]
        return rows.compactMap { row in
            let name = string(row["name"])
            guard !name.isEmpty else { return nil }
            return ProviderArtist(id: idString(row["id"]) ?? "", name: name, coverURL: coverURL(row["pic"]), source: .bodian)
        }
    }

    nonisolated static func song(_ item: [String: Any]) -> ProviderSong? {
        guard let id = idString(item["id"]), let number = Int(id) else { return nil }
        let title = string(item["songName"]).isEmpty ? string(item["name"]) : string(item["songName"])
        let credits = artists(item)
        let freeSign = string(item["freeSign"]).isEmpty ? string(item["fsig"]) : string(item["freeSign"])
        let reference = BodianTrackReference(musicID: id, freeSign: freeSign.isEmpty ? nil : freeSign,
                                             albumID: idString(item["albumId"]), artists: credits.isEmpty ? nil : credits)
        let fee = (item["payInfo"] as? [String: Any]).map { int($0["paytype"]) ?? 0 } ?? 0
        return ProviderSong(id: number, name: title,
                            artists: credits.isEmpty ? string(item["artist"]) : credits.map(\.name).joined(separator: " / "),
                            album: string(item["album"]), coverURL: coverURL(item["albumPic"]),
                            duration: TimeInterval(max(0, int(item["duration"]) ?? 0)), source: .bodian,
                            bodian: reference, fee: fee)
    }

    nonisolated static func playlist(_ item: [String: Any], source: Int? = nil, ownerID: String? = nil) -> ProviderPlaylist? {
        guard let id = idString(item["id"]) else { return nil }
        let resolved = source ?? int(item["sourceType"]) ?? 4
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: string(item["name"]), coverURL: coverURL(item["pic"]),
                                        trackCount: int(item["musicCount"]) ?? int(item["musicCnt"]) ?? 0, source: .bodian)
        playlist.bodian = BodianPlaylistReference(playlistID: id, source: resolved)
        playlist.ownerID = ownerID ?? idString(item["creatorId"])
        return playlist
    }

    nonisolated static func album(_ item: [String: Any]) -> ProviderAlbum? {
        guard let id = idString(item["albumId"]) ?? idString(item["id"]) else { return nil }
        let credits = artists(item)
        let date = string(item["showtime"])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        return ProviderAlbum(id: id, name: string(item["name"]),
                             artistName: credits.isEmpty ? string(item["artist"]) : credits.map(\.name).joined(separator: " / "),
                             coverURL: coverURL(item["pic"]), source: .bodian,
                             trackCount: int(item["musicCount"]),
                             releaseDateMS: formatter.date(from: date).map { Int($0.timeIntervalSince1970 * 1000) })
    }

    nonisolated static func artist(_ item: [String: Any]) -> ProviderArtist? {
        guard let id = idString(item["id"]) else { return nil }
        return ProviderArtist(id: id, name: string(item["name"]), coverURL: coverURL(item["pic"]), source: .bodian)
    }

    // MARK: - 专辑 / 歌手详情

    func albumDetail(_ id: String) async throws -> (album: ProviderAlbum?, artist: ProviderArtist?, description: String, songs: [ProviderSong]) {
        async let info = data("service/album/\(id)")
        async let rows = allPages("service/album/music/\(id)", field: "resultList", firstPage: 0)
        let (metadata, tracks) = try await (try? info, rows)
        let album = (metadata?["albumInfo"] as? [String: Any]) ?? metadata
        let artist = album.flatMap { item -> ProviderArtist? in
            let id = Self.idString(item["artistId"]) ?? ""
            let name = Self.string(item["artist"])
            return id.isEmpty || name.isEmpty ? nil : ProviderArtist(id: id, name: name, coverURL: Self.coverURL(item["artistPic"]), source: .bodian)
        }
        return (album.flatMap(Self.album), artist, Self.string(album?["info"]), tracks.compactMap(Self.song))
    }

    func artistDetail(_ id: String) async throws -> (artist: ProviderArtist?, description: String, songs: [ProviderSong]) {
        async let info = data("service/artist/\(id)")
        async let page = data("service/artist/music/\(id)", Self.page(limit: 100, offset: 0, firstPage: 0))
        let (metadata, songs) = try await (try? info, page)
        let artist = (metadata?["artistInfo"] as? [String: Any]).flatMap(Self.artist)
        let rows = songs["resultList"] as? [[String: Any]] ?? []
        return (artist, Self.string((metadata?["artistInfo"] as? [String: Any])?["desc"]), rows.compactMap(Self.song))
    }

    func artistSongs(_ id: String, limit: Int, offset: Int) async throws -> (songs: [ProviderSong], hasMore: Bool) {
        let data = try await data("service/artist/music/\(id)", Self.page(limit: limit, offset: offset, firstPage: 0))
        let rows = data["resultList"] as? [[String: Any]] ?? []
        let total = Self.int(data["total"])
        let end = (offset / min(max(limit, 1), 100) + 1) * min(max(limit, 1), 100)
        return (rows.compactMap(Self.song), !rows.isEmpty && (total.map { end < $0 } ?? (rows.count == limit)))
    }

    func artistAlbums(_ id: String, limit: Int, offset: Int) async throws -> (albums: [ProviderAlbum], hasMore: Bool) {
        let data = try await data("service/artist/album/\(id)", Self.page(limit: limit, offset: offset, firstPage: 0))
        let rows = data["resultList"] as? [[String: Any]] ?? []
        let total = Self.int(data["total"])
        let end = (offset / min(max(limit, 1), 100) + 1) * min(max(limit, 1), 100)
        return (rows.compactMap(Self.album), !rows.isEmpty && (total.map { end < $0 } ?? (rows.count == limit)))
    }

    // MARK: - 歌单写操作

    /// Only lists the current account owns (its own lists and 「我喜欢」) accept edits.
    /// Uses the pre-existing private `updatePlaylist` (also backing `setLiked`).
    func editPlaylist(_ playlistID: String, musicIDs: [String], adding: Bool) async throws {
        let uid = try requireAccount()
        let own = try await data("service/playlist/userCreate", [("userId", uid), ("fromUid", uid)])
        let owned = (own["playLists"] as? [[String: Any]] ?? []).contains { Self.idString($0["id"]) == playlistID }
        if !owned, try await favoritesPlaylist()?.bodian?.playlistID != playlistID { throw MusicProviderError.unsupported }
        try await updatePlaylist(playlistID, musicIDs: musicIDs, remove: !adding)
    }
}
