// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 写操作（建歌单/删/改名、增删歌曲、订阅/关注、收藏凭证）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    func createPlaylist(name: String, isPrivate: Bool) async throws -> ProviderPlaylist {
        let credential = try collectionWriteCredential()
        let name = try Self.playlistName(name)
        var params: [String: Any] = ["dirName": name]
        if isPrivate { params["dirShow"] = 2 }
        let unconfirmed = ProviderRequestError.unknown("QQ 音乐尚未确认新歌单，请先刷新「我的歌单」，避免重复创建")
        let data: [String: Any]
        do {
            data = try await collectionOperation("music.musicasset.PlaylistBaseWrite", "AddPlaylist", params, credential: credential)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProviderRequestError {
            if case .unknown = error { throw error }
            throw unconfirmed
        } catch {
            try Task.checkCancellation()
            throw unconfirmed
        }
        guard let retCode = Self.collectionCode(data["retCode"]) else { throw unconfirmed }
        guard retCode == 0 else { throw ProviderRequestError.unknown("QQ 音乐创建歌单失败（\(retCode)）") }
        guard let result = data["result"] as? [String: Any],
              let tid = Int(Self.text(result["tid"])), tid > 0,
              let dirID = Int(Self.text(result["dirId"])), (1..<200).contains(dirID) else { throw unconfirmed }

        // retCode == 0 且拿到了 tid/dirId，歌单就是建成了：直接返回，不再
        // 等 750ms 内从服务端列表里找回它才认。回读验证改到后台：列表里
        // 长时间不见这一行时刷新一次曲库纠正本地状态；建歌单本身不再
        // 因此报失败、让用户重试建出重复歌单。
        var created = ProviderPlaylist(id: tid, name: name, coverURL: nil, trackCount: 0, source: .qq)
        created.isOwned = true
        created.isSubscribed = false
        created.ownerID = currentAuth.uin
        created.qqDirectoryID = dirID
        reconcileCreatedPlaylistInBackground(tid: tid, dirID: dirID, credential: credential)
        return created
    }

    /// 建歌单成功后的回读验证改到后台：750ms 内在服务端列表里找不到
    /// 这一行也不报失败；只在多次重读都不见时刷新一次曲库，让本地
    /// 状态自己纠正。

    func reconcileCreatedPlaylistInBackground(tid: Int, dirID: Int, credential: QQMusicCollectionCredential) {
        Task {
            for delay in [1000, 2500] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                let rows = try? await ownedPlaylistRows(credential: credential)
                try Task.checkCancellation()
                guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { return }
                let found = rows?.contains {
                    Self.integerValue($0["tid"]) == tid && Self.integerValue($0["dirId"]) == dirID
                } ?? false
                if found { return }
            }
            guard await AccountStore.shared.provider == .qq else { return }
            await AccountStore.shared.refreshLibrary()
        }
    }

    static func playlistName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 20,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ProviderRequestError.unknown("QQ 音乐歌单名称须为 1 至 20 个字符，且不能包含换行或控制字符")
        }

        return name
    }

    func ownedPlaylistDirectory(tid: Int, credential: QQMusicCollectionCredential) async throws -> Int {
        var matches = try await ownedPlaylistRows(credential: credential).filter { Self.integerValue($0["tid"]) == tid }
        if matches.isEmpty {
            // 刚在别处建的歌单可能还没回流到服务端列表：先同步一次本地
            // 曲库再重读一行，仍没有才报“尚未同步”，而不是“不是你的歌单”。
            await AccountStore.shared.refreshLibrary()
            try Task.checkCancellation()
            guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
            matches = try await ownedPlaylistRows(credential: credential).filter { Self.integerValue($0["tid"]) == tid }
        }
        guard !matches.isEmpty else {
            throw ProviderRequestError.unknown("歌单信息尚未同步，请刷新后重试")
        }
        guard matches.count == 1 else {
            throw ProviderRequestError.unknown("歌单信息异常，请刷新后重试")
        }
        guard let row = matches.first,
              let dirID = Int(Self.text(row["dirId"])), (1..<200).contains(dirID),
              row["dirType"] == nil || Self.integerValue(row["dirType"]) == 0 else {
            throw ProviderRequestError.unknown("只能修改当前 QQ 音乐账号的自建歌单")
        }
        return dirID
    }

    func deletePlaylist(tid: Int) async throws {
        let credential = try collectionWriteCredential()
        let dirID = try await ownedPlaylistDirectory(tid: tid, credential: credential)
        let data = try await collectionOperation("music.musicasset.PlaylistBaseWrite", "DelPlaylist",
            ["dirId": dirID], credential: credential)
        try checkCollectionResult(data, key: "retCode")
        guard let result = data["result"] as? [String: Any],
              Self.integerValue(result["tid"]) == tid, Self.integerValue(result["dirId"]) == dirID,
              result["updateTime"] as? Int == 0 else { throw ProviderRequestError.decoding("QQ Music playlist deletion") }
        try await confirmCollection(true) {
            try await !self.ownedPlaylistRows(credential: credential).contains {
                Self.integerValue($0["tid"]) == tid || Self.integerValue($0["dirId"]) == dirID
            }
        }
    }

    func renamePlaylist(tid: Int, name: String) async throws -> String {
        let name = try Self.playlistName(name)
        let credential = try collectionWriteCredential()
        let dirID = try await ownedPlaylistDirectory(tid: tid, credential: credential)
        func metadata() async throws -> QQPlaylistEditMetadata {
            let data = try await collectionOperation("music.srfDissInfo.aiDissInfo", "uniform_get_Dissinfo",
                ["dirid": dirID, "optype": 3, "tag": 1, "userinfo": 0, "pic_dpi": 300], credential: credential)
            guard let info = data["dirinfo"] as? [String: Any], Self.integerValue(info["dirid"]) == dirID,
                  let title = info["title"] as? String, let description = info["desc"] as? String,
                  let cover = info["picurl"] as? String, info["picurl2"] as? String == "",
                  let visibility = info["dir_show"] as? Int, [1, 2].contains(visibility),
                  let tags = info["tag"] as? [[String: Any]], tags.count <= 3 else {
                throw ProviderRequestError.decoding("QQ Music playlist metadata")
            }
            let ids = tags.compactMap { tag -> Int? in
                guard let id = tag["id"] as? Int, id > 0, tag["name"] is String else { return nil }
                return id
            }
            guard ids.count == tags.count else { throw ProviderRequestError.decoding("QQ Music playlist tags") }
            return .init(title: title, description: description, cover: cover, visibility: visibility, tags: ids)
        }
        let before = try await metadata()
        if before.title == name { return name }
        let data = try await collectionOperation("music.musicasset.PlaylistBaseWrite", "EditPlaylist",
            ["dirId": dirID, "mask": 95, "dirNewName": name, "dirNewDesc": before.description,
             "dirNewPicUrl": before.cover, "dirNewPicUrl2": "", "dirNewtaglist": before.tags.map(String.init).joined(separator: ","),
             "dirShow": before.visibility], credential: credential)
        try checkCollectionResult(data, key: "retCode")
        guard let result = data["result"] as? [String: Any],
              Self.integerValue(result["tid"]) == tid, Self.integerValue(result["dirId"]) == dirID else {
            throw ProviderRequestError.decoding("QQ Music playlist rename")
        }
        var expected = before
        expected.title = name
        try await confirmCollection(true) { try await metadata() == expected }
        return expected.title
    }

    func updatePlaylistTracks(tid: Int, songIDs: [Int], adding: Bool) async throws {
        guard (1...100).contains(songIDs.count), songIDs.allSatisfy({ $0 > 0 }) else { throw MusicProviderError.missingTrack }
        let credential = try collectionWriteCredential()
        let dirID = try await ownedPlaylistDirectory(tid: tid, credential: credential)
        let fields = songIDs.map { ["songId": $0, "songType": 0] }
        let data = try await collectionOperation("music.musicasset.PlaylistDetailWrite", adding ? "AddSonglist" : "DelSonglist",
            ["dirId": dirID, "v_songInfo": fields], credential: credential)
        try checkCollectionResult(data, key: "retCode")
        guard let result = data["result"] as? [String: Any] else {
            throw ProviderRequestError.decoding("QQ Music playlist track update")
        }
        let returnedDir = Int(Self.text(result["dirId"]))
        let returnedTID = Int(Self.text(result["tid"]))
        if returnedDir == dirID, returnedTID == tid { return }
        guard returnedDir == 0, returnedTID == 0,
              let library = try await libraryCredential(), library.matchesLogin(credential), !library.encryptedID.isEmpty else {
            throw ProviderRequestError.decoding("QQ Music playlist track update")
        }
        // The write was already acknowledged (retCode == 0, checked above),
        // so the mutation is done: reconcile in the background instead of
        // blocking the tap on a slow server-side read — the same pattern the
        // like path uses. A slow confirm used to throw "QQ 音乐尚未确认收藏变更"
        // even though the write had landed.
        reconcileCollectionInBackground(target: adding) {
            let ids = Set(try await self.ownedSongs(tid: tid, dirID: dirID, limit: .max, credential: library).map(\.id))
            return songIDs.allSatisfy { ids.contains($0) == adding }
        }
    }

    func ownedPlaylistRows(credential: QQMusicCollectionCredential) async throws -> [[String: Any]] {
        let data = try await collectionOperation("music.musicasset.PlaylistBaseRead", "GetPlaylistByUin",
            ["uin": credential.id], credential: credential)
        guard let rows = data["v_playlist"] as? [[String: Any]] else {
            throw ProviderRequestError.decoding("QQ Music created playlists")
        }
        return rows
    }

    func collectionCredential() throws -> QQMusicCollectionCredential {
        guard currentAuth.isLoggedIn else { throw ProviderRequestError.unknown("请先登录 QQ 音乐") }
        guard let credential = currentAuth.collectionCredential else {
            throw ProviderRequestError.unknown("缺少 QQ 音乐收藏凭证，请重新登录 QQ 音乐")
        }
        return credential
    }

    /// Collection-write gate: a write needs a login that can renew its
    /// credential (App scan login). A web/cookie import may still hold a
    /// musickey, so `collectionCredential() != nil` alone must never
    /// authorize a write — without renewal material the write cannot be
    /// verified or retried after expiry, and the app's policy is that such
    /// logins never write. Fails before any network call, with the accurate
    /// message, so no write is attempted and no optimistic state is set.
    /// Reads keep using `collectionCredential()` and are unaffected.
    /// Internal (not private) so tests can exercise this seam directly.

    func collectionWriteCredential() throws -> QQMusicCollectionCredential {
        guard currentAuth.isLoggedIn else { throw ProviderRequestError.unknown("请先登录 QQ 音乐") }
        guard currentAuth.supportsCollectionWrites else {
            throw ProviderRequestError.unknown(QQMusicAuth.collectionWriteUnsupportedMessage)
        }
        guard let credential = currentAuth.collectionCredential else {
            throw ProviderRequestError.unknown("缺少 QQ 音乐收藏凭证，请重新登录 QQ 音乐")
        }
        return credential
    }

    func libraryCredential() async throws -> QQMusicCollectionCredential? {
        guard let credential = currentAuth.collectionCredential, credential.encryptedID.isEmpty else {
            return currentAuth.collectionCredential
        }
        // Web sessions saved by older versions did not retain encryptUin.
        let url = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&ct=20&userid=0&reqfrom=1&reqtype=0&format=json"
        let json = try? await get(url, cookie: credential.cookie)
        try Task.checkCancellation()
        guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
        guard Self.integerValue(json?["code"]) == 0, let data = json?["data"] as? [String: Any],
              let creator = data["creator"] as? [String: Any], let encryptedID = creator["encrypt_uin"] as? String,
              !encryptedID.isEmpty else { return credential }
        return .init(id: credential.id, key: credential.key, loginType: credential.loginType, encryptedID: encryptedID)
    }

    func renewedCredential(after expired: QQMusicCollectionCredential) async throws -> QQMusicCollectionCredential {
        let auth = currentAuth
        let current = auth.collectionCredential
        if let current, current.id == expired.id, current.key != expired.key { return current }
        guard current?.matchesLogin(expired) == true else { throw CancellationError() }
        guard await auth.refreshCredentialIfNeeded(force: true, api: self), let renewed = auth.collectionCredential,
              renewed.id == expired.id, renewed.key != expired.key else { throw QQMusicSessionError.expired }
        return renewed
    }

    func fanStatus(_ kind: String, _ method: String, id: String, fields: [String: Any],
                           credential: QQMusicCollectionCredential) async throws -> Bool {
        let data = try await collectionOperation("music.musicasset.\(kind)FavRead", method, fields, credential: credential)
        // QQ omits the key for never-liked items and may answer with a JSON
        // number (0/1) instead of a boolean. Only a missing m_fan object means
        // the response cannot be interpreted at all.
        guard let fanObject = data["m_fan"] as? [String: Any] else {
            throw ProviderRequestError.decoding("QQ Music \(method) status")
        }
        guard let raw = fanObject[id] else { return false }
        if let number = raw as? NSNumber { return number.boolValue }
        if let text = raw as? String {
            switch text.lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: break
            }
        }
        throw ProviderRequestError.decoding("QQ Music \(method) status")
    }

    /// QQ 有时会把业务码写成字符串 "0"：Int、NSNumber 与可解析的字符串
    /// 都认，只有完全读不到才算 decoding 错。

    static func collectionCode(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    func checkCollectionResult(_ data: [String: Any], key: String = "result", failed: [String] = []) throws {
        guard let code = Self.collectionCode(data[key]) else { throw ProviderRequestError.decoding("QQ Music collection result") }
        guard code == 0 else { throw ProviderRequestError.unknown("QQ 音乐收藏失败（\(code)）") }
        for name in failed {
            guard let items = data[name] as? [Any] else { throw ProviderRequestError.decoding("QQ Music collection result") }
            guard items.isEmpty else { throw ProviderRequestError.unknown("QQ 音乐拒绝修改该收藏") }
        }
    }

    func mutateCollection(_ target: Bool, state: @escaping () async throws -> Bool, write: () async throws -> Void) async throws {
        if try await state() == target { return }
        do {
            try await write()
        } catch let error as ProviderRequestError {
            // A truncated acknowledgment can arrive after the server committed the write.
            // Resolve it with an independent read and never send the mutation twice.
            switch error {
            case .decoding, .network:
                do { try await confirmCollection(target, state: state) }
                catch is CancellationError { throw CancellationError() }
                catch { throw error }
                return
            default: throw error
            }
        }
        // The write was acknowledged (retCode == 0, checked inside `write`), so the
        // mutation is done: keep the optimistic state and reconcile in the
        // background instead of blocking the tap on a slow server-side read.
        // A genuinely failed write (retCode != 0) throws inside `write` above and
        // still reaches the caller's rollback.
        reconcileCollectionInBackground(target: target, state: state)
    }

    /// Reconciles an acknowledged collection write without blocking the caller:
    /// polls the server state over a longer window, and only if it still
    /// disagrees asks AccountStore to reload the library (favorites/playlists),
    /// which corrects the optimistic state. A read failure here never fails the
    /// tap; the next library refresh corrects it instead.

    func reconcileCollectionInBackground(target: Bool, state: @escaping () async throws -> Bool) {
        Task {
            for delay in [1000, 2000, 3000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                do {
                    if try await state() == target { return }
                } catch is CancellationError { return }
                catch { return }
            }
            guard await AccountStore.shared.provider == .qq else { return }
            await AccountStore.shared.refreshLibrary()
        }
    }

    func confirmCollection(_ target: Bool, state: () async throws -> Bool) async throws {
        for delay in [0, 250, 750] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            do {
                if try await state() == target { return }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if delay == 750 { throw error }
            }
        }
        throw ProviderRequestError.unknown("QQ 音乐尚未确认收藏变更，请刷新后查看")
    }

    func playlistSubscribed(id: Int) async throws -> Bool {
        try await playlistSubscribed(id: id, credential: collectionCredential())
    }

    func playlistSubscribed(id: Int, credential: QQMusicCollectionCredential) async throws -> Bool {
        try await fanStatus("Playlist", "IsPlaylistFan", id: String(id), fields: ["v_tid": [id]], credential: credential)
    }

    func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        let credential = try collectionWriteCredential()
        func state() async throws -> Bool { try await playlistSubscribed(id: id, credential: credential) }
        try await mutateCollection(subscribe, state: state) {
            let data = try await collectionOperation("music.musicasset.PlaylistFavWrite", subscribe ? "FavPlaylist" : "CancelFavPlaylist",
                ["uin": credential.id, "v_playlistId": [id]], credential: credential)
            try checkCollectionResult(data, failed: ["v_failedPlaylistId"])
        }
    }

    func albumSubscribed(mid: String) async throws -> Bool {
        try await albumSubscribed(mid: Self.normalizedAlbumMID(mid), credential: collectionCredential())
    }

    func albumSubscribed(mid: String, credential: QQMusicCollectionCredential) async throws -> Bool {
        try await fanStatus("Album", "IsAlbumFan", id: mid,
            fields: ["uin": credential.albumStatusOwner, "v_albumMid": [mid]], credential: credential)
    }

    func subscribeAlbum(mid: String, subscribe: Bool) async throws {
        let mid = Self.normalizedAlbumMID(mid)
        let credential = try collectionWriteCredential()
        func state() async throws -> Bool { try await albumSubscribed(mid: mid, credential: credential) }
        try await mutateCollection(subscribe, state: state) {
            let data = try await collectionOperation("music.musicasset.AlbumFavWrite", subscribe ? "FavAlbum" : "CancelFavAlbum",
                ["uin": credential.id, "v_albumMid": [mid]], credential: credential)
            try checkCollectionResult(data, failed: ["v_failedAlbumId", "v_failedAlbumMid"])
        }
    }

    func favoriteAlbums() async throws -> [ProviderAlbum] {
        let credential = try collectionCredential()
        do {
            return try await favoriteAlbums(credential: credential)
        } catch QQMusicSessionError.expired {
            return try await favoriteAlbums(credential: try await renewedCredential(after: credential))
        }
    }

    func favoriteAlbums(credential: QQMusicCollectionCredential) async throws -> [ProviderAlbum] {
        var albums: [ProviderAlbum] = []
        var seen = Set<String>()
        var offset = 0
        for _ in 0..<100 {
            let url = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=\(credential.id)&reqtype=2&sin=\(offset)&ein=\(offset + 99)&format=json"
            let json = try await get(url, cookie: credential.cookie)
            guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
            if let code = json["code"] as? Int, QQMusicSessionError.isExpiredCode(code) { throw QQMusicSessionError.expired }
            try checkCollectionResult(json, key: "code")
            guard let data = json["data"] as? [String: Any], let rows = data["albumlist"] as? [[String: Any]] else {
                throw ProviderRequestError.decoding("QQ Music favorite albums")
            }
            let previous = albums.count
            for row in rows {
                let mid = Self.text(row["albummid"] ?? row["albumMid"] ?? row["mid"])
                let name = Self.text(row["albumname"] ?? row["albumName"] ?? row["title"] ?? row["name"])
                guard !mid.isEmpty, !name.isEmpty, seen.insert(mid).inserted else { continue }
                let singers = (row["singers"] ?? row["singer"]) as? [[String: Any]] ?? []
                let artist = singers.map { Self.text($0["name"] ?? $0["singername"]) }.filter { !$0.isEmpty }.joined(separator: " / ")
                let cover = URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(mid).jpg")
                albums.append(.init(id: mid, name: name, artistName: artist.isEmpty ? Self.text(row["singername"]) : artist,
                                    coverURL: cover, source: .qq, trackCount: Int(Self.text(row["songnum"]))))
            }
            offset += rows.count
            guard albums.count > previous, Self.integerValue(data["has_more"]) == 1 || offset < Self.integerValue(data["totalalbum"]) else { break }
        }
        return albums
    }

    func artistFollowed(mid: String, name: String? = nil) async throws -> Bool {
        let credential = try collectionCredential()
        let mid = try await resolvedSingerMID(mid, name: name ?? "")
        return try await artistFollowed(mid: mid, credential: credential)
    }

    func artistOperation(_ method: String, _ params: [String: Any],
                                 credential: QQMusicCollectionCredential) async throws -> [String: Any] {
        let auth = currentAuth
        let saved = auth.exportedCredentials
        let extraNames = ["wxuin", "wxopenid", "p_uin", "p_skey", "skey", "eas_sid", "music_ignore_pskey", "login_type"]
        let extra = extraNames.compactMap { name in
            saved[name].flatMap { $0.isEmpty ? nil : "\(name)=\($0)" }
        }
        let cookie = ([credential.cookie, "tmeLoginType=\(credential.loginType)"] + extra).joined(separator: "; ")
        let token = QQMusicAuth.hash5381(saved["skey"].flatMap { $0.isEmpty ? nil : $0 } ?? credential.key)
        let data = try await collections.webArtistCall(method, params: params, credential: credential, webCookie: cookie, legacyToken: token) {
            auth.collectionCredential?.matchesLogin(credential) == true
        }
        guard auth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
        return data
    }

    func artistFollowed(mid: String, credential: QQMusicCollectionCredential) async throws -> Bool {
        let data = try await artistOperation("cgi_qry_concern_status",
            ["vec_userinfo": [["userid": mid, "usertype": 1]], "opertype": 5, "encrypt_singerid": 1], credential: credential)
        guard let values = data["map_singer_status"] as? [String: Any] else {
            throw ProviderRequestError.decoding("QQ Music singer follow status")
        }
        return (values[mid] as? NSNumber)?.boolValue ?? false
    }

    func followArtist(mid: String, follow: Bool, name: String? = nil) async throws {
        let credential = try collectionWriteCredential()
        let mid = try await resolvedSingerMID(mid, name: name ?? "")
        func state() async throws -> Bool { try await artistFollowed(mid: mid, credential: credential) }
        try await mutateCollection(follow, state: state) {
            _ = try await artistOperation("cgi_concern_user_v2",
                ["opertype": follow ? 0 : 1, "source": 0, "userinfo": ["userid": mid, "usertype": 1], "encrypt_singerid": 1],
                credential: credential)
        }
    }

    func followedArtists() async throws -> [ProviderArtist] {
        let authenticated = try collectionCredential()
        let credential = try await libraryCredential() ?? authenticated
        var result: [ProviderArtist] = []
        var seen = Set<String>()
        var offset = 0
        for _ in 0..<100 {
            let data = try await collectionOperation("music.concern.RelationList", "GetFollowSingerList",
                ["HostUin": credential.encryptedID, "From": offset, "Size": 100], credential: credential)
            guard let list = data["List"] as? [[String: Any]] else { throw ProviderRequestError.decoding("QQ Music followed singers") }
            let previous = result.count
            for item in list {
                let mid = Self.text(item["MID"])
                guard !mid.isEmpty, seen.insert(mid).inserted else { continue }
                result.append(.init(id: mid, name: Self.text(item["Name"]), coverURL: Self.singerPhotoURL(mid), source: .qq))
            }
            offset += list.count
            guard result.count > previous, Self.integerValue(data["HasMore"]) == 1 else { break }
        }
        return result
    }

    /// 通用 QQ 歌曲解析（各接口字段略有差异，此处统一容错）
}
