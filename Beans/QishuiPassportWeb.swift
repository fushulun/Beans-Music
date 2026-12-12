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
              let scanURL = Self.scanLoginURL(rawScanURL) else {
            throw QishuiError.message("汽水二维码缺少有效的登录地址")
        }
        let expiresAt = Self.qrExpiration(payload["expire_time"])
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
            "token": token,
            "need_logo": "false",
            "need_short_url": "false",
            "is_frontier": "true",
            "is_new_login": "1",
            "next": "https://api.qishui.com",
        ]
        var response = try await send(path: "/passport/web/check_qrconnect/", form: form, cookie: Self.cookieHeader(flow.cookies))
        var data = response.body["data"] as? [String: Any] ?? response.body
        var code = Self.integer(data["error_code"] ?? response.body["error_code"] ?? response.body["status_code"])
        if code == 2046 {
            flow.cookies.merge(Self.cookieDictionary(response.cookieHeader)) { _, new in new }
            flow.expiresAt = Date().addingTimeInterval(600)
            self.flow = flow
            var decision = response.body.merging(data) { _, new in new }
            decision["data"] = nil
            decision["verify_portrait_id"] = decision["verify_portrait_id"] ?? Self.portraitID()
            let general = [
                "device_id": Self.deviceID(), "install_id": Self.installID(),
                "did": Self.deviceID(), "iid": Self.installID(),
                "device_platform": "PC", "version_code": "3.5.2",
            ]
            if Self.string(decision["verify_from"]) == "verify_center" {
                var payload = decision
                payload["aid"] = aid
                payload["is_login"] = nil
                for (key, value) in general { payload[key] = value }
                let expanded = try await send(
                    path: "/passport/safe/pack_verify_ways_data/",
                    query: ["aid": aid],
                    form: try Self.verificationParameters(payload, protectingIdentity: false),
                    cookie: Self.cookieHeader(flow.cookies)
                )
                decision.merge(expanded.body["data"] as? [String: Any] ?? expanded.body) { _, new in new }
            }
            let business = try Self.verificationParameters(decision["biz_params"])
            guard let transport else { throw QishuiPassportError.initialization }
            verificationWebView = transport.verificationView
            defer { verificationWebView = nil }
            do {
                try await transport.verify(decision, generalParameters: general)
            } catch {
                cancelLogin()
                throw error
            }
            var retryForm = form
            retryForm.merge(business) { old, _ in old }
            response = try await send(path: "/passport/web/check_qrconnect/",
                                      query: ["isResend": "true"],
                                      form: retryForm,
                                      cookie: Self.cookieHeader(flow.cookies),
                                      validatesBusiness: false)
            data = response.body["data"] as? [String: Any] ?? response.body
            code = Self.integer(data["error_code"] ?? response.body["error_code"] ?? response.body["status_code"])
        }
        flow.cookies.merge(Self.cookieDictionary(response.cookieHeader)) { _, new in new }
        flow.cookies.merge(Self.cookieDictionary(Self.string(data["session_cookie"]))) { _, new in new }
        let status = (Self.string(data["status"] ?? data["qr_status"] ?? response.body["status"]) ?? "").lowercased()
        flow.scanned = flow.scanned || ["1", "scanned", "scaned", "confirmed", "3", "success", "confirm"].contains(status)
        self.flow = flow

        if ["expired", "cancelled", "canceled", "timeout", "-1"].contains(status) || [2, 10001].contains(code) {
            return .expired
        }
        if code != 0 {
            if code == 7 || code == 2156 || (code == 1049 && flow.scanned) {
                flow.transientFailures += 1
                if flow.transientFailures <= 3 {
                    flow.nextPollAt = Date().addingTimeInterval(5)
                    self.flow = flow
                    return .waiting
                }
            }
            throw Self.loginError(code: code, message: Self.string(data["description"] ?? data["status_msg"] ?? data["error_description"]))
        }
        flow.transientFailures = 0
        flow.nextPollAt = .distantPast
        self.flow = flow
        switch status {
        case "new", "unscanned", "":
            return .waiting
        case "1", "scanned", "scaned":
            return .scanned
        case "confirmed", "3", "success", "confirm":
            // 确认可能早于 sessionid 下发，继续轮询同一二维码，不保存未验证账号。
            let session = Self.accountCookies(flow.cookies)
            guard session["sessionid"] != nil || session["sessionid_ss"] != nil else { return .scanned }
            BeansLogger.shared.log("汽水扫码已确认，账号会话已接收", level: .info)
            return .confirmed
        default:
            throw QishuiPassportError.invalidResponse
        }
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
        let traceID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        var parameters = [
            "aid": aid,
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "language": "zh",
            "account_sdk_source": "web",
            "p_js_v": "2.4.13",
            "p_js_t": "pro",
            "p_zt": "3.3.5",
            "p_ver": "1.0.29",
            "p_bd": "1.0.0.41",
            "is_from_iesaccountsaas": "1",
            "request_host": "app%3A%2F%2Fresources",
            "is_new_login": "1",
            "device_platform": "PC",
            "version_code": "3.5.2",
            "device_id": Self.deviceID(),
            "did": Self.deviceID(),
            "install_id": Self.installID(),
            "iid": Self.installID(),
            "biz_trace_id": traceID,
        ]
        for (key, value) in query { parameters[key] = value }
        guard var components = URLComponents(string: "https://api.qishui.com" + path) else {
            throw URLError(.badURL)
        }
        components.percentEncodedQuery = Self.percentEncodedQuery(parameters)
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("app://resources/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/javascript", forHTTPHeaderField: "Accept")
        request.setValue(Self.portraitID(), forHTTPHeaderField: "X-Tt-Passport-Verify-Portrait")
        request.setValue(traceID, forHTTPHeaderField: "X-Tt-Passport-Trace-Id")
        let trace = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        request.setValue("00-\(trace)-\(trace.prefix(16))-01", forHTTPHeaderField: "X-Tt-Trace-Id")
        if form != nil { request.httpMethod = "POST" }
        if let form {
            let body = Self.percentEncodedQuery(form).replacingOccurrences(of: "+", with: "%2B")
            request.httpBody = Data(body.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(Data(body.utf8).md5Hex().uppercased(), forHTTPHeaderField: "X-Ss-Stub")
        }
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let response = try await transport.send(request)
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

    /// biz_params 可能是字典、JSON 字符串或 URL 表单字符串。保留复杂值，并阻止
    /// 验证组件覆盖 token、账号会话和设备身份。
    private static func verificationParameters(_ input: Any?, protectingIdentity: Bool = true) throws -> [String: String] {
        guard let input else { return [:] }
        let object: [String: Any]
        if let values = input as? [String: Any] {
            object = values
        } else if let text = input as? String {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
            if let data = text.data(using: .utf8),
               let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                object = values
            } else {
                guard text.contains("="), !text.trimmingCharacters(in: .whitespaces).hasPrefix("{"),
                      let items = URLComponents(string: "https://api.qishui.com/?" + text)?.queryItems,
                      !items.isEmpty else { throw QishuiPassportError.invalidResponse }
                object = items.reduce(into: [:]) { $0[$1.name] = $1.value ?? "" }
            }
        } else {
            throw QishuiPassportError.invalidResponse
        }
        let protected: Set<String> = [
            "token", "aid", "cookie", "sessionid", "sessionid_ss", "next",
            "device_id", "did", "install_id", "iid", "mstoken", "account_sdk_source_info",
        ]
        return try object.reduce(into: [:]) { result, entry in
            if protectingIdentity && protected.contains(entry.key.lowercased()) { return }
            if JSONSerialization.isValidJSONObject(entry.value) {
                result[entry.key] = String(decoding: try JSONSerialization.data(withJSONObject: entry.value), as: UTF8.self)
            } else {
                result[entry.key] = string(entry.value) ?? ""
            }
        }
    }

    // MARK: - Identity and helpers

    private static func persistedDigits(key: String, count: Int) -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: key), saved.count == count,
           saved.allSatisfy(\.isNumber) { return saved }
        let range: ClosedRange<UInt64> = count == 16
            ? 1_000_000_000_000_000...9_999_999_999_999_999
            : 100_000_000_000_000...999_999_999_999_999
        let value = String(UInt64.random(in: range))
        defaults.set(value, forKey: key)
        return value
    }

    private static func deviceID() -> String { persistedDigits(key: "beans.qishui.passport.deviceID", count: 16) }
    private static func installID() -> String { persistedDigits(key: "beans.qishui.passport.iid", count: 15) }

    private static func portraitID() -> String {
        let key = "beans.qishui.passport.portraitID"
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: key), saved.hasSuffix(".login"),
           UUID(uuidString: String(saved.dropLast(6))) != nil { return saved }
        let value = UUID().uuidString.lowercased() + ".login"
        defaults.set(value, forKey: key)
        return value
    }

    private func restoreIdentity() {
        _ = Self.deviceID()
        _ = Self.installID()
        _ = Self.portraitID()
    }

    private static func qrExpiration(_ value: Any?, now: Date = Date()) -> Date {
        let expiry = number(value, fallback: 0)
        if expiry > 1_000_000_000 { return Date(timeIntervalSince1970: expiry) }
        return now.addingTimeInterval(expiry > 0 ? min(expiry, 600) : 180)
    }

    private static func scanLoginURL(_ text: String) -> URL? {
        guard let source = URLComponents(string: text), source.scheme == "https",
              source.host == "bff-pc.qishui.com",
              let token = source.queryItems?.first(where: { $0.name == "token" })?.value,
              !token.isEmpty else { return nil }
        var destination = URLComponents()
        destination.scheme = "https"
        destination.host = "bff-pc.qishui.com"
        destination.path = "/light/invoke/scan_login"
        destination.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "os", value: "Windows"),
            URLQueryItem(name: "computer_name", value: "Beans Music"),
        ]
        destination.percentEncodedQuery = destination.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return destination.url
    }

    private static func percentEncodedQuery(_ fields: [String: String]) -> String {
        var components = URLComponents()
        components.queryItems = fields.keys.sorted().map { URLQueryItem(name: $0, value: fields[$0]) }
        return components.percentEncodedQuery ?? ""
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

    private static func cookieHeader(_ cookies: [String: String]) -> String {
        cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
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
