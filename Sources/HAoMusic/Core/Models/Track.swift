import Foundation

struct ArtistRef: Codable, Hashable, Identifiable {
    let id: Int
    let name: String

    init(id: Int, name: String) {
        self.id = id
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
    }
}

struct AlbumRef: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picUrl: String?

    init(id: Int, name: String, picUrl: String?) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = try? c.decode(String.self, forKey: .picUrl)
    }
}

/// A unified track model that decodes both the "v3" song shape (`ar`/`al`/`dt`)
/// and the legacy shape (`artists`/`album`/`duration`).
struct Track: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let artists: [ArtistRef]
    let album: AlbumRef
    let durationMS: Int
    let alias: [String]
    let transNames: [String]
    let fee: Int
    let mvID: Int
    let trackNo: Int
    let disc: String?
    let noCopyright: Bool
    /// Cloud-disk song marker (`pc` field present).
    let isCloud: Bool
    /// Some endpoints (cloudsearch, FM) embed the privilege in the track itself.
    let embeddedPrivilege: TrackPrivilege?
    /// QQ 音乐 songmid / media_mid — set for tracks found by QQ search.
    /// A QQ track has no NetEase id: its `id` is a stable negative hash
    /// of the songmid (see `init(qqSong:)`), so it never collides with a
    /// NetEase id or a local import's sequential negative id.
    let qqMid: String?
    let qqMediaMid: String?
    /// 酷狗 / 汽水 / 波点曲目句柄（同 QQ 的 songmid 作用）：播放地址与歌词
    /// 按这些句柄取，`id` 是对应句柄的稳定负数 hash（见 init(kugouSong:) 等）。
    let kugouHash: String?
    let kugouAlbumAudioId: String?
    let qishuiTrackID: String?
    let bodianMusicID: String?
    /// The platform song this track was registered from, if any. Playback
    /// restores the song's platform handles from here after a relaunch.
    let platformSong: ProviderSong?

    var artistNames: String { artists.map(\.name).joined(separator: " / ") }

    /// Whether `id` may be sent to the NetEase endpoint: NetEase tracks
    /// carry no platform song of their own, and QQ tracks carry a mid
    /// instead. Any track with a platform handle from another service —
    /// or a QQ mid — is not a NetEase id and must never reach the NetEase
    /// endpoint (B1): it either fails silently or resolves the wrong song.
    /// Every foreign handle field is checked, not just `qqMid`: a track
    /// decoded from persisted JSON can carry a handle (`kugouHash` /
    /// `qishuiTrackID` / `bodianMusicID`) without its `platformSong`
    /// (the decoder reads the handles independently), and such a track
    /// is foreign even when its `platformSong` is missing.
    /// Local tracks also read `true` here (no platform handle); they never
    /// reach the endpoint in playback (the local-file branch returns
    /// first), and the prefetcher tolerates the failed lookup.
    var isNetEaseResolvable: Bool {
        (platformSong?.source == .netease || platformSong == nil)
            && (qqMid?.isEmpty ?? true)
            && (kugouHash?.isEmpty ?? true)
            && (qishuiTrackID?.isEmpty ?? true)
            && (bodianMusicID?.isEmpty ?? true)
    }
    var duration: TimeInterval { TimeInterval(durationMS) / 1000 }
    var subtitle: String? { transNames.first ?? alias.first }

    /// The platform this track came from, when it is known. NetEase
    /// tracks carry no platform song (they decode straight from the
    /// NetEase API), so a track with no platform song and no foreign
    /// handle is NetEase. A foreign handle without its platform song
    /// (persisted JSON that lost the song object) names no platform
    /// for certain, so it reads nil instead of guessing from the
    /// handle. Local tracks read .netease too — they are never search
    /// results, so never use this property to decide where a local
    /// track came from.
    var provider: MusicProvider? {
        if let song = platformSong { return MusicProvider(rawValue: song.source.rawValue) }
        if qqMid != nil || kugouHash != nil || qishuiTrackID != nil || bodianMusicID != nil { return nil }
        return .netease
    }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case ar, artists
        case al, album
        case dt, duration
        case alia, alias
        case tns, fee, mv, no, cd, noCopyrightRcmd, pc, privilege
        case qqMid, qqMediaMid
        case kugouHash, kugouAlbumAudioId, qishuiTrackID, bodianMusicID
        case platformSong
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        artists = (try? c.decode([ArtistRef].self, forKey: .ar))
            ?? (try? c.decode([ArtistRef].self, forKey: .artists)) ?? []
        album = (try? c.decode(AlbumRef.self, forKey: .al))
            ?? (try? c.decode(AlbumRef.self, forKey: .album))
            ?? AlbumRef(id: 0, name: "", picUrl: nil)
        durationMS = (try? c.decode(Int.self, forKey: .dt))
            ?? (try? c.decode(Int.self, forKey: .duration)) ?? 0
        alias = (try? c.decode([String].self, forKey: .alia))
            ?? (try? c.decode([String].self, forKey: .alias)) ?? []
        transNames = (try? c.decode([String].self, forKey: .tns)) ?? []
        fee = (try? c.decode(Int.self, forKey: .fee)) ?? 0
        mvID = (try? c.decode(Int.self, forKey: .mv)) ?? 0
        trackNo = (try? c.decode(Int.self, forKey: .no)) ?? 0
        disc = try? c.decode(String.self, forKey: .cd)
        noCopyright = c.contains(.noCopyrightRcmd)
            && (try? c.decodeNil(forKey: .noCopyrightRcmd)) == false
        isCloud = c.contains(.pc) && (try? c.decodeNil(forKey: .pc)) == false
        embeddedPrivilege = try? c.decode(TrackPrivilege.self, forKey: .privilege)
        platformSong = try c.decodeIfPresent(ProviderSong.self, forKey: .platformSong)
        qqMid = try? c.decodeIfPresent(String.self, forKey: .qqMid)
        qqMediaMid = try? c.decodeIfPresent(String.self, forKey: .qqMediaMid)
        kugouHash = (try? c.decodeIfPresent(String.self, forKey: .kugouHash)) ?? platformSong?.kugouHash
        kugouAlbumAudioId = (try? c.decodeIfPresent(String.self, forKey: .kugouAlbumAudioId)) ?? platformSong?.kugouAlbumAudioId
        qishuiTrackID = (try? c.decodeIfPresent(String.self, forKey: .qishuiTrackID)) ?? platformSong?.qishui?.trackID
        bodianMusicID = (try? c.decodeIfPresent(String.self, forKey: .bodianMusicID)) ?? platformSong?.bodian?.musicID
    }

    /// A track registered from a platform song (see PlatformMusicAPI.register).
    /// Carries the platform handles so playback and lyrics can resolve it
    /// without the catalog; `id` is the catalog's stable negative id.
    init(id: Int, song: ProviderSong, artists: [ArtistRef], album: AlbumRef) {
        self.id = id
        name = song.name
        platformSong = song
        self.artists = artists
        self.album = album
        durationMS = Int(song.duration * 1000)
        alias = []
        transNames = []
        fee = song.fee == 0 ? 0 : 1
        mvID = 0
        trackNo = 0
        disc = nil
        noCopyright = false
        isCloud = song.kugouCloud != nil
        embeddedPrivilege = nil
        qqMid = song.qqMid
        qqMediaMid = song.qqMediaMid
        kugouHash = song.kugouHash
        kugouAlbumAudioId = song.kugouAlbumAudioId
        qishuiTrackID = song.qishui?.trackID
        bodianMusicID = song.bodian?.musicID
    }

    /// A track found by QQ search. QQ's numeric songid would collide with
    /// NetEase ids, and a random id would break queue persistence across
    /// launches, so the id is a stable negative hash of the songmid.
    init(qqSong: ProviderSong) {
        self.qqMid = qqSong.qqMid
        self.qqMediaMid = qqSong.qqMediaMid
        self.kugouHash = nil
        self.kugouAlbumAudioId = nil
        self.qishuiTrackID = nil
        self.bodianMusicID = nil
        self.platformSong = qqSong
        self.id = Self.qqTrackID(qqMid: qqSong.qqMid ?? "")
        self.name = qqSong.name
        self.artists = qqSong.artists.isEmpty ? [] : qqSong.artists
            .components(separatedBy: " / ")
            .map { ArtistRef(id: 0, name: $0) }
        self.album = AlbumRef(id: 0, name: qqSong.album, picUrl: qqSong.coverURL?.absoluteString)
        self.durationMS = Int(qqSong.duration * 1000)
        self.alias = []
        self.transNames = []
        self.fee = qqSong.fee
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }

    /// A track found by Kugou search. Same stable-negative-id rule as QQ.
    init(kugouSong: ProviderSong) {
        self.qqMid = nil
        self.qqMediaMid = nil
        self.kugouHash = kugouSong.kugouHash
        self.kugouAlbumAudioId = kugouSong.kugouAlbumAudioId
        self.qishuiTrackID = nil
        self.bodianMusicID = nil
        self.platformSong = kugouSong
        self.id = Self.stableNegativeID(key: "kugou:\(kugouSong.kugouHash ?? String(kugouSong.id))")
        self.name = kugouSong.name
        self.artists = kugouSong.artists.isEmpty ? [] : kugouSong.artists
            .components(separatedBy: " / ")
            .map { ArtistRef(id: 0, name: $0) }
        self.album = AlbumRef(id: 0, name: kugouSong.album, picUrl: kugouSong.coverURL?.absoluteString)
        self.durationMS = Int(kugouSong.duration * 1000)
        self.alias = []
        self.transNames = []
        self.fee = kugouSong.fee
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = kugouSong.kugouCloud != nil
        self.embeddedPrivilege = nil
    }

    /// A track found by Qishui search. Same stable-negative-id rule as QQ.
    init(qishuiSong: ProviderSong) {
        self.qqMid = nil
        self.qqMediaMid = nil
        self.kugouHash = nil
        self.kugouAlbumAudioId = nil
        self.qishuiTrackID = qishuiSong.qishui?.trackID
        self.bodianMusicID = nil
        self.platformSong = qishuiSong
        self.id = Self.stableNegativeID(key: "qishui:\(qishuiSong.qishui?.trackID ?? String(qishuiSong.id))")
        self.name = qishuiSong.name
        self.artists = qishuiSong.artists.isEmpty ? [] : qishuiSong.artists
            .components(separatedBy: " / ")
            .map { ArtistRef(id: 0, name: $0) }
        self.album = AlbumRef(id: 0, name: qishuiSong.album, picUrl: qishuiSong.coverURL?.absoluteString)
        self.durationMS = Int(qishuiSong.duration * 1000)
        self.alias = []
        self.transNames = []
        self.fee = qishuiSong.fee
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }

    /// A track found by Bodian search. Same stable-negative-id rule as QQ.
    init(bodianSong: ProviderSong) {
        self.qqMid = nil
        self.qqMediaMid = nil
        self.kugouHash = nil
        self.kugouAlbumAudioId = nil
        self.qishuiTrackID = nil
        self.bodianMusicID = bodianSong.bodian?.musicID
        self.platformSong = bodianSong
        self.id = Self.stableNegativeID(key: "bodian:\(bodianSong.bodian?.musicID ?? String(bodianSong.id))")
        self.name = bodianSong.name
        self.artists = bodianSong.artists.isEmpty ? [] : bodianSong.artists
            .components(separatedBy: " / ")
            .map { ArtistRef(id: 0, name: $0) }
        self.album = AlbumRef(id: 0, name: bodianSong.album, picUrl: bodianSong.coverURL?.absoluteString)
        self.durationMS = Int(bodianSong.duration * 1000)
        self.alias = []
        self.transNames = []
        self.fee = bodianSong.fee
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }

    /// A track imported from a local audio file. Local ids are sequential
    /// negative numbers (-1, -2, ...), never colliding with platform ids.
    init(localID: Int, name: String, artist: String, album: String, durationMS: Int) {
        self.id = localID
        self.name = name
        self.artists = artist.isEmpty ? [] : [ArtistRef(id: 0, name: artist)]
        self.album = AlbumRef(id: 0, name: album, picUrl: nil)
        self.durationMS = durationMS
        alias = []
        transNames = []
        fee = 0
        mvID = 0
        trackNo = 0
        disc = nil
        noCopyright = false
        isCloud = false
        embeddedPrivilege = nil
        qqMid = nil
        qqMediaMid = nil
        kugouHash = nil
        kugouAlbumAudioId = nil
        qishuiTrackID = nil
        bodianMusicID = nil
        platformSong = nil
    }

    /// FNV-1a over the songmid bytes, folded into a negative id far below
    /// the local-import range (-1, -2, ...).
    private static func qqTrackID(qqMid: String) -> Int {
        stableNegativeID(key: qqMid)
    }

    /// FNV-1a over the key bytes, folded into a stable negative id far
    /// below the local-import range (-1, -2, ...).
    private static func stableNegativeID(key: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return -1_000_000 - Int(hash % 9_000_000_000_000_000)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(artists, forKey: .ar)
        try c.encode(album, forKey: .al)
        try c.encode(durationMS, forKey: .dt)
        try c.encode(alias, forKey: .alia)
        try c.encode(transNames, forKey: .tns)
        try c.encode(fee, forKey: .fee)
        try c.encode(mvID, forKey: .mv)
        try c.encode(trackNo, forKey: .no)
        try c.encodeIfPresent(disc, forKey: .cd)
        if isCloud { try c.encode([String: String](), forKey: .pc) }
        if noCopyright { try c.encode([String: String](), forKey: .noCopyrightRcmd) }
        try c.encodeIfPresent(embeddedPrivilege, forKey: .privilege)
        try c.encodeIfPresent(qqMid, forKey: .qqMid)
        try c.encodeIfPresent(qqMediaMid, forKey: .qqMediaMid)
        try c.encodeIfPresent(kugouHash, forKey: .kugouHash)
        try c.encodeIfPresent(kugouAlbumAudioId, forKey: .kugouAlbumAudioId)
        try c.encodeIfPresent(qishuiTrackID, forKey: .qishuiTrackID)
        try c.encodeIfPresent(bodianMusicID, forKey: .bodianMusicID)
        try c.encodeIfPresent(platformSong, forKey: .platformSong)
    }
}

