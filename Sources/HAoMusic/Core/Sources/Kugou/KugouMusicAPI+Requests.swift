// Kugou music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import Security
import CommonCrypto

/// 酷狗请求构造（网关/上游/歌单/曲库请求、签名、基础参数、JSON 拉取）。
/// Split from KugouMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension KugouMusicAPI {
    func cloudlistRequest(_ path: String, params: [String: String], data: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: data)
        return try await playlistRequest(path, params: params, dataRaw: body).json
    }

    /// 账号歌单请求：3116 身份签名，签名覆盖实际发送的 body 字节。

    func playlistRequest(_ path: String, baseURL: String? = nil, params: [String: String],
                                 dataRaw: Data, headers: [String: String] = [:]) async throws -> RawResponse {
        let auth = playlistIdentity
        var final = ["appid": appid, "clientver": clientver, "uuid": "-",
                     "clienttime": "\(Int(Date().timeIntervalSince1970))", "mid": auth.mid, "dfid": auth.dfid,
                     "userid": auth.userId, "token": auth.token]
        params.forEach { final[$0.key] = $0.value }
        final["signature"] = androidSignature(params: final, data: String(decoding: dataRaw, as: UTF8.self))
        var requestHeaders = ["User-Agent": androidUA, "x-router": "cloudlist.service.kugou.com",
            "kg-rc": "1", "kg-thash": "5d816a0", "kg-rec": "1", "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "dfid": auth.dfid, "mid": auth.mid, "clienttime": final["clienttime"] ?? "",
            "Content-Type": "application/json", "Cookie": auth.cookieHeader]
        headers.forEach { requestHeaders[$0.key] = $0.value }
        return try await request(path, baseURL: baseURL ?? gateway, method: "POST", params: final, body: dataRaw, headers: requestHeaders)
    }

    // MARK: - 推荐

    /// 酷狗私人漫游：连续取几批推荐，首页不会固定在首批三首歌。
    /// 未登录返回空；服务端某批为空时回落到每日推荐。

    func gatewayRequest(_ path: String, baseURL: String? = nil, method: String = "GET", signType: SignType = .android, params: [String: String] = [:], data: [String: Any]? = nil, dataRaw: Data? = nil, headers: [String: String] = [:]) async throws -> RawResponse {
        var final = baseParams()
        params.forEach { final[$0.key] = $0.value }
        let body = try data.map { try JSONSerialization.data(withJSONObject: $0) } ?? dataRaw
        let bodyString = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        final["signature"] = signType == .web ? webSignature(params: final) : androidSignature(params: final, data: bodyString)
        var requestHeaders = [
            "User-Agent": androidUA,
            "kg-rc": "1",
            "kg-thash": "5d816a0",
            "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "dfid": KugouMusicAuth.shared.dfid,
            "mid": KugouMusicAuth.shared.mid,
            "clienttime": final["clienttime"] ?? "",
        ]
        if !KugouMusicAuth.shared.cookieHeader.isEmpty { requestHeaders["Cookie"] = KugouMusicAuth.shared.cookieHeader }
        headers.forEach { requestHeaders[$0.key] = $0.value }
        return try await request(path, baseURL: baseURL ?? gateway, method: method, params: final, body: body, headers: requestHeaders)
    }

    /// 上游标准版（1005）请求封装，与 3116 系分开，避免不同客户端配置互相覆盖。

    func upstreamRequest(
        _ path: String,
        method: String = "GET",
        params: [String: String] = [:],
        data: [String: Any]? = nil,
        headers: [String: String] = [:],
        anonymous: Bool = false
    ) async throws -> RawResponse {
        let body = try data.map { try JSONSerialization.data(withJSONObject: $0) }
        var final = upstreamBaseParams()
        // 公开数据不带登录信息：部分接口一见 token 就会校验登录状态并拒绝。
        if anonymous { final["token"] = nil; final["userid"] = nil }
        params.forEach { final[$0.key] = $0.value }
        let bodyString = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        final["signature"] = upstreamAndroidSignature(params: final, data: bodyString)
        var requestHeaders = upstreamHeaders(extra: headers)
        if anonymous { requestHeaders["Cookie"] = nil }
        if body != nil, requestHeaders["Content-Type"] == nil {
            requestHeaders["Content-Type"] = "application/json"
        }

        return try await request(
            path,
            baseURL: gateway,
            method: method,
            params: final,
            body: body,
            headers: requestHeaders
        )
    }

    func upstreamBaseParams() -> [String: String] {
        let auth = KugouMusicAuth.shared
        var params: [String: String] = [
            "dfid": auth.dfid,
            "mid": auth.mid,
            "uuid": "-",
            "appid": upstreamAppID,
            "clientver": upstreamClientVersion,
            "clienttime": "\(Int(Date().timeIntervalSince1970))",
        ]
        if auth.isLoggedIn {
            params["token"] = auth.token
            params["userid"] = auth.userId
        }
        return params
    }

    func upstreamParamsKey(_ value: String) -> String {
        "\(upstreamAppID)\(upstreamSignSalt)\(upstreamClientVersion)\(value)".kgMD5Hex
    }

    func upstreamHeaders(extra: [String: String] = [:]) -> [String: String] {
        let auth = KugouMusicAuth.shared
        var headers: [String: String] = [
            "User-Agent": androidUA,
            "kg-rc": "1",
            "kg-thash": "5d816a0",
            "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "dfid": auth.dfid,
            "mid": auth.mid,
        ]
        if !auth.cookieHeader.isEmpty {
            headers["Cookie"] = auth.cookieHeader
        }
        extra.forEach { headers[$0.key] = $0.value }
        return headers
    }

    func request(_ path: String, baseURL: String, method: String, params: [String: String], body: Data?, headers: [String: String]) async throws -> RawResponse {
        guard var comps = URLComponents(string: baseURL + path) else { throw ProviderRequestError.network }
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { throw ProviderRequestError.network }
        var request = URLRequest(url: url)
        request.httpMethod = method
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw ProviderRequestError.network }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return RawResponse(json: json, rawData: data)
    }

    func baseParams() -> [String: String] {
        let auth = KugouMusicAuth.shared
        var p = [
            "dfid": auth.dfid,
            "mid": auth.mid,
            "uuid": "-",
            "appid": appid,
            "clientver": clientver,
            "clienttime": "\(Int(Date().timeIntervalSince1970))",
        ]
        if auth.isLoggedIn {
            p["token"] = auth.token
            p["userid"] = auth.userId
        }
        return p
    }

    func androidSignature(params: [String: String], data: String) -> String {
        let body = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        return "\(androidSignKey)\(body)\(data)\(androidSignKey)".kgMD5Hex
    }

    func upstreamAndroidSignature(params: [String: String], data: String) -> String {
        let body = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        return "\(upstreamSignSalt)\(body)\(data)\(upstreamSignSalt)".kgMD5Hex
    }

    func webSignature(params: [String: String]) -> String {
        let body = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        return "\(webSignKey)\(body)\(webSignKey)".kgMD5Hex
    }

    func getJSON(_ url: URL, ua: String) async throws -> [String: Any] {
        try await getJSON(url, ua: ua, headers: [:])
    }

    func getJSON(_ url: URL, ua: String, headers: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProviderRequestError.network }
        return obj
    }

    func getString(_ url: URL, ua: String) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { throw ProviderRequestError.network }
        return text
    }

    // MARK: - 响应映射

    /// 云端歌单行转歌曲：云端行用 `name` 存显示文件名（"歌手 - 歌名"），
    /// 与搜索结果的 `name`（纯歌名）不同，先按云端规则归一化。

    func libraryRequest(_ path: String, baseURL: String? = nil, method: String = "POST",
                                params: [String: String] = [:], data: [String: Any]? = nil, requiresData: Bool = true,
                                headers extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        let identity = try libraryIdentity()
        let body = try data.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) }
        var query = ["appid": appid, "clientver": clientver, "uuid": "-",
                     "clienttime": "\(Int(Date().timeIntervalSince1970))",
                     "mid": identity.credentials["KUGOU_API_MID"] ?? identity.credentials["mid"] ?? "-",
                     "dfid": identity.credentials["dfid"] ?? "-", "userid": identity.uid, "token": identity.token]
        params.forEach { query[$0.key] = $0.value }
        query["signature"] = androidSignature(params: query, data: body.map { String(decoding: $0, as: UTF8.self) } ?? "")
        var headers = ["User-Agent": androidUA, "Content-Type": "application/json",
                       "mid": query["mid"]!, "dfid": query["dfid"]!, "clienttime": query["clienttime"]!]
        extraHeaders.forEach { headers[$0.key] = $0.value }
        let response = try await request(path, baseURL: baseURL ?? gateway, method: method, params: query, body: body, headers: headers)
        try Self.validateLibraryResponse(response.json, requiresData: requiresData)
        return response.json
    }

    func cloudServiceRequest(_ path: String, payload: [String: Any], uid: Any,
                                     identity: (credentials: [String: String], uid: String, token: String)) async throws -> [String: Any] {
        guard let password = Self.randomLower(6),
              let body = Self.aesCBCEncrypt(try JSONSerialization.data(withJSONObject: payload), password: password),
              let envelope = Self.rsaEncryptPKCS1(try JSONSerialization.data(withJSONObject: ["aes": password, "uid": uid, "token": identity.token]), publicKeyBase64: rsaPublicKeyBase64) else { throw ProviderRequestError.network }
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let response = try await request(path, baseURL: "https://mcloudservice.kugou.com", method: "POST",
            params: ["clienttime": timestamp, "mid": identity.credentials["KUGOU_API_MID"] ?? "-",
                     "key": "\(appid)\(androidSignKey)\(clientver)\(timestamp)".kgMD5Hex,
                     "clientver": clientver, "appid": appid, "p": envelope.kgHexString.uppercased()], body: body,
            headers: ["User-Agent": androidUA, "Content-Type": "application/octet-stream"])
        return Self.aesCBCDecrypt(response.rawData, password: password).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? response.json
    }
}
