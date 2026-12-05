// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 音乐搜索类型（musicu search_type：0 单曲 / 1 歌手 / 2 专辑 / 3 歌单 / 4 MV / 7 歌词 / 8 用户）
enum QQSearchType: Int {
    case song = 0
    case artist = 1
    case album = 2
}

/// QQ 音乐接口（搜索 / 播放地址 / 歌词 / 热搜）
/// 本文件只留类型声明、存储属性与嵌套类型；各职责在同目录的扩展文件里
/// （review P1.3，2026-12-05）：Requests / Search / Playback / Discovery /
/// Collections / LibraryWrites。
/// 参考 wp_MusicApi（https://github.com/GitHub-ZC/wp_MusicApi）逆向结论：
/// - 歌曲搜索改用 client_search_cp（t=0），该接口对家庭/移动/数据中心网络均可用；
///   歌手/专辑搜索使用 musicu.fcg POST JSON（search_type 1/2），专辑空结果时自动用 client_search_cp t=8 兜底。
/// - vkey 播放地址经 musicu.fcg 获取，VIP 歌曲返回空；部分数据中心 IP 会被风控返回空，家庭网络正常。
final class QQMusicAPI {
    static let shared = QQMusicAPI()
    static let log = Logger(subsystem: "sb.moe.kumone", category: "qq-playback")
    /// QQ「我的喜欢」不是“创建歌单”列表中的普通歌单，使用稳定占位 ID 进入专用加载流程。
    static let qqLikedPlaylistID = -201
    static let qqLikedCoverURL = URL(string: "https://y.gtimg.cn/mediastyle/global/img/cover_like.png")

    let base = "https://u.y.qq.com/cgi-bin/musicu.fcg"
    let searchBase = "https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp"
    let session: URLSession
    let authentication: QQMusicAuth?
    let collections: QQMusicCollectionTransport
    let vkeyCache = QQMusicPlaybackCache<VkeyAnswer>()
    let detailCache = QQMusicPlaybackCache<QQSongPlaybackDetail?>()
    let loginValidity = QQLoginValidityMemory()
    let streamHost = QQStreamHostMemory()
    let slowHosts = QQSlowHostMemory()
    var currentAuth: QQMusicAuth { authentication ?? .shared }

    init(configuration: URLSessionConfiguration? = nil, authentication: QQMusicAuth? = nil) {
        self.authentication = authentication
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
        collections = QQMusicCollectionTransport(configuration: config, persistDevice: configuration == nil)
    }


    struct CatalogSearchPage {
        var songs: [ProviderSong] = []
        var artists: [ProviderArtist] = []
        var albums: [ProviderAlbum] = []
        var playlists: [ProviderPlaylist] = []
        var total: Int?
    }


    struct VkeyResource: Sendable, Equatable {
        let url: String
        let title: String?
        let verified: Bool
        /// RS01/F000 由探测拿到的文件头判断实际音质；拿不到时为 nil。
        let verifiedQuality: AudioQuality?
    }

    /// 一档音质的 vkey 答复：拿到了可播地址，或没拿到时 QQ 拒绝的理由。
    struct VkeyAnswer: Sendable, Equatable {
        var resource: VkeyResource?
        var refusal: QQPlaybackError?
        /// 带了登录凭证，但 QQ 没有按这个账号处理请求。
        var loginIgnored = false
    }

    /// 已验证地址缓存 10 分钟；vkey 明确不给地址的档位缓存 1 分钟，让播放与音质菜单共用结果。
    static let verifiedVkeyLifetime: TimeInterval = 10 * 60
    static let emptyVkeyLifetime: TimeInterval = 60

    /// 指定音质获取播放地址（br: M800=320kbps 高质量 / M500=128kbps 低质量），下载用

    struct SongURLResult {
        let url: String
        let br: String
        let attemptedBRs: [String]
        var title: String? = nil
        var verifiedQuality: AudioQuality? = nil

        var quality: AudioQuality? {
            if let verifiedQuality { return verifiedQuality }
            switch br {
            case "M500", "C400": return .standard
            case "M800": return .exhigh
            case "F000": return .lossless
            default: return nil
            }
        }
    }

    /// 通过 vkey 获取 QQ 音乐播放地址（对齐 wp_MusicApi：GET + data JSON + filename + CDN 分发）。
    /// 优先请求当前官方音质；会员歌曲在目标档位不可用时，继续尝试兼容档位。


    struct ProbeCandidate: Sendable {
        let base: String?
        let address: String
        let url: URL
        let title: String?
        /// 同一个文件在不同节点上的地址共用文件名。
        var file: String { url.lastPathComponent }
    }

    /// 同一文件至少两个节点明确拒绝才算不存在；只有一个节点时，一个拒绝就够。

    struct ProbeOutcome: Sendable {
        let candidate: ProbeCandidate
        let kind: AudioProbe.Kind
        /// Whether this indeterminate outcome failed on a timeout (carried
        /// from AudioProbe.timedOut — the probe itself is not stored).
        let timedOut: Bool
    }

    struct AudioProbe: Sendable {
        enum Kind: Sendable { case playable, forbidden, indeterminate }
        let kind: Kind
        var header = Data()
        var mimeType: String?
        /// Whether this indeterminate probe failed on a timeout, as opposed
        /// to a TLS failure, an unsupported Range or a non-200/206 answer:
        /// only an all-timed-out probe round may hand an unverified address
        /// to the player (see vkeyResult).
        var timedOut = false
    }

    /// 一旦有节点明确拒绝，其余节点只再等这么久：实测某个备用节点会挂满 6 秒超时，
    /// 而真实可用的节点通常几十毫秒就返回 206。
    static let probeGraceAfterRefusal: TimeInterval = 1.0

    /// 并发探测，返回第一个确认可播的候选。有节点拒绝后，剩余节点只等 `probeGraceAfterRefusal`；
    /// 被截断的节点记为慢节点，接下来一段时间不再探测。


    struct QQCommentPage {
        let comments: [ProviderSongComment]
        let total: Int
    }


    struct ToplistEntry {
        let song: ProviderSong
        /// One-based previous position; zero denotes a new entry.
        let previousRank: Int?
        let growthRatio: Double?
    }


    struct CloudEntry {
        let fileID: String
        let fileName: String
        let song: ProviderSong?
    }


    struct QQPlaylistEditMetadata: Equatable {
        var title: String
        let description: String
        let cover: String
        let visibility: Int
        let tags: [Int]
    }


    /// Renews an expired login; throws `.expired` when QQ gave no refresh token (re-scan needed).


}

