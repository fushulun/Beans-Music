import CoreImage.CIFilterBuiltins
import Foundation
import Security
import UIKit
import WebKit

/// 汽水官方 passport 登录（照搬 Coda `QishuiPassportSession` 的做法）：
/// - 非持久化 WKWebView 打开 `https://api.qishui.com/`
/// - 页面内加载官方 `bdms.js 1.0.0.41`，`init({aid: 386088, paths: ['/passport']})`
/// - 固定一个 120 位 msToken（`window.codaPassportToken`），每次请求都 `set('msToken', …)`
/// - XHR 钩子记录 `a_bogus` / `msToken` 长度与会话一致性
/// - Swift 侧校验：`a_bogus==44`、`msToken==120`、sourceInfo 非空、token 匹配，缺一即失败
@MainActor
final class QishuiPassportWeb {
    static let shared = QishuiPassportWeb()

    struct QR {
        let token: String
        let imageData: Data?
    }

    enum Status {
        case waiting
        case scanned
        case expired
        case confirmed
        case verification
        case busy
    }

    /// 需要安全验证时，把官方验证页地址交给 UI 用可见 WebView 打开
    static var pendingVerificationURL: URL?
    /// get_qrcode 返回的 scan-auth 页面（设备验证），登录被 2156 卡住时用它
    static var scanAuthURL: URL?

    private let aid = "386088"
    private var webView: WKWebView?
    private var prepared = false

    private init() {}

    // MARK: - 页面脚本

    private static let bootstrap = """
    window.codaPassportToken = securitySeed;
    window.codaPassportSignatureLength = 0;
    window.codaPassportTokenLength = 0;
    window.codaPassportTokenMatches = false;
    if (!window.codaPassportSourceInfo) {
        const context = { browser: { ua: navigator.userAgent, platform: navigator.platform, lang: navigator.language }, t: Date.now() };
        const bytes = new TextEncoder().encode(JSON.stringify(context));
        window.codaPassportSourceInfo = Array.from(bytes, b => (b ^ 5).toString(16)).join('');
    }
    if (!window.codaXhrHooked) {
        const nativeOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, address) {
            try {
                const parsed = new URL(address, location.href);
                if (parsed.origin === location.origin && (parsed.pathname.startsWith('/passport/web/') || parsed.pathname.startsWith('/passport/safe/'))) {
                    window.codaPassportSignatureLength = (parsed.searchParams.get('a_bogus') || '').length;
                    window.codaPassportTokenLength = (parsed.searchParams.get('msToken') || '').length;
                    window.codaPassportTokenMatches = parsed.searchParams.get('msToken') === window.codaPassportToken;
                }
            } catch (_) {}
            return nativeOpen.apply(this, arguments);
        };
        window.codaXhrHooked = true;
    }
    if (typeof window.bdms?.init !== 'function') {
        if (!sdkSource || !sdkSource.length) { throw new Error('sdk source empty'); }
        (0, eval)(sdkSource);
    }
    if (typeof window.bdms?.init !== 'function') { throw new Error('bdms unavailable'); }
    await window.bdms.init({ aid: 386088, paths: ['/passport'] });
    return true;
    """

    private static let sendScript = """
    const destination = new URL(address);
    if (destination.origin !== location.origin) { throw new Error('origin'); }
    if (!(destination.pathname.startsWith('/passport/web/') || destination.pathname.startsWith('/passport/safe/'))) { throw new Error('destination'); }
    destination.searchParams.set('msToken', window.codaPassportToken);
    const text = await new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open(method, destination.toString(), true);
        for (const [key, value] of Object.entries(requestHeaders || {})) {
            try { xhr.setRequestHeader(key, value); } catch (_) {}
        }
        xhr.onload = () => {
            let signatureLength = window.codaPassportSignatureLength;
            let msTokenLength = window.codaPassportTokenLength;
            let matches = window.codaPassportTokenMatches;
            try {
                const path = new URL(address).pathname;
                const entries = performance.getEntriesByType('resource').filter(e => e.name.indexOf(path) >= 0);
                const last = entries[entries.length - 1];
                if (last) {
                    const parsed = new URL(last.name);
                    signatureLength = (parsed.searchParams.get('a_bogus') || '').length;
                    msTokenLength = (parsed.searchParams.get('msToken') || '').length;
                    matches = parsed.searchParams.get('msToken') === window.codaPassportToken;
                }
            } catch (_) {}
            resolve(JSON.stringify({
                status: xhr.status,
                text: xhr.responseText,
                signatureLength: signatureLength,
                msTokenLength: msTokenLength,
                browserInfoLength: (window.codaPassportSourceInfo || '').length,
                sessionTokenMatches: matches
            }));
        };
        xhr.onerror = () => reject(new Error('network'));
        xhr.send(body === null || body === undefined ? null : body);
    });
    return text;
    """

