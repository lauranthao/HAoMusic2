// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗音乐 API：扫码登录、推荐/榜单/歌单、播放地址与歌词。
/// 本文件只留类型声明、存储属性与嵌套类型；各职责在同目录的扩展文件里
/// （review P1.3，2026-12-05）：Login / Discovery / Search / Playlists /
/// Playback / Requests / Parsing / Crypto / Library。
final class KugouMusicAPI {
    static let shared = KugouMusicAPI()

    let gateway = "https://gateway.kugou.com"
    let loginBase = "https://login-user.kugou.com"
    let userService = "https://userservice.kugou.com"
    var registeredPlaylistDFID: String?

    // MARK: - 公开客户端标识（酷狗公开的 appid / 版本号，非密钥）

    /// 上游标准版客户端（KuGouMusicApi 的请求 profile）。
    let upstreamAppID = "1005"
    let upstreamClientVersion = "20489"
    /// 上游签名盐，需父 agent 定夺是否保留
    let upstreamSignSalt = "OIlwieks28dk2k092lksi2UIkp"
    /// 登录态客户端（3116 概念版，token 由它签发）。
    let appid = "3116"
    let clientver = "11440"
    /// 扫码登录用的 appid。
    let qrAppid = "1001"
    let qrSrcAppid = "2919"
    /// Android 请求签名盐（3116 系请求共用）。
    let androidSignKey = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
    /// Web 签名盐（扫码登录两步用）。
    let webSignKey = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    /// 旧 tracker v2 播放地址的 key 盐。
    let playSalt = "kgcloudv2"
    /// 关注歌手接口（v4/follow_list）的请求信封加密用 RSA 公钥（公开密钥，
    /// 非保密内容；本腿因 followedSingers 需要才引入，需父 agent 定夺是否保留）。
    let rsaPublicKeyBase64 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDECi0Np2UR87scwrvTr72L6oO01rBbbBPriSDFPxr3Z5syug0O24QyQO8bg27+0+4kBzTBTBOZ/WWU0WryL1JSXRTXLgFVxtzIY41Pe7lPOgsfTCn5kZcvKhYKJesKnnJDNr5/abvTGf+rHG3YRwsCHcQ08/q6ifSioBszvb3QiwIDAQAB"
    let androidUA = "Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi"

    let session: URLSession
    let playbackCredentials: [String: String]?
    let playlistCredentials: [String: String]?

    init(configuration: URLSessionConfiguration? = nil, playbackCredentials: [String: String]? = nil, playlistCredentials: [String: String]? = nil) {
        self.playbackCredentials = playbackCredentials
        self.playlistCredentials = playlistCredentials
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 18
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
    }

    // MARK: - 扫码登录

    struct QRLogin: Equatable {
        let key: String
        let url: String
    }

    enum QRState: Equatable {
        case waiting
        case scanned
        case expired
        case success([String: String])
        case error(String)
    }

    /// 生成登录二维码：先拿 qrcode key，再拼出扫码页地址给界面展示。

    struct PlaylistIdentity {
        let userId: String
        let token: String
        let mid: String
        let dfid: String
        var cookieHeader: String { "userid=\(userId); token=\(token); KUGOU_API_MID=\(mid); dfid=\(dfid)" }
    }

    var playlistIdentity: PlaylistIdentity {
        let credentials = playlistCredentials ?? KugouMusicAuth.shared.exportedCredentials
        return PlaylistIdentity(userId: credentials["userid"] ?? "", token: credentials["token"] ?? "",
            mid: credentials["KUGOU_API_MID"] ?? credentials["mid"] ?? "-",
            dfid: registeredPlaylistDFID ?? credentials["dfid"] ?? credentials["DFID"] ?? "-")
    }


    enum PlaylistSort: Int, CaseIterable, Sendable {
        case recommended = 5, hottest = 6, newest = 7, mostCollected = 3, rising = 8

        var title: String {
            switch self {
            case .recommended: return String(localized: "推荐")
            case .hottest: return String(localized: "最热")
            case .newest: return String(localized: "最新")
            case .mostCollected: return String(localized: "热藏")
            case .rising: return String(localized: "飙升")
            }
        }
    }

    /// 网页版按排序列出的歌单。页面固定返回 40 个，翻页参数不生效。


    struct SongURLResult {
        let url: String
        let quality: ProviderAudioQuality?
        var title: String? = nil
    }

    /// 取一首歌可播地址（按当前音质偏好，播不了自动降档）。


    enum SignType { case android, web }
    struct RawResponse { let json: [String: Any]; let rawData: Data }

    /// 3116 系网关请求：默认 Android 签名，扫码两步用 Web 签名。


    struct KugouCommentPage {
        let comments: [ProviderSongComment]
        let total: Int
    }

    /// 酷狗官方移动评论接口。评论读取不依赖会员权限。


    struct HistoryEntry {
        let song: ProviderSong
        let playedAt: Date
    }
    struct ListeningEntry {
        let song: ProviderSong
        let count: Int
    }
    struct CloudLibrary {
        let songs: [ProviderSong]
        let usedBytes: Int64?
        let maxBytes: Int64?
    }

    /// 把一首听过的歌写进酷狗服务端最近播放：一次只写一首，播放开始时
    /// 由 KugouPlaybackReporter 在 0.25 秒可听阈值后调用；不确定的写入不重试。


}

