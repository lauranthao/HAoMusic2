// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗登录与设备注册（扫码登录、登录有效性、会员状态、设备注册）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func qrKey() async throws -> QRLogin {
        KugouMusicAuth.shared.prepareDevice()
        let qrcodeText = "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=\(appid)&"
        let response = try await gatewayRequest(
            "/v2/qrcode",
            baseURL: loginBase,
            signType: .web,
            params: [
                "appid": qrAppid,
                "type": "1",
                "plat": "4",
                "qrcode_txt": qrcodeText,
                "srcappid": qrSrcAppid,
            ],
            headers: [
                "User-Agent": Self.browserUA,
                "x-router": "login-user.kugou.com",
            ]
        )
        let key = Self.deepString(response.json, names: ["qrcode", "key"])
        guard !key.isEmpty else { throw ProviderRequestError.unknown("酷狗二维码生成失败") }
        return QRLogin(key: key, url: "https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=\(Self.urlEncode(key))")
    }

    /// 轮询一次扫码状态。token 与 userid 齐了才算成功，返回的凭证
    /// 由调用方经 `KugouMusicAuth.restore` 存入钥匙串。

    func pollQR(key: String) async throws -> QRState {
        let response = try await gatewayRequest(
            "/v2/get_userinfo_qrcode",
            baseURL: loginBase,
            signType: .web,
            params: [
                "plat": "4",
                "appid": appid,
                "srcappid": qrSrcAppid,
                "qrcode": key,
            ],
            headers: [
                "User-Agent": Self.browserUA,
                "x-router": "login-user.kugou.com",
            ]
        )
        try Task.checkCancellation()
        let json = response.json
        // The QR state is data.status; the top-level status only says the
        // request went through (Phase 8, F2).
        let payload = json["data"] as? [String: Any]
        let status = payload?["status"].map { Self.int($0) }
        let token = Self.deepString(json, names: ["token", "user_token", "access_token", "key"])
        let userId = Self.deepString(json, names: ["userid", "user_id", "uid", "kugooid", "kugouid"]).filter(\.isNumber)
        guard !token.isEmpty, !userId.isEmpty else {
            return Self.qrPollState(dataStatus: status)
        }
        let nick = Self.deepString(json, names: ["nickname", "nick", "username", "user_name", "uname"])
        let avatar = Self.deepString(json, names: ["avatar", "pic", "img", "headpic", "user_pic", "userpic"])
        let vip = Self.deepInt(json, names: ["vip_type", "vipType", "viptype", "isvip", "is_vip", "vip"])
        try Task.checkCancellation()
        var credentials = KugouMusicAuth.shared.exportedCredentials
        credentials["userid"] = userId
        credentials["token"] = token
        credentials["nickname"] = nick.isEmpty ? "酷狗音乐用户 \(userId)" : nick
        credentials["avatar"] = avatar
        credentials["vipType"] = "\(vip)"
        return .success(credentials)
    }

    /// Pure `data.status` → QR state mapping (no network, so tests can
    /// drive it): 0 expired, 2/3/4 scanned and awaiting confirmation.
    /// 3 is the in-between state right after confirming on the phone, not
    /// an expiry; treating it as expired dropped logins confirmed in the
    /// official app on the same device. A missing `data.status` reads as
    /// waiting, never expired.
    static func qrPollState(dataStatus: Int?) -> QRState {
        switch dataStatus {
        case 0: return .expired
        case 2, 3, 4: return .scanned
        default: return .waiting
        }
    }

    // MARK: - 登录有效性与会员

    /// 拿保存的凭证问服务端 token 是否还有效。

    func loginValidity(credentials: [String: String]) async throws -> MusicAccountValidity {
        let uid = credentials["userid"] ?? credentials["user_id"] ?? ""
        guard !uid.isEmpty, let token = credentials["token"], !token.isEmpty else { return .invalid }
        let mid = credentials["KUGOU_API_MID"] ?? credentials["mid"] ?? "-"
        let dfid = credentials["dfid"] ?? credentials["DFID"] ?? "-"
        var params = ["appid": appid, "clientver": clientver,
                      "clienttime": "\(Int(Date().timeIntervalSince1970))", "mid": mid,
                      "dfid": dfid, "uuid": "-", "userid": uid, "token": token, "module_id": "51"]
        params["signature"] = androidSignature(params: params, data: "")
        let result = try await request("/v1/user_verify", baseURL: gateway, method: "GET", params: params, body: nil,
                                       headers: ["User-Agent": androidUA, "mid": mid, "dfid": dfid,
                                                 "x-router": "trackercdngz.kugou.com"])
        guard Self.int(result.json["status"]) == 1,
              let data = result.json["data"] as? [String: Any], let valid = data["valid"] else { return .unknown }
        let flag = (valid as? NSNumber)?.intValue ?? (valid as? String).flatMap(Int.init)
        switch flag {
        case 1: return .valid
        case 0: return .invalid
        default: return .unknown
        }
    }

    /// 只用这份保存的账号查会员，不切换当前播放会话、不混入他人 Cookie。

    func membershipStatus(credentials: [String: String]) async throws -> MusicMembership {
        let mid = credentials["KUGOU_API_MID"] ?? credentials["mid"] ?? "-"
        let dfid = credentials["dfid"] ?? credentials["DFID"] ?? "-"
        var params: [String: String] = [
            "appid": appid, "clientver": clientver, "clienttime": "\(Int(Date().timeIntervalSince1970))",
            "mid": mid, "dfid": dfid, "uuid": "-", "busi_type": "concept",
            "product_type": "svip", "opt_product_types": "dvip,qvip",
            "userid": credentials["userid"] ?? credentials["user_id"] ?? "", "token": credentials["token"] ?? ""
        ]
        params["signature"] = androidSignature(params: params, data: "")
        let result = try await request("/v1/get_union_vip", baseURL: "https://kugouvip.kugou.com", method: "GET", params: params, body: nil,
                                       headers: ["User-Agent": androidUA, "mid": mid, "dfid": dfid])
        return MusicMembership.kugou(result.json)
    }

    // MARK: - 我的歌单

    /// 当前登录账号的全部歌单（自建 + 收藏），未登录返回空。

    func requirePlaylistLogin() throws {
        let auth = playlistIdentity
        guard !auth.userId.isEmpty, !auth.token.isEmpty else {
            throw ProviderRequestError.unknown("请先登录酷狗音乐")
        }
    }

    /// 写操作前确保设备已注册（dfid 有效）；没注册就先注册。

    func preparePlaylistDevice() async throws {
        try requirePlaylistLogin()
        if playlistCredentials == nil { KugouMusicAuth.shared.prepareDevice() }
        if playlistIdentity.dfid.isEmpty || playlistIdentity.dfid == "-" { try await registerDevice() }
        guard !playlistIdentity.dfid.isEmpty, playlistIdentity.dfid != "-" else {
            throw ProviderRequestError.unknown("酷狗设备注册失败，请稍后重试")
        }
    }

    /// 设备注册：请求体 AES-CBC 加密，AES 口令与账号凭证走 RSA 信封。

    func registerDevice() async throws {
        let auth = playlistIdentity
        let credentials = playlistCredentials ?? KugouMusicAuth.shared.exportedCredentials
        let guid = credentials["KUGOU_API_GUID"] ?? auth.mid
        let dataMap: [String: Any] = [
            "availableRamSize": 4983533568,
            "availableRomSize": 48114719,
            "availableSDSize": 48114717,
            "basebandVer": "",
            "batteryLevel": 100,
            "batteryStatus": 3,
            "brand": "Redmi",
            "buildSerial": "unknown",
            "device": "marble",
            "imei": guid,
            "imsi": "",
            "manufacturer": "Xiaomi",
            "uuid": guid,
            "accelerometer": false,
            "gyroscope": false,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: dataMap),
              let aes = Self.randomLower(6),
              let encrypted = Self.aesCBCEncrypt(jsonData, password: aes),
              let pData = try? JSONSerialization.data(withJSONObject: ["aes": aes, "uid": Int(auth.userId) ?? 0, "token": auth.token]),
              let rsa = Self.rsaEncryptPKCS1(pData, publicKeyBase64: rsaPublicKeyBase64) else { throw ProviderRequestError.network }
        let registeredUser = auth.userId
        let registeredToken = auth.token
        do {
            let response = try await playlistRequest(
                "/risk/v2/r_register_dev",
                baseURL: userService,
                params: ["part": "1", "platid": "1", "p": rsa.kgHexString],
                dataRaw: Data(encrypted.base64EncodedString().utf8),
                headers: [
                    "x-router": "userservice.kugou.com",
                    "Content-Type": "application/json",
                ]
            )
            var json: [String: Any]?
            if let parsed = try? JSONSerialization.jsonObject(with: response.rawData) as? [String: Any] {
                json = parsed
            } else if let decrypted = Self.aesCBCDecrypt(response.rawData, password: aes),
                      let parsed = try? JSONSerialization.jsonObject(with: decrypted) as? [String: Any] {
                json = parsed
            }
            let dfid = Self.deepString(json ?? [:], names: ["dfid"])
            guard !dfid.isEmpty else { throw ProviderRequestError.unknown("酷狗设备注册失败") }
            guard playlistIdentity.userId == registeredUser, playlistIdentity.token == registeredToken else { throw CancellationError() }
            if playlistCredentials != nil { registeredPlaylistDFID = dfid }
            else { KugouMusicAuth.shared.saveDeviceDFID(dfid) }
        } catch {
            throw error
        }
    }
}