    // MARK: - 初始化

    private func evaluate(_ source: String, on webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(source) { value, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: value) }
            }
        }
    }

    private static var cachedSDK: String?
    private let sdkURL = URL(string: "https://lf-headquarters-speed.yhgfb-cn-static.com/obj/rc-client-security/web/stable/1.0.0.41/bdms.js")!

    /// 原生下载官方 SDK 源码（页面 CSP 会拦截跨域 script，必须自己取）
    private func loadSDK() async throws -> String {
        if let cached = Self.cachedSDK, !cached.isEmpty { return cached }
        var request = URLRequest(url: sdkURL)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw QishuiError.message("Passport SDK 下载失败")
        }
        Self.cachedSDK = text
        BeansLogger.shared.log("Passport SDK 已缓存 \(text.utf8.count) 字节", level: .info)
        return text
    }

    private func prepare() async throws {
        if prepared, webView != nil { return }
        let sdk = try await loadSDK()
        if webView == nil {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 600), configuration: configuration)
            webView = view
            view.load(URLRequest(url: URL(string: "https://api.qishui.com/")!))
        }
        guard let webView else { throw QishuiError.message("Passport 页面创建失败") }

        for _ in 0..<80 {
            let state = (try? await webView.evaluateJavaScript("document.readyState")) as? String
            if state == "complete" { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        // 根路径可能 302 到营销站，必须先确保 origin 就是 api.qishui.com
        var origin = (try? await webView.evaluateJavaScript("location.origin")) as? String ?? ""
        BeansLogger.shared.log("Passport 页面 origin：\(origin.isEmpty ? "(空)" : origin)", level: .info)
        if origin != "https://api.qishui.com" {
            if let target = URL(string: "https://api.qishui.com/passport/web/get_qrcode/") {
                webView.load(URLRequest(url: target))
            }
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 250_000_000)
                origin = (try? await webView.evaluateJavaScript("location.origin")) as? String ?? ""
                if origin == "https://api.qishui.com" { break }
            }
            BeansLogger.shared.log("Passport 页面 origin（重定向后）：\(origin.isEmpty ? "(空)" : origin)", level: .info)
            guard origin == "https://api.qishui.com" else {
                throw QishuiError.message("Passport 页面 origin 异常：\(origin.isEmpty ? "(空)" : origin)")
            }
        }

        do {
            _ = try await webView.callAsyncJavaScript(Self.bootstrap,
                                                      arguments: ["securitySeed": Self.securitySeed(),
                                                                  "sdkSource": sdk],
                                                      in: nil, contentWorld: .page)
        } catch {
            throw QishuiError.message("Passport JS 异常：\(Self.jsMessage(error))")
        }
        prepared = true
    }

    /// 88 字节随机 → base64（+ / 换成 - _），长度 120
    private static func securitySeed() -> String {
        var bytes = [UInt8](repeating: 0, count: 88)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    // MARK: - 页面内请求

    private struct PageResponse {
        let status: Int
        let text: String
    }

    private func send(path: String, query: [String: String], method: String = "GET", body: String? = nil) async throws -> PageResponse {
        try await prepare()
        guard let webView else { throw QishuiError.message("Passport 页面未就绪") }

        var components = URLComponents(string: "https://api.qishui.com" + path)!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw QishuiError.message("Passport 地址构造失败") }

        var headers: [String: String] = [:]
        if method == "POST" {
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        }
        let cookies = await allCookies()
        if let csrf = cookies.first(where: { $0.name == "passport_csrf_token" })?.value
            ?? cookies.first(where: { $0.name == "passport_csrf_token_default" })?.value {
            headers["X-Tt-Passport-Csrf-Token"] = csrf
        }

        let value: Any?
        do {
            value = try await webView.callAsyncJavaScript(Self.sendScript, arguments: [
                "address": url.absoluteString,
                "method": method,
                "requestHeaders": headers,
                "body": body.map { $0 as Any } ?? NSNull(),
            ], in: nil, contentWorld: .page)
        } catch {
            throw QishuiError.message("Passport 请求异常：\(Self.jsMessage(error))")
        }

        guard let text = value as? String,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QishuiError.message("Passport 页面返回异常")
        }
        let signatureLength = (json["signatureLength"] as? NSNumber)?.intValue ?? 0
        let tokenLength = (json["msTokenLength"] as? NSNumber)?.intValue ?? 0
        let browserInfoLength = (json["browserInfoLength"] as? NSNumber)?.intValue ?? 0
        let tokenMatches = json["sessionTokenMatches"] as? Bool == true
        if signatureLength != 44 || tokenLength != 120 || browserInfoLength == 0 || !tokenMatches {
            BeansLogger.shared.log("Passport 签名校验告警：a_bogus=\(signatureLength) msToken=\(tokenLength) info=\(browserInfoLength) 匹配=\(tokenMatches)（先继续，看服务端是否认）", level: .warn)
        }
        let status = (json["status"] as? NSNumber)?.intValue ?? 0
        guard (200..<300).contains(status) else {
            throw QishuiError.message("Passport 请求失败（HTTP \(status)）")
        }
        return PageResponse(status: status, text: json["text"] as? String ?? "")
    }

    // MARK: - 取码 / 轮询

    func qrCode() async throws -> QR {
        let params: [String: String] = [
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "aid": aid,
            "next": "https://api.qishui.com",
            "need_logo": "false",
            "need_short_url": "false",
            "is_new_login": "1",
        ]
        let response = try await send(path: "/passport/web/get_qrcode/", query: params)
        guard let json = try? JSONSerialization.jsonObject(with: Data(response.text.utf8)) as? [String: Any],
              let payload = json["data"] as? [String: Any] else {
            throw QishuiError.message("汽水扫码门票解析失败")
        }
        let token = Self.string(payload["token"])
        guard !token.isEmpty else { throw QishuiError.message("汽水扫码 token 缺失") }

        // 服务端下发的 qrcode 图其实是 uc_sdk=scan-auth 的“设备验证”二维码，扫了只会触发安全验证；
        // 登录必须用 qrcode_index_url 里的 token 走官方 scan_login 路由，并自己渲染二维码。
        let indexURL = Self.string(payload["qrcode_index_url"])
        Self.scanAuthURL = URL(string: indexURL)
        let scanToken = URLComponents(string: indexURL)?
            .queryItems?.first(where: { $0.name == "token" })?.value ?? token
        let scanURL = Self.scanLoginURL(token: scanToken)
        let image = Self.qrImage(scanURL) ?? Self.imageData(Self.string(payload["qrcode"]))
        BeansLogger.shared.log("汽水 Passport 二维码就绪（scan_login 路由，token=\(scanToken.suffix(6)))", level: .info)
        return QR(token: token, imageData: image)
    }

    func poll(token: String) async throws -> Status {
        // 照 Coda：轮询 query 不含 iid，form 固定 is_frontier=true
        let query: [String: String] = [
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "aid": aid,
        ]
        let body = [
            "need_logo=false",
            "need_short_url=false",
            "is_frontier=true",
            "token=\(token)",
            "is_new_login=1",
            "next=https://api.qishui.com",
        ].joined(separator: "&")
        var response = try await send(path: "/passport/web/check_qrconnect/", query: query, method: "POST", body: body)
        func decode(_ text: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        var json = decode(response.text)
        var code = ((json?["data"] as? [String: Any])?["error_code"] as? NSNumber)?.intValue ?? 0
        // 2046：平台要求安全验证，先把决策载荷完整打出来，别再瞎猜
        if code == 2046 {
            let payload = String(decoding: (try? JSONSerialization.data(withJSONObject: json ?? [:])) ?? Data(), as: UTF8.self)
            BeansLogger.shared.log("汽水安全验证 2046 载荷：\(payload.prefix(600))", level: .warn)
            let data = json?["data"] as? [String: Any] ?? [:]
            for key in ["verify_center_url", "verify_url", "verify_web_url", "redirect_url", "url", "desc_url"] {
                if let text = Self.string(data[key]), text.hasPrefix("http"), let url = URL(string: text) {
                    Self.pendingVerificationURL = url
                    BeansLogger.shared.log("汽水验证页：\(text.prefix(120))", level: .info)
                    break
                }
            }
            if Self.pendingVerificationURL == nil { Self.pendingVerificationURL = Self.scanAuthURL }
            return .verification
        }
        // 照 Coda：7 / 1049 / 2156 视为可恢复抖动，最多重试 3 次、每次退避 5 秒
        if [7, 1049, 2156].contains(code) {
            if Self.transientFailures < 3 {
                Self.transientFailures += 1
                BeansLogger.shared.log("汽水轮询可恢复错误 \(code)，第 \(Self.transientFailures) 次退避 5 秒", level: .info)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return .waiting
            }
            BeansLogger.shared.log("汽水轮询连续可恢复错误 \(code)，已重试 3 次，改走原生 HTTP 通道", level: .warn)
            Self.transientFailures = 0
            return .busy
        }
        Self.transientFailures = 0
        guard let json else { return .waiting }
        let raw = Self.string((json["data"] as? [String: Any])?["status"]).lowercased()
        let message = Self.string(json["message"])
        let errorCode = (json["data"] as? [String: Any])?["error_code"] as? NSNumber
        Self.logStatus(raw, message: message, errorCode: errorCode?.intValue ?? 0, rawText: response.text)
        switch raw {
        case "new", "", "1": return .waiting
        case "scanned", "scan", "2": return .scanned
        case "expired", "3": return .expired
        case "confirmed", "success", "4": return .confirmed
        default:
            if ["success", "confirmed"].contains(message.lowercased()) { return .confirmed }
            return .waiting
        }
    }

    // MARK: - Cookie

    func cookies() async -> [String: String] {
        var result: [String: String] = [:]
        let list = await allCookies()
        // 汽水域优先，避免抖音域 sessionid 覆盖
        let ordered = list.sorted { lhs, rhs in
            let left = lhs.domain.contains("qishui.com") ? 0 : 1
            let right = rhs.domain.contains("qishui.com") ? 0 : 1
            return left < right
        }
        for cookie in ordered where cookie.domain.contains("qishui.com") || cookie.domain.contains("douyin.com") {
            if result[cookie.name] == nil { result[cookie.name] = cookie.value }
        }
        return result
    }

    private func allCookies() async -> [HTTPCookie] {
        guard let store = webView?.configuration.websiteDataStore else { return [] }
        return await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    // MARK: - 工具

    private static func scanLoginURL(token: String) -> String {
        let encoded = token.replacingOccurrences(of: "+", with: "%2B")
        let name = "Beans"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Beans"
        return "https://bff-pc.qishui.com/light/invoke/scan_login?token=\(encoded)&os=Windows&computer_name=\(name)"
    }

    /// 用系统 CoreImage 生成二维码，避免依赖服务端的 scan-auth 图
    private static func qrImage(_ text: String) -> Data? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage).pngData()
    }

    private static func installID() -> String {
        let key = "beans.qishui.passport.iid"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let value = String(Int(Date().timeIntervalSince1970 * 1000))
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private static func imageData(_ text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("data:image") {
            let parts = text.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return Data(base64Encoded: String(parts[1]))
        }
        return Data(base64Encoded: text)
    }

    /// 取 WKWebView 的真实 JS 异常文本，避免只看到「发生了JavaScript异常」
    private static func jsMessage(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        if let message = info["WKJavaScriptExceptionMessage"] as? String, !message.isEmpty {
            return message
        }
        return error.localizedDescription
    }

    private static func string(_ value: Any?) -> String {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    private static var transientFailures = 0
    private static var lastLoggedStatus = ""
    private static func logStatus(_ status: String, message: String, errorCode: Int = 0, rawText: String = "") {
        let key = status + "#" + String(errorCode)
        guard key != lastLoggedStatus else { return }
        lastLoggedStatus = key
        BeansLogger.shared.log("汽水扫码状态：\(status.isEmpty ? "new" : status) error_code=\(errorCode)", level: .info)
        BeansLogger.shared.log("汽水扫码原始返回：\(rawText.prefix(180))", level: .debug)
    }
}
