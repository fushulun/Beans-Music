import Foundation

/// 汽水音乐账号资料（来自 /luna/pc/me）
struct QishuiUserProfile: Equatable {
    let uid: String
    let nickname: String
    let avatarURL: String?
    let vipBadge: String?
}

enum QishuiError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 汽水音乐接口客户端。
///
/// 只做登录相关的最小闭环：
/// - `/luna/pc/me`：拿账号 + 会员标识，兼做登录态校验
/// - `sso.douyin.com`：抖音 passport 扫码登录（汽水与抖音共用一套 passport）
///
/// 播放 / 搜索链路需要 X-Argus、X-Gorgon 这类设备签名，本客户端不碰，
/// 调用方要扩展时把请求头留好即可（`pcHeaders` / `pcQuery`）。
final class QishuiMusicAPI {
    static let shared = QishuiMusicAPI()

    /// 扫码门票：二维码图（服务端直出 base64 PNG）或二维码内容链接
    struct QRLogin: Equatable {
        let token: String
        let imageData: Data?
        let scanURL: String
    }

    enum QRState: Equatable {
        case waiting
        case scanned
        case expired
        case success(String)   // 昵称
        case error(String)
    }

    private let apiBase = "https://api.qishui.com"
    private let passportBase = "https://sso.douyin.com"
    private let nextPage = "https://www.douyin.com/"
    /// PC 端 App 的 UA，汽水接口按它分发数据格式
    private let pcUA = "LunaPC/3.4.0(388267242)"
    private let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    private let aid = "386088"

    private let deviceKey = "beans.qishui.deviceID.v1"
    private let iidKey = "beans.qishui.iid.v1"

