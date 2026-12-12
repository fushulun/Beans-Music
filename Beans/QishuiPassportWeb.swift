import Foundation
import WebKit

/// 汽水官方 passport 登录：WKWebView 打开 api.qishui.com，注入官方 bdms.js，
/// 由 SDK 给 `/passport/web/*` 的请求补 `a_bogus`(44) + `msToken`(120)，再收割 Cookie。
///
/// 纯 HTTP 拼参数拿不到这套签名，扫码会永远停在 `new`；这就是必须走 WebKit 的原因。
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
    }

    private let aid = "386088"
    private var webView: WKWebView?
    private var prepared = false

    private init() {}

    // MARK: - 页面与 SDK

    private static let injectScript = """
    if (window.__qishuiBdmsReady) { return true; }
    const src = 'https://lf-headquarters-speed.yhgfb-cn-static.com/obj/rc-client-security/web/stable/1.0.0.41/bdms.js';
    await new Promise((resolve, reject) => {
        const script = document.createElement('script');
        script.src = src;
        script.onload = () => resolve(true);
        script.onerror = () => reject(new Error('bdms load failed'));
        document.head.appendChild(script);
    });
    if (typeof window.bdms?.init !== 'function') { throw new Error('bdms unavailable'); }
    await window.bdms.init({ aid: 386088, paths: ['/passport'] });
    if (!window.__qishuiMsToken) {
        const bytes = new Uint8Array(90);
        crypto.getRandomValues(bytes);
        window.__qishuiMsToken = btoa(String.fromCharCode(...bytes))
            .replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
    }
    window.__qishuiBdmsReady = true;
    return true;
    """

    private static let qrScript = """
    const url = new URL('/passport/web/get_qrcode/', location.origin);
    for (const [key, value] of Object.entries(params)) {
        url.searchParams.set(key, value);
    }
    url.searchParams.set('msToken', window.__qishuiMsToken);
    const response = await fetch(url.toString(), { credentials: 'include', cache: 'no-store' });
    return await response.text();
    """

    private static let pollScript = """
    const url = new URL('/passport/web/check_qrconnect/', location.origin);
    for (const [key, value] of Object.entries(query)) {
        url.searchParams.set(key, value);
    }
    url.searchParams.set('msToken', window.__qishuiMsToken);
    const response = await fetch(url.toString(), {
        method: 'POST',
        credentials: 'include',
        cache: 'no-store',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams(body).toString()
    });
    return await response.text();
    """

    private func prepare() async throws {
        if prepared, webView != nil { return }
        if webView == nil {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: .zero, configuration: configuration)
            webView = view
            view.load(URLRequest(url: URL(string: "https://api.qishui.com/")!))
        }
        guard let webView else { throw QishuiError.message("Passport 页面创建失败") }

        for _ in 0..<60 {
            let state = (try? await callJS("return document.readyState;")) as? String
            if state == "complete", let host = webView.url?.host, host.contains("qishui.com") { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        _ = try await callJS(Self.injectScript)
        prepared = true
    }

    private func callJS(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        guard let webView else { throw QishuiError.message("Passport 页面未就绪") }
        return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }

    // MARK: - 取码 / 轮询

    func qrCode() async throws -> QR {
        try await prepare()
        let params: [String: String] = [
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "aid": aid,
            "iid": Self.installID(),
            "next": "https://api.qishui.com",
            "need_logo": "false",
            "need_short_url": "false",
            "is_new_login": "1",
        ]
        guard let text = try await callJS(Self.qrScript, arguments: ["params": params]) as? String,
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let payload = json["data"] as? [String: Any] else {
            throw QishuiError.message("汽水扫码门票获取失败")
        }
        let token = Self.string(payload["token"])
        guard !token.isEmpty else { throw QishuiError.message("汽水扫码 token 缺失") }
        let image = Self.imageData(Self.string(payload["qrcode"]))
        BeansLogger.shared.log("汽水 Passport 二维码就绪（bdms 已签名）", level: .info)
        return QR(token: token, imageData: image)
    }

    func poll(token: String) async throws -> Status {
        try await prepare()
        let query: [String: String] = [
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "aid": aid,
            "iid": Self.installID(),
        ]
        let body: [String: String] = [
            "need_logo": "false",
            "need_short_url": "false",
            "is_frontier": "false",
            "token": token,
            "is_new_login": "1",
            "next": "https://api.qishui.com",
        ]
        guard let text = try await callJS(Self.pollScript, arguments: ["query": query, "body": body]) as? String,
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return .waiting
        }
        let raw = Self.string((json["data"] as? [String: Any])?["status"]).lowercased()
        let message = Self.string(json["message"])
        Self.logStatus(raw, message: message)
        switch raw {
        case "new", "", "1": return .waiting
        case "scanned", "scan", "2": return .scanned
        case "expired", "3": return .expired
        case "confirmed", "success", "4":
            return .confirmed
        default:
            if ["success", "confirmed"].contains(Self.string(json["message"]).lowercased()) { return .confirmed }
            return .waiting
        }
    }

    // MARK: - Cookie

    func cookies() async -> [String: String] {
        guard let store = webView?.configuration.websiteDataStore else { return [:] }
        let list: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        var result: [String: String] = [:]
        // 汽水域优先，避免抖音域的 sessionid 覆盖
        let ordered = list.sorted { lhs, rhs in
            let leftScore = lhs.domain.contains("qishui.com") ? 0 : 1
            let rightScore = rhs.domain.contains("qishui.com") ? 0 : 1
            return leftScore < rightScore
        }
        for cookie in ordered where cookie.domain.contains("qishui.com") || cookie.domain.contains("douyin.com") {
            if result[cookie.name] == nil { result[cookie.name] = cookie.value }
        }
        return result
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

    private static func string(_ value: Any?) -> String {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    /// 状态只在变化时打日志，避免轮询刷屏；同时留一条 debug 原始状态便于排查
    private static var lastLoggedStatus = ""
    private static func logStatus(_ status: String, message: String) {
        guard status != lastLoggedStatus else { return }
        lastLoggedStatus = status
        BeansLogger.shared.log("汽水扫码状态：\(status.isEmpty ? "new" : status)", level: .info)
        BeansLogger.shared.log("汽水扫码原始返回：status=\(status.isEmpty ? "(空)" : status) message=\(message.isEmpty ? "(空)" : message)", level: .debug)
    }
}
