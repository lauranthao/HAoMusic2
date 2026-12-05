// QQ music API. Licence attribution: see ThirdPartyNotices.
import Foundation
import os.log

/// QQ 请求构造（musicu、GET/POST、收藏操作入口）。
/// Split from QQMusicAPI.swift 2026-12-05 (review P1.3): pure move, no
/// logic change. Members widened from private to internal only where
/// the split crosses file boundaries (file-private cannot be seen
/// from another file); no runtime behavior changes.
extension QQMusicAPI {
    func loginCall(_ method: String, params: [String: Any], comm: [String: Any] = [:],
                   credential: QQMusicCollectionCredential? = nil) async throws -> [String: Any] {
        try await collections.loginCall(method, params: params, comm: comm, credential: credential)
    }

    // MARK: - 基础请求

    func get(_ urlString: String, referer: String = "https://y.qq.com/", cookie: String = "") async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw ProviderRequestError.unknown("请求地址无效") }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 QQMusic/9.0.5", forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(cookie.isEmpty ? "uin=0; qqmusic_fromtag=66" : cookie, forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw ProviderRequestError.network
            }
            guard let json = parseJSON(data) else {
                let snippet = String(data: data, encoding: .utf8)?.prefix(120) ?? ""
                throw ProviderRequestError.decoding(String(snippet))
            }
            return json
        } catch {
            throw error
        }
    }

    /// musicu.fcg 统一入口：POST JSON body（与 wp_MusicApi 一致）；登录后附加 QQ Cookie

    func musicu(_ payload: [String: Any], cookie: String = "", timeout: TimeInterval = 6, userAgent: String? = nil) async throws -> [String: Any] {
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: base) else {
            throw ProviderRequestError.unknown("请求参数错误")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // musicu 偶发挂起/风控，搜索保持短超时，歌单同步允许更长时间完成回退请求。
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent ?? "Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)", forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        if !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw ProviderRequestError.network
            }
            guard let json = parseJSON(data) else {
                let snippet = String(data: data, encoding: .utf8)?.prefix(120) ?? ""
                throw ProviderRequestError.decoding(String(snippet))
            }
            return json
        } catch {
            throw error
        }
    }

    /// 表单 POST（fcg 老接口统一走这里，如 H5 评论接口）

    func postForm(_ urlString: String, body: [String: Any], referer: String = "https://y.qq.com/", cookie: String = "") async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw ProviderRequestError.unknown("请求地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 QQMusic/9.0.5", forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(cookie.isEmpty ? "uin=0; qqmusic_fromtag=66" : cookie, forHTTPHeaderField: "Cookie")
        var comps = URLComponents()
        comps.queryItems = body.map { URLQueryItem(name: $0.key, value: "\($0.value)") }
        request.httpBody = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ProviderRequestError.network
        }
        guard let json = parseJSON(data) else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(120) ?? ""
            throw ProviderRequestError.decoding(String(snippet))
        }
        return json
    }

    /// 兼容纯 JSON 与 JSONP（`callback({...})`）两种响应；QQ 部分老接口会前置 `while(1);` 防护前缀

    func parseJSON(_ data: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("while(1);") {
            text = String(text.dropFirst("while(1);".count))
        }
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return nil }
        let slice = text[start...end]
        return try? JSONSerialization.jsonObject(with: Data(slice.utf8)) as? [String: Any]
    }

    func operation(_ module: String, _ method: String, _ param: [String: Any]) async throws -> [String: Any] {
        let auth = currentAuth
        let json = try await musicu(["comm": ["ct": 24, "cv": 0, "uin": Int(auth.uin) ?? 0, "g_tk": auth.gtk, "platform": "yqq"],
            "req_1": ["module": module, "method": method, "param": param]], cookie: auth.cookieHeader, timeout: 20)
        guard let block = json["req_1"] as? [String: Any], let data = block["data"] as? [String: Any] else { throw ProviderRequestError.decoding("Missing operation response") }
        let codes = [json["code"], block["code"], data["retCode"]].compactMap { Int(Self.text($0)) }
        if let code = codes.first(where: { $0 != 0 }) { throw ProviderRequestError.unknown("QQ 音乐操作失败（\(code)），请检查登录状态后重试") }
        return data
    }

    func collectionOperation(_ module: String, _ method: String, _ params: [String: Any],
                                     credential: QQMusicCollectionCredential) async throws -> [String: Any] {
        guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
        do {
            let data = try await collections.call(module, method, params, credential: credential) {
                self.currentAuth.collectionCredential?.matchesLogin(credential) == true
            }
            guard currentAuth.collectionCredential?.matchesLogin(credential) == true else { throw CancellationError() }
            return data
        } catch QQMusicSessionError.expired {
            // The key expired while the app was running; renew it once and repeat the request.
            let renewed = try await renewedCredential(after: credential)
            let data = try await collections.call(module, method, params, credential: renewed) {
                self.currentAuth.collectionCredential?.matchesLogin(renewed) == true
            }
            guard currentAuth.collectionCredential?.matchesLogin(renewed) == true else { throw CancellationError() }
            return data
        }
    }
}