    private let session: URLSession
    /// 扫码收 Cookie 用：跟随跳转，命中共享 Cookie 存储
    private let redirectSession: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)

        let redirectConfig = URLSessionConfiguration.default
        redirectConfig.timeoutIntervalForRequest = 15
        redirectConfig.httpShouldSetCookies = true
        redirectConfig.httpCookieAcceptPolicy = .always
        redirectSession = URLSession(configuration: redirectConfig)
    }

    // MARK: - 设备指纹（接口要求的 device_id / iid / fp）

    private var deviceID: String {
        if let saved = UserDefaults.standard.string(forKey: deviceKey), !saved.isEmpty { return saved }
        let fresh = String(Int64.random(in: 1_000_000_000_000_000_000...9_000_000_000_000_000_000))
        UserDefaults.standard.set(fresh, forKey: deviceKey)
        return fresh
    }

    private var iid: String {
        if let saved = UserDefaults.standard.string(forKey: iidKey), !saved.isEmpty { return saved }
        let fresh = String(Int64.random(in: 1_000_000_000_000_000_000...9_000_000_000_000_000_000))
        UserDefaults.standard.set(fresh, forKey: iidKey)
        return fresh
    }

    private func pcQuery() -> [(String, String)] {
        [
            ("aid", aid),
            ("app_name", "luna_pc"),
            ("device_platform", "windows"),
            ("device_type", "Windows"),
            ("version_name", "3.4.0"),
            ("version_code", "30040000"),
            ("build_mode", "master"),
            ("channel", "official"),
            ("region", "cn"),
            ("geo_region", "cn"),
            ("os_region", "cn"),
            ("tz_name", "Asia/Shanghai"),
            ("device_id", deviceID),
            ("iid", iid),
            ("fp", deviceID),
        ]
    }

    private func pcHeaders(cookieHeader: String) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": pcUA,
            "Accept": "application/json",
            "Content-Type": "application/json; charset=utf-8",
            "X-Luna-Background-Type": "foreground",
            "X-Luna-Is-Background-Req": "0",
            "X-Luna-Is-Local-User": "1",
            "Referer": nextPage,
            "Origin": "https://www.douyin.com",
        ]
        if !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return headers
    }

    // MARK: - 账号资料 / 登录态校验

    /// 用给定 Cookie 调 /luna/pc/me。返回 nil 表示接口没认这份登录态或网络不可达。
    func validate(cookies: [String: String]) async -> QishuiUserProfile? {
        guard let cookieHeader = Self.cookieHeader(from: cookies) else { return nil }

        var comps = URLComponents(string: apiBase + "/luna/pc/me")
        comps?.queryItems = pcQuery().map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in pcHeaders(cookieHeader: cookieHeader) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return Self.parseProfile(json, fallbackCookies: cookies)
        } catch {
            return nil
        }
    }

    /// 登录后刷新昵称、头像、会员标识；失败静默，保留 Cookie 登录态。
    func refreshProfile() async {
        let auth = QishuiMusicAuth.shared
        guard !auth.cookies.isEmpty else { return }
        guard let profile = await validate(cookies: auth.cookies) else { return }
        auth.updateProfile(
            nickname: profile.nickname,
            avatar: profile.avatarURL,
            uid: profile.uid,
            vipBadge: profile.vipBadge ?? ""
        )
    }

    // MARK: - 抖音 passport 扫码登录

    func fetchQRCode() async throws -> QRLogin {
        var comps = URLComponents(string: passportBase + "/get_qrcode/")
        comps?.queryItems = [
            URLQueryItem(name: "aid", value: "6383"),
            URLQueryItem(name: "next", value: nextPage),
            URLQueryItem(name: "service", value: nextPage),
            URLQueryItem(name: "need_logo", value: "false"),
            URLQueryItem(name: "need_short_url", value: "true"),
            URLQueryItem(name: "platform", value: "web"),
        ]
        guard let url = comps?.url else { throw QishuiError.message("二维码地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        let (data, response) = try await redirectSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw QishuiError.message("二维码接口返回异常")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            throw QishuiError.message("二维码数据解析失败")
        }

        let token = Self.stringValue(Self.deepFind(json, keys: ["token", "qrcode_token", "key"]))
        var imageData: Data?
        if let raw = Self.deepFind(json, keys: ["qrcode", "qrcode_image", "image"]) as? String {
            imageData = Self.decodeBase64Image(raw)
        }
        let scanURL = Self.stringValue(Self.deepFind(json, keys: ["qrcode_index_url", "login_url", "scan_url"]))
        guard !token.isEmpty, imageData != nil || !scanURL.isEmpty else {
            throw QishuiError.message("二维码生成失败，请改用网页登录或粘贴 Cookie")
        }
        return QRLogin(token: token, imageData: imageData, scanURL: scanURL)
    }

    func pollQR(token: String) async throws -> QRState {
        var comps = URLComponents(string: passportBase + "/check_qrconnect/")
        comps?.queryItems = [
            URLQueryItem(name: "aid", value: "6383"),
            URLQueryItem(name: "next", value: nextPage),
            URLQueryItem(name: "service", value: nextPage),
            URLQueryItem(name: "token", value: token),
        ]
        guard let url = comps?.url else { return .error("轮询地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")

        let (data, response) = try await redirectSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return .waiting
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return .waiting }

        let status = Self.intValue(Self.deepFind(json, keys: ["status", "qr_status", "state"]))
        let redirect = Self.stringValue(Self.deepFind(json, keys: ["redirect_url", "redirect"]))

        if status == 4 {
            return .expired
        }
        // 5 = 已确认；3 在部分版本里带 redirect_url 直接放行
        if status == 5 || (status == 3 && !redirect.isEmpty) {
            do {
                let nickname = try await completeQRLogin(redirectURL: redirect)
                return .success(nickname)
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if status == 2 || status == 3 {
            return .scanned
        }
        return .waiting
    }

    /// 扫码确认后跟着 passport 的跳转走一遍，sessionid 就在 Set-Cookie 里。
    /// 有些版本确认时轮询响应自己就带 Set-Cookie，所以 redirect 为空也继续收。
    private func completeQRLogin(redirectURL: String) async throws -> String {
        if let url = URL(string: redirectURL) {
            var request = URLRequest(url: url)
            request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
            _ = try? await redirectSession.data(for: request)
        }

        let harvested = Self.harvestPassportCookies()
        guard !harvested.isEmpty else {
            throw QishuiError.message("扫码已确认，但没有取到登录 Cookie，请改用网页登录")
        }

        let profile = await validate(cookies: harvested)
        QishuiMusicAuth.shared.importCookies(
            harvested,
            nickname: profile?.nickname,
            uid: profile?.uid
        )
        Self.clearPassportCookies()
        let nickname = profile?.nickname ?? QishuiMusicAuth.shared.nickname
        return nickname.isEmpty ? "汽水音乐用户" : nickname
    }

    // MARK: - Cookie 工具

    private static func cookieHeader(from cookies: [String: String]) -> String? {
        let pairs = cookies
            .filter { !$0.key.isEmpty && !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { $0.key + "=" + $0.value }
        guard !pairs.isEmpty else { return nil }
        return pairs.joined(separator: "; ")
    }

    /// 只收抖音 / 汽水域的 Cookie，避免污染网易云、QQ 音乐那边还留在共享存储里的会话。
    private static func harvestPassportCookies() -> [String: String] {
        var dict: [String: String] = [:]
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            let domain = cookie.domain.lowercased()
            guard domain.contains("douyin.com") || domain.contains("qishui.com") else { continue }
            guard !cookie.name.isEmpty, !cookie.value.isEmpty else { continue }
            dict[cookie.name] = cookie.value
        }
        return dict
    }

    private static func clearPassportCookies() {
        for cookie in HTTPCookieStorage.shared.cookies ?? []
        where cookie.domain.lowercased().contains("douyin.com") || cookie.domain.lowercased().contains("qishui.com") {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }

    private static func decodeBase64Image(_ raw: String) -> Data? {
        var text = raw
        if let range = text.range(of: "base64,") {
            text = String(text[range.upperBound...])
        }
        text = text.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        return Data(base64Encoded: text)
    }

    // MARK: - JSON 宽容解析

    /// 汽水接口字段名在不同版本间会漂，这里按 key 名递归找第一个命中。
    private static func deepFind(_ root: Any, keys: [String], maxDepth: Int = 6) -> Any? {
        var queue: [(Any, Int)] = [(root, 0)]
        var cursor = 0
        while cursor < queue.count {
            let (value, depth) = queue[cursor]
            cursor += 1
            if depth > maxDepth { continue }
            if let dict = value as? [String: Any] {
                for key in keys {
                    if let hit = dict[key], !(hit is NSNull) { return hit }
                }
                for (_, child) in dict { queue.append((child, depth + 1)) }
            } else if let array = value as? [Any] {
                for child in array { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String {
        switch raw {
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        case let dict as [String: Any]:
            for key in ["url_list", "urls", "url", "uri"] {
                if let hit = dict[key] {
                    let value = stringValue(hit)
                    if !value.isEmpty { return value }
                }
            }
            return ""
        case let array as [Any]:
            for item in array {
                let value = stringValue(item)
                if !value.isEmpty { return value }
            }
            return ""
        default:
            return ""
        }
    }

    private static func intValue(_ raw: Any?) -> Int {
        switch raw {
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text) ?? 0
        case let flag as Bool: return flag ? 1 : 0
        default: return 0
        }
    }

    private static func parseProfile(_ json: Any, fallbackCookies: [String: String]) -> QishuiUserProfile? {
        let nickname = stringValue(deepFind(json, keys: ["nickname", "nick_name", "user_name", "display_name"]))
        let uidRaw = stringValue(deepFind(json, keys: ["user_id", "uid", "uid_str", "sec_uid"]))
        let avatar = stringValue(deepFind(json, keys: ["avatar_large", "avatar_medium", "avatar_thumb", "avatar_url", "avatar_uri", "avatar"]))
        let vipType = intValue(deepFind(json, keys: ["vip_type", "vipType", "vip_level"]))
        let isVip = (deepFind(json, keys: ["is_vip", "is_vip_user", "vip"]) as? Bool) ?? false
        let svip = (deepFind(json, keys: ["is_svip", "svip"]) as? Bool) ?? false

        var badge: String?
        if svip {
            badge = "SVIP"
        } else if isVip || vipType > 0 {
            badge = vipType >= 2 ? "SVIP" : "VIP"
        }

        let uid = uidRaw.isEmpty ? QishuiMusicAuth.accountID(from: fallbackCookies) : uidRaw
        guard !nickname.isEmpty || !uid.isEmpty else { return nil }

        return QishuiUserProfile(
            uid: uid,
            nickname: nickname,
            avatarURL: avatar.isEmpty ? nil : avatar,
            vipBadge: badge
        )
    }
}
