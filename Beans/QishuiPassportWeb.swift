// SPDX-License-Identifier: AGPL-3.0-or-later
// QR flow adapted from the user-provided Heartbeat-main archive.
import Combine
import Foundation
import WebKit

/// 汽水官方 Passport 扫码登录。每个二维码流程使用独立的 WebKit 会话，
/// 官方 bdms 负责 a_bogus / msToken，Cookie 始终留在官方域名内。
@MainActor
final class QishuiPassportWeb: ObservableObject {
    static let shared = QishuiPassportWeb()

    struct QR {
        let token: String
        let imageData: Data?
        let scanURL: String
        let expiresAt: Date
    }

    enum Status {
        case waiting
        case scanned
        case expired
        case confirmed
    }

    private struct Flow {
        var cookies: [String: String]
        var expiresAt: Date
        var scanned = false
        var transientFailures = 0
        var nextPollAt = Date.distantPast
    }

    @Published private(set) var verificationWebView: WKWebView?

    private let aid = "386088"
    private var transport: QishuiPassportSession?
    private var flow: Flow?

    private init() {}

    func qrCode() async throws -> QR {
        cancelLogin()
        restoreIdentity()
        let response = try await send(path: "/passport/web/get_qrcode/", query: [
            "is_from_ttaccountsdk": "1",
            "next": "https://api.qishui.com",
            "aid": aid,
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "need_logo": "false",
            "need_short_url": "false",
            "is_new_login": "1",
        ], cookie: "")
        let payload = try await validate(response.body, cookie: response.cookieHeader)
        guard let token = Self.string(payload["token"]), !token.isEmpty,
              let rawScanURL = Self.string(payload["qrcode_index_url"]),
              let scanURL = Self.scanLoginURL(rawScanURL, token: token) else {
            throw QishuiError.message("汽水二维码缺少有效的登录地址")
        }
        let expiresAt = Date().addingTimeInterval(Self.number(payload["expire_in"], fallback: 240))
        let cookies = Self.cookieDictionary(response.cookieHeader)
            .merging(Self.cookieDictionary(Self.string(payload["cookie"]))) { _, new in new }
        flow = Flow(cookies: cookies, expiresAt: expiresAt)
        BeansLogger.shared.log("汽水 Passport 二维码已生成", level: .info)
        return QR(token: token,
                  imageData: Self.imageData(Self.string(payload["qrcode"])),
                  scanURL: scanURL.absoluteString,
                  expiresAt: expiresAt)
    }

    func poll(token: String) async throws -> Status {
        guard var flow, Date() >= flow.nextPollAt else { return .waiting }
        if Date() >= flow.expiresAt {
            self.flow = flow
            return .expired
        }
        flow.nextPollAt = Date().addingTimeInterval(flow.scanned ? 1.5 : 2.5)
        self.flow = flow
        let form = [
            "aid": aid,
            "next": "https://api.qishui.com",
            "need_logo": "false",
            "need_short_url": "false",
            "is_frontier": "true",
            "is_new_login": "1",
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "token": token,
        ]
        var response = try await send(path: "/passport/web/check_qrconnect/", form: form, cookie: flow.cookies)
        flow.cookies.merge(Self.cookieDictionary(response.cookieHeader)) { _, new in new }
        if let error = response.body["error"] as? [String: Any],
           Self.integer(error["code"] ?? error["error_code"]) == 2046 {
            flow.expiresAt = max(flow.expiresAt, Date().addingTimeInterval(600))
            self.flow = flow
            let decision = try await validate(response.body, cookie: response.cookieHeader)
            var verification = try await verificationParameters(decision, cookie: response.cookieHeader)
            guard let transport else { throw QishuiPassportError.initialization }
            verificationWebView = transport.verificationView
            defer { verificationWebView = nil }
            do {
                try await transport.verify(verification.parameters)
            } catch {
                cancelLogin()
                throw error
            }
            // 安全组件可能补充或更新业务参数，旧 token/aid 不能被覆盖。
            for (key, value) in form { verification.businessParams[key] = value }
            response = try await send(path: "/passport/web/check_qrconnect/",
                                      query: ["isResend": "1"],
                                      form: verification.businessParams,
                                      cookie: flow.cookies,
                                      validatesBusiness: false)
            flow.cookies.merge(Self.cookieDictionary(response.cookieHeader)) { _, new in new }
        }
        self.flow = flow
        guard let data = response.body["data"] as? [String: Any] else {
            throw QishuiError.message(Self.message(in: response.body))
        }
        if let error = response.body["error"] as? [String: Any] {
            let code = Self.integer(error["code"] ?? error["error_code"])
            if code != 0 && code != 2046 {
                throw Self.loginError(code: code, message: Self.string(error["message"]))
            }
        }
        let code = Self.integer(data["error_code"])
        let status = (Self.string(data["status"]) ?? "").lowercased()
        flow.cookies.merge(Self.cookieDictionary(Self.string(data["session_cookie"]))) { _, new in new }
        self.flow = flow

        if ["expired", "4"].contains(status) || [2, 10001].contains(code) {
            BeansLogger.shared.log("汽水二维码已过期", level: .info)
            return .expired
        }
        if code == 0 && (status == "confirmed" || Self.accountCookies(flow.cookies)["sessionid"] != nil) {
            BeansLogger.shared.log("汽水扫码已确认，账号会话已接收", level: .info)
            return .confirmed
        }
        if ["1", "3", "scanning", "scanned", "processing"].contains(status) {
            flow.scanned = true
            flow.transientFailures = 0
            self.flow = flow
            BeansLogger.shared.log("汽水二维码已扫码，等待手机确认", level: .info)
            return .scanned
        }
        if [7, 1049, 2156].contains(code) {
            flow.transientFailures += 1
            self.flow = flow
            if flow.transientFailures >= 12 {
                throw Self.loginError(code: code, message: Self.string(data["error_description"]))
            }
            return .waiting
        }
        if code != 0 {
            throw Self.loginError(code: code, message: Self.string(data["error_description"]))
        }
        throw QishuiPassportError.invalidResponse
    }