/// Playability flags per track, returned in parallel `privileges` arrays.
struct TrackPrivilege: Codable, Hashable {
    let id: Int
    let fee: Int?
    let pl: Int?
    let st: Int?
    let cs: Bool?
    let maxbr: Int?
}

enum TrackPlayability: Hashable {
    case playable
    case vipOnly
    case paidAlbum
    case noCopyright
    case delisted

    var reason: String? {
        switch self {
        case .playable: return nil
        case .vipOnly: return String(localized: "VIP 专属")
        case .paidAlbum: return String(localized: "付费专辑")
        case .noCopyright: return String(localized: "无版权")
        case .delisted: return String(localized: "已下架")
        }
    }
}

extension Track {
    /// Mirrors YesPlayMusic's `isTrackPlayable` decision chain,
    /// with the VIP check widened to cover 黑胶 SVIP (vipType 110 etc).
    func playability(privilege: TrackPrivilege?, isLoggedIn: Bool, vipType: Int) -> TrackPlayability {
        let privilege = privilege ?? embeddedPrivilege
        if let pl = privilege?.pl, pl > 0 { return .playable }
        if isLoggedIn, privilege?.cs == true { return .playable }
        let effectiveFee = privilege?.fee ?? fee
        if effectiveFee == 1 {
            return vipType > 0 ? .playable : .vipOnly
        }
        if effectiveFee == 4 { return .paidAlbum }
        if noCopyright { return .noCopyright }
        if let st = privilege?.st, st < 0, isLoggedIn { return .delisted }
        return .playable
    }

    /// The URL to hand a remote address to the player: only NetEase tracks
    /// get their http:// address upgraded to https:// (NetEase serves the
    /// address over plain http but the audio itself over https). Every other
    /// platform keeps the address exactly as probed — rewriting a probed
    /// address would play a URL nobody verified. Returns nil when the
    /// address has no usable scheme or host.
    func remotePlaybackURL(_ address: String) -> URL? {
        var address = address
        // NetEase tracks carry no platform song of their own, so a missing
        // platform song also means NetEase here.
        if platformSong == nil || platformSong?.source == .netease,
           address.hasPrefix("http://") {
            address = "https://" + address.dropFirst("http://".count)
        }
        guard let url = URL(string: address),
              let scheme = url.scheme, scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

extension Array where Element == Track {
    @discardableResult
    mutating func replaceRecommendation(_ rejected: Track, with replacement: Track) -> Bool {
        guard let index = firstIndex(where: { $0.id == rejected.id }),
              replacement.id != rejected.id,
              !contains(where: { $0.id == replacement.id }) else { return false }
        self[index] = replacement
        return true
    }
}