    func cookies() async -> [String: String] {
        Self.accountCookies(flow?.cookies ?? [:])
    }

    func isExpired(token: String) -> Bool {
        guard let flow else { return true }
        return Date() >= flow.expiresAt
    }

    func cancelLogin() {
        verificationWebView = nil
        flow = nil
        transport?.close()
        transport = nil
    }

    func cancelVerification() {
        transport?.cancelVerification()
        verificationWebView = nil
    }

    // MARK: - Passport request

    private func send(path: String,
                      query: [String: String] = [:],
                      form: [String: String]? = nil,
                      cookie: String? = nil,
                      cookieHeader: String? = nil,
                      validatesBusiness: Bool = true) async throws
        -> (body: [String: Any], cookieHeader: String) {
        let cookie = cookie ?? cookieHeader ?? ""
        if transport == nil { transport = QishuiPassportSession() }
        guard let transport else { throw QishuiPassportError.initialization }
        var parameters = [
            "aid": aid,
            "device_platform": "web",
            "channel": "tt_scan_login",
            "language": "zh",
            "webcast_sdk_version": "1450",
            "verifyFp": Self.verifyFP(),
            "fp": Self.verifyFP(),
        ]
        for (key, value) in query { parameters[key] = value }
        guard var components = URLComponents(string: "https://api.qishui.com" + path) else {
            throw URLError(.badURL)
        }
        components.percentEncodedQuery = Self.percentEncodedQuery(parameters)
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("https://api.qishui.com", forHTTPHeaderField: "Referer")
        request.setValue("no-cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        if form != nil { request.httpMethod = "POST" }
        if let form {
            request.httpBody = Data(Self.percentEncodedQuery(form).utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let response = try await transport.send(urlRequest: request)
        return (response.body, response.cookieHeader)
    }

    @discardableResult
    private func validate(_ json: [String: Any], cookie: String) async throws -> [String: Any] {
        let data = json["data"] as? [String: Any] ?? json
        if let error = json["error"] as? [String: Any] {
            let code = Self.integer(error["code"] ?? error["error_code"])
            if code != 0 && code != 2046 {
                throw Self.loginError(code: code, message: Self.string(error["message"]))
            }
        }
        if let error = data["error"] as? [String: Any] {
            let code = Self.integer(error["code"] ?? error["error_code"])
            if code != 0 && code != 2046 {
                throw Self.loginError(code: code, message: Self.string(error["message"]))
            }
        }
        if Self.integer(data["error_code"]) == 2046 { return data }
        if let error = data["error"] as? [String: Any],
           Self.integer(error["code"] ?? error["error_code"]) == 2046 { return data }
        return data
    }

    private struct Verification {
        var parameters: [String: Any]
        var businessParams: [String: String]
    }

    private func verificationParameters(_ decision: [String: Any], cookie: String) async throws -> Verification {
        var parameters = decision
        if Self.string(decision["verify_center_decision_conf"])?.lowercased() == "expand",
           let ticket = Self.string(decision["ticket"]), !ticket.isEmpty {
            let response = try await send(path: "/passport/safe/pack_verify_ways_data/",
                                          query: ["ticket": ticket], cookie: cookie)
            parameters.merge(try await validate(response.body, cookie: response.cookieHeader)) { _, new in new }
        }
        let conf = parameters["verify_center_decision_conf"] as? [String: Any]
        let business = parameters["business_params"] as? [String: Any]
        let verifyWay = business?["verify_way"] as? [String: Any]
        let config = verifyWay?["config"] as? [String: Any]
        let detail = config?["detail"] as? [String: Any]
        let requestURL = conf?["url"] ?? parameters["url"] ?? config?["url"]
        guard let url = QishuiPassportSession.verificationURL(requestURL) else {
            throw QishuiPassportError.verificationUnavailable
        }
        parameters["url"] = url.absoluteString
        var businessParams = Self.stringDictionary(parameters["business_request_params"])
        let confParams = Self.stringDictionary(conf?["business_request_params"])
        for (key, value) in confParams { businessParams[key] = value }
        let type = (Self.string(business?["type"]) ?? Self.string(config?["type"]) ?? "others").lowercased()
        if type == "order" && detail != nil {
            parameters["business_request_params"] = businessParams
        } else {
            let params = detail?["params"] as? [String: Any] ?? [:]
            parameters.merge(params) { _, new in new }
        }
        return Verification(parameters: parameters, businessParams: businessParams)
    }

    // MARK: - Identity and helpers

    private static func persistedID(_ key: String) -> String {
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let value = String(Int.random(in: 1_000_000_000_000...9_000_000_000_000))
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private static func installID() -> String { persistedID("beans.qishui.passport.iid") }
    private static func verifyFP() -> String { "verify_" + persistedID("beans.qishui.passport.verifyFP") }

    private func restoreIdentity() {
        _ = Self.installID()
        _ = Self.verifyFP()
    }

    private static func scanLoginURL(_ text: String, token: String) -> URL? {
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        if scheme == "http" { components.scheme = "https" }
        components.queryItems = [
            URLQueryItem(name: "is_from_ttaccountsdk", value: "1"),
            URLQueryItem(name: "next", value: "https://api.qishui.com"),
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "account_sdk_source", value: "sso"),
            URLQueryItem(name: "account_sdk_version", value: "390150"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "passport_jssdk_version", value: "2.4.13"),
            URLQueryItem(name: "passport_jssdk_type", value: "normal"),
            URLQueryItem(name: "service", value: "https://api.qishui.com"),
            URLQueryItem(name: "source", value: "computer"),
            URLQueryItem(name: "theme", value: "light"),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "hide_header", value: "1"),
            URLQueryItem(name: "hide_source", value: "1"),
            URLQueryItem(name: "hide_bottom_tab", value: "1"),
            URLQueryItem(name: "is_qrcode", value: "1"),
            URLQueryItem(name: "computer_name", value: "Beans Music"),
            URLQueryItem(name: "page_type", value: "2"),
        ]
        return components.url
    }

    private static func percentEncodedQuery(_ fields: [String: String]) -> String {
        var components = URLComponents()
        components.queryItems = fields.keys.sorted().map { URLQueryItem(name: $0, value: fields[$0]) }
        return (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%20")
    }

    private static func stringDictionary(_ value: Any?) -> [String: String] {
        guard let dictionary = value as? [String: Any] else { return [:] }
        return dictionary.reduce(into: [:]) { result, item in
            switch item.value {
            case let text as String: result[item.key] = text
            case let number as NSNumber: result[item.key] = number.stringValue
            default: break
            }
        }
    }

    private static func cookieDictionary(_ text: String?) -> [String: String] {
        guard let text, !text.isEmpty else { return [:] }
        return text.split(separator: ";").reduce(into: [:]) { result, part in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return }
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !value.isEmpty { result[name] = value }
        }
    }

    private static func accountCookies(_ cookies: [String: String]) -> [String: String] {
        let allowed: Set<String> = [
            "sessionid", "sessionid_ss", "sid_guard", "sid_tt", "uid_tt", "uid_tt_ss",
            "ssid_ucp_v1", "sid_ucp_v1", "session_tlb_tag",
            "passport_csrf_token", "passport_csrf_token_default",
        ]
        return cookies.filter { allowed.contains($0.key) && !$0.value.isEmpty }
    }

    private static func imageData(_ text: String?) -> Data? {
        guard var text, !text.isEmpty else { return nil }
        if let range = text.range(of: "base64,") { text = String(text[range.upperBound...]) }
        return Data(base64Encoded: text.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: ""))
    }

    private static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String: return text.isEmpty ? nil : text
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    private static func integer(_ value: Any?) -> Int {
        switch value {
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text) ?? 0
        default: return 0
        }
    }

    private static func number(_ value: Any?, fallback: Double) -> TimeInterval {
        switch value {
        case let number as NSNumber: return max(10, number.doubleValue)
        case let text as String: return max(10, Double(text) ?? fallback)
        default: return fallback
        }
    }

    private static func message(in json: [String: Any]) -> String {
        let data = json["data"] as? [String: Any] ?? json
        return string(data["error_description"])
            ?? string(data["description"])
            ?? string(data["message"])
            ?? string(json["message"])
            ?? "汽水登录服务返回异常"
    }

    private static func loginError(code: Int, message: String?) -> QishuiError {
        switch code {
        case 1102:
            return .message("二维码已失效，请刷新后重新扫码")
        case 1103:
            return .message("当前扫码请求异常，请刷新二维码后重试")
        case 1005, 1006, 1011, 1032:
            return .message(message?.isEmpty == false ? message! : "当前网络触发了汽水风控，请更换网络后重试")
        default:
            return .message(message?.isEmpty == false ? message! : "汽水登录失败（错误码 \(code)）")
        }
    }
}
