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

    /// 扫码门槛：汽水 PC passport 拿到的 sessionid 才是汽水接口认的
    enum QRChannel: Equatable {
        case qishui
        case douyin
    }

    /// 扫码门票：二维码图（服务端直出 base64 PNG）或二维码内容链接
    struct QRLogin: Equatable {
        let token: String
        let imageData: Data?
        let scanURL: String
        var channel: QRChannel = .douyin
        /// 获取二维码时服务端下发的 Cookie，轮询时要原样带回
        var cookies: String = ""
    }

    enum QRState: Equatable {
        case waiting
        case scanned
        case expired
        case success(String)   // 昵称
        case error(String)
    }

    /// 歌单接口参数档位（风控对不同指纹敏感度不同）
    private enum PlaylistRequestMode: String, CaseIterable {
        case signed = "签名"
        case qishuiDefault = "官方默认"
        case minimal = "精简"
        case full = "完整"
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
        guard var url = comps?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        var headers = pcHeaders(cookieHeader: cookieHeader)
        if let signature = await QishuiSigner.shared.sign(url: url.absoluteString, method: "GET",
                                                          headers: headers,
                                                          timestamp: Int64(Date().timeIntervalSince1970 * 1000)) {
            headers["X-Helios"] = signature.helios
            headers["X-Medusa"] = signature.medusa
            var items = comps?.queryItems ?? []
            if let msToken = signature.msToken, !msToken.isEmpty {
                items.append(URLQueryItem(name: "msToken", value: msToken))
            }
            if let aBogus = signature.aBogus, !aBogus.isEmpty {
                items.append(URLQueryItem(name: "a_bogus", value: aBogus))
            }
            comps?.queryItems = items
            if let rebuilt = comps?.url { url = rebuilt; request.url = rebuilt }
        }
        for (key, value) in headers {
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
        guard let profile = await validate(cookies: auth.cookies) else {
            BeansLogger.shared.log("汽水账号校验失败：Cookie 未通过 /luna/pc/me（会话可能不属于汽水或被风控）", level: .warn)
            return
        }
        auth.updateProfile(
            nickname: profile.nickname,
            avatar: profile.avatarURL,
            uid: profile.uid,
            vipBadge: profile.vipBadge ?? ""
        )
    }

    // MARK: - 抖音 passport 扫码登录

    func fetchQRCode() async throws -> QRLogin {
        // 先走汽水 PC passport（aid 386088），拿到的 sessionid 才能过 /luna/pc 的鉴权
        do {
            let qr = try await fetchQishuiQRCode()
            BeansLogger.shared.log("汽水二维码通道：汽水 passport 成功", level: .info)
            return qr
        } catch {
            BeansLogger.shared.log("汽水二维码通道失败：\(error.localizedDescription)，回退抖音通道", level: .warn)
        }
        let qr = try await fetchDouyinQRCode()
        BeansLogger.shared.log("汽水二维码通道：抖音 passport 成功", level: .info)
        return qr
    }

    private func fetchQishuiQRCode() async throws -> QRLogin {
        Self.lastQishuiQRState = ""
        var comps = URLComponents(string: apiBase + "/passport/web/get_qrcode/")
        comps?.queryItems = [
            URLQueryItem(name: "passport_jssdk_version", value: "2.4.13"),
            URLQueryItem(name: "passport_jssdk_type", value: "normal"),
            URLQueryItem(name: "is_from_ttaccountsdk", value: "1"),
            URLQueryItem(name: "aid", value: aid),
            URLQueryItem(name: "iid", value: iid),
            URLQueryItem(name: "next", value: apiBase),
            URLQueryItem(name: "need_logo", value: "false"),
            URLQueryItem(name: "need_short_url", value: "false"),
            URLQueryItem(name: "is_new_login", value: "1"),
        ]
        guard let url = comps?.url else { throw QishuiError.message("汽水二维码地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue(apiBase, forHTTPHeaderField: "Referer")

        let (data, response) = try await redirectSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw QishuiError.message("汽水二维码接口返回异常")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            BeansLogger.shared.log("汽水二维码返回非 JSON：\(text.prefix(80))", level: .error)
            throw QishuiError.message("汽水二维码数据解析失败")
        }

        let token = Self.stringValue(Self.deepFind(json, keys: ["token", "qrcode_token", "key"]))
        var cookies = Self.parseSetCookieHeader(http.value(forHTTPHeaderField: "Set-Cookie") ?? "")
        if cookies.isEmpty { cookies = Self.currentQishuiCookieHeader() }
        var imageData: Data?
        if let raw = Self.deepFind(json, keys: ["qrcode", "qrcode_image", "image"]) as? String {
            if raw.hasPrefix("http"), let imageURL = URL(string: raw),
               let (imageBytes, _) = try? await redirectSession.data(from: imageURL) {
                imageData = imageBytes
            } else {
                imageData = Self.decodeBase64Image(raw)
            }
        }
        BeansLogger.shared.log(
            "汽水二维码：token=\(token.isEmpty ? "无" : String(token.prefix(8)) + "…") 图片=\(imageData?.count ?? 0)字节 cookie=\(cookies.isEmpty ? "无" : "有")",
            level: .info
        )
        guard !token.isEmpty else { throw QishuiError.message("汽水二维码缺少 token") }
        guard let imageData, !imageData.isEmpty else {
            throw QishuiError.message("汽水二维码图片解码失败")
        }
        return QRLogin(
            token: token,
            imageData: imageData,
            scanURL: Self.stringValue(Self.deepFind(json, keys: ["qrcode_index_url", "login_url"])),
            channel: .qishui,
            cookies: cookies
        )
    }

    /// 把 Set-Cookie 头粗略还原成 Cookie 串（Expires 里的逗号会把多条粘在一起）
    private static func parseSetCookieHeader(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let blocked: Set<String> = ["expires", "path", "domain", "max-age", "samesite", "secure", "httponly", "version", "comment"]
        var pairs: [String] = []
        for fragment in raw.components(separatedBy: ",") {
            let head = fragment.split(separator: ";").first.map(String.init) ?? ""
            let kv = head.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty, !blocked.contains(name.lowercased()) else { continue }
            guard name.rangeOfCharacter(from: CharacterSet(charactersIn: " \t\n=\"',;")) == nil else { continue }
            pairs.append(name + "=" + value)
        }
        return pairs.joined(separator: "; ")
    }

    /// 共享 Cookie 存储里当前 qishui 域 Cookie（比手工解析 Set-Cookie 更干净）
    private static func currentQishuiCookieHeader() -> String {
        let pairs = (HTTPCookieStorage.shared.cookies ?? [])
            .filter { $0.domain.lowercased().contains("qishui.com") }
            .filter { !$0.name.isEmpty && !$0.value.isEmpty }
            .map { $0.name + "=" + $0.value }
        return pairs.joined(separator: "; ")
    }

    private func fetchDouyinQRCode() async throws -> QRLogin {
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
            let text = String(data: data, encoding: .utf8) ?? ""
            BeansLogger.shared.log("抖音二维码返回网页/非 JSON：\(text.prefix(60))", level: .error)
            throw QishuiError.message("抖音二维码接口被风控拦截，请改用汽水通道扫码")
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

    func pollQR(token: String, channel: QRChannel = .douyin, cookies: String = "") async throws -> QRState {
        switch channel {
        case .qishui: return try await pollQishuiQR(token: token, cookies: cookies)
        case .douyin: return try await pollDouyinQR(token: token)
        }
    }

    private func pollQishuiQR(token: String, cookies: String) async throws -> QRState {
        var comps = URLComponents(string: apiBase + "/passport/web/check_qrconnect/")
        comps?.queryItems = [
            URLQueryItem(name: "passport_jssdk_version", value: "2.4.13"),
            URLQueryItem(name: "passport_jssdk_type", value: "normal"),
            URLQueryItem(name: "is_from_ttaccountsdk", value: "1"),
            URLQueryItem(name: "aid", value: aid),
            URLQueryItem(name: "iid", value: iid),
        ]
        guard let url = comps?.url else { return .error("汽水轮询地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let effectiveCookies = cookies.isEmpty ? Self.currentQishuiCookieHeader() : cookies
        if !effectiveCookies.isEmpty {
            request.setValue(effectiveCookies, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = Self.formBody([
            "need_logo": "false",
            "need_short_url": "false",
            "is_frontier": "true",
            "token": token,
            "is_new_login": "1",
            "next": apiBase,
        ])

        let (data, response) = try await redirectSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            BeansLogger.shared.log("汽水轮询 HTTP 异常：\((response as? HTTPURLResponse)?.statusCode ?? -1)", level: .warn)
            return .waiting
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            BeansLogger.shared.log("汽水轮询返回非 JSON：\(text.prefix(80))", level: .warn)
            return .waiting
        }

        // 汽水 passport 的 status 是字符串：new / scanning / confirmed / expired / refused
        let rawStatus = Self.deepFind(json, keys: ["status", "qr_status", "state"])
        let state: String
        if let text = rawStatus as? String {
            state = text.lowercased()
        } else {
            state = String(Self.intValue(rawStatus))
        }
        let redirect = Self.stringValue(Self.deepFind(json, keys: ["redirect_url", "redirect"]))
        let inlineSession = Self.stringValue(Self.deepFind(json, keys: ["sessionid", "session_id"]))

        // 状态只在变化时记一次，避免 2 秒一条刷屏
        if state != Self.lastQishuiQRState {
            Self.lastQishuiQRState = state
            let rawText = String(data: data, encoding: .utf8) ?? ""
            BeansLogger.shared.log(
                "汽水扫码状态：\(state.isEmpty ? "空" : state) cookie=\(effectiveCookies.isEmpty ? "无" : "有") 原文=\(rawText.prefix(140))",
                level: .info
            )
        }

        if state.contains("expire") || state == "4" { return .expired }
        if state.contains("refus") || state.contains("cancel") || state.contains("reject") {
            return .error("已在手机上取消登录")
        }
        let confirmed = state.contains("confirm") || state.contains("success") || state == "ok" || state == "5"
        if confirmed || (state.contains("scan") && !redirect.isEmpty && !inlineSession.isEmpty) {
            do {
                let nickname = try await completeQishuiLogin(redirectURL: redirect, inlineSession: inlineSession)
                return .success(nickname)
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if state.contains("scan") || state == "2" || state == "3" { return .scanned }
        return .waiting
    }

    /// 汽水 passport 确认后，sessionid 已随 Set-Cookie 落到共享存储，直接收 qishui 域
    private func completeQishuiLogin(redirectURL: String, inlineSession: String = "") async throws -> String {
        if let url = URL(string: redirectURL) {
            var request = URLRequest(url: url)
            request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
            _ = try? await redirectSession.data(for: request)
        }

        var harvested = Self.harvestPassportCookies(includeDouyin: false)
        if !inlineSession.isEmpty { harvested["sessionid"] = inlineSession }
        guard !harvested.isEmpty else {
            throw QishuiError.message("汽水扫码已确认，但没取到 sessionid，请重试或改用粘贴 Cookie")
        }
        let profile = await validate(cookies: harvested)
        BeansLogger.shared.log("汽水扫码会话校验：\(profile == nil ? "接口未授权（后续歌单可能被风控）" : "成功") Cookie 数量=\(harvested.count)", level: profile == nil ? .warn : .info)
        QishuiMusicAuth.shared.importCookies(harvested, nickname: profile?.nickname, uid: profile?.uid)
        Self.clearPassportCookies()
        let nickname = profile?.nickname ?? QishuiMusicAuth.shared.nickname
        return nickname.isEmpty ? "汽水音乐用户" : nickname
    }

    private static func formBody(_ fields: [String: String]) -> Data? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let entries: [String] = fields.map { (key, value) -> String in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return encodedKey + "=" + encodedValue
        }
        return entries.joined(separator: "&").data(using: .utf8)
    }

    private func pollDouyinQR(token: String) async throws -> QRState {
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

    // MARK: - 分享页导入（免签，不需要登录）

    /// 支持短链：请求一次跟随跳转，从最终 URL / 页面里抽 playlist_id
    func resolvePlaylistID(from text: String) async -> Int? {
        if let id = Self.playlistID(from: text) { return id }
        guard let urlString = Self.extractURLString(from: text),
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await session.data(for: request) else { return nil }
        if let finalURL = response.url?.absoluteString, let id = Self.playlistID(from: finalURL) {
            return id
        }
        if let html = String(data: data, encoding: .utf8) {
            if let id = Self.strictPlaylistID(from: html) { return id }
            // 短链最终落到分享页：直接读 SSR 里的 playlistInfo.id
            if let json = Self.routerJSON(from: html),
               let loader = json["loaderData"] as? [String: Any],
               let page = loader["playlist_page"] as? [String: Any],
               let info = page["playlistInfo"] as? [String: Any],
               let rawID = Self.int64Value(info["id"]), rawID > 0 {
                return Int(rawID)
            }
        }
        return nil
    }

    /// 从「歌单｜我喜欢的音乐 https://qishui.douyin.com/s/xxx/ @汽水音乐」这类分享文案里抠出链接
    static func extractURLString(from text: String) -> String? {
        if let range = text.range(of: "https://", options: .caseInsensitive)
            ?? text.range(of: "http://", options: .caseInsensitive) {
            let rest = text[range.lowerBound...]
            let urlPart = rest.prefix { !$0.isWhitespace }
            let cleaned = urlPart.trimmingCharacters(in: CharacterSet(charactersIn: "，。；、）)】》>\"'"))
            return cleaned.isEmpty ? nil : String(cleaned)
        }
        if let range = text.range(of: "qishui.douyin.com/s/") {
            let rest = text[range.lowerBound...]
            let urlPart = rest.prefix { !$0.isWhitespace }
            let cleaned = urlPart.trimmingCharacters(in: CharacterSet(charactersIn: "，。；、）)】》>\"'"))
            return cleaned.isEmpty ? nil : "https://" + cleaned
        }
        return nil
    }

    /// 只认明确字段，避免从 HTML 里误抓到曲目 id
    private static func strictPlaylistID(from html: String) -> Int? {
        for marker in ["playlist_id=", "\"playlist_id\":\"", "\"playlistId\":\"", "\"playlistId\":"] {
            guard let range = html.range(of: marker) else { continue }
            let rest = html[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            if let value = Int(digits), value > 0 { return value }
        }
        return nil
    }

    /// 从分享链接/纯数字里取 playlist_id（纯字符串解析，不联网）
    static func playlistID(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed), value > 0 { return value }
        if let range = trimmed.range(of: "playlist_id=") {
            let rest = trimmed[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            if let value = Int(digits), value > 0 { return value }
        }
        // 兜底：取最长的一段连续数字（分享短链重定向后就是带 id 的 URL）
        var best = ""
        var current = ""
        for ch in trimmed {
            if ch.isNumber {
                current.append(ch)
                if current.count > best.count { best = current }
            } else {
                current = ""
            }
        }
        if best.count >= 10, let value = Int(best) { return value }
        return nil
    }

    /// 分享页 SSR 出的歌单元信息（标题/封面/曲目数），无需登录与签名
    func playlistMeta(playlistID: Int) async -> Playlist? {
        guard let page = try? await sharePlaylistPage(playlistID: playlistID) else { return nil }
        let info = page["playlistInfo"] as? [String: Any] ?? [:]
        let rawID = Self.int64Value(info["id"]) ?? Int64(playlistID)
        let title = Self.stringValue(info["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawID > 0, !title.isEmpty else { return nil }
        let cover = Self.coverURLString(info["url_cover"])
        return Playlist(
            id: Int(rawID),
            name: title,
            coverURL: cover.flatMap { URL(string: $0) },
            trackCount: Self.intValue(info["count_tracks"]),
            source: .qishui
        )
    }

    /// 分享页里的曲目：私密歌单（如「我喜欢的音乐」）PC 详情接口拿不到时用它兜底
    func sharePlaylistSongs(playlistID: Int) async -> [Song] {
        guard let page = try? await sharePlaylistPage(playlistID: playlistID) else { return [] }
        let medias = page["medias"] as? [[String: Any]] ?? []
        var songs: [Song] = []
        var seen = Set<Int>()
        for media in medias {
            guard let track = Self.trackDict(from: media), let song = Self.song(from: track) else { continue }
            if seen.insert(song.id).inserted { songs.append(song) }
        }
        return songs
    }

    private func sharePlaylistPage(playlistID: Int) async throws -> [String: Any]? {
        guard let url = URL(string: "https://music.douyin.com/qishui/share/playlist?playlist_id=" + String(playlistID)) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        guard let json = Self.routerJSON(from: html) else { return nil }
        guard let loader = json["loaderData"] as? [String: Any],
              let page = loader["playlist_page"] as? [String: Any] else { return nil }
        return page
    }

    // MARK: - 音乐库：我的歌单 / 歌单歌曲 / 播放地址

    /// 当前账号的汽水歌单。GET /luna/pc/me/playlist（aid/iid/version_code + 登录 Cookie）。
    func userPlaylists() async throws -> [Playlist] {
        let auth = QishuiMusicAuth.shared
        guard auth.isLoggedIn else { return [] }

        var lastError: Error?
        // 风控（ERR_REQUEST_FORBIDDEN）同时受「Cookie 组合」和「请求指纹」影响，逐档退让：
        // Cookie：sessionid → sessionid+uid_tt → 完整串
        // 参数：官方默认（固定 iid、不带签名头）→ 精简 → 完整 PC 参数
        for (label, cookie) in Self.pcCookieVariants() {
            for mode in Self.PlaylistRequestMode.allCases {
                do {
                    let list = try await fetchUserPlaylists(cookieHeader: cookie, mode: mode)
                    if !list.isEmpty {
                        BeansLogger.shared.log("汽水歌单命中：cookie=\(label) 参数=\(mode.rawValue) 数量=\(list.count)", level: .info)
                        return list
                    }
                } catch {
                    lastError = error
                    BeansLogger.shared.log("汽水歌单尝试失败：cookie=\(label) 参数=\(mode.rawValue) 原因=\(error.localizedDescription)", level: .warn)
                }
            }
        }

        // 兜底：我的收藏混合流里也带歌单实体
        let fallback = await collectionPlaylists()
        if !fallback.isEmpty {
            BeansLogger.shared.log("汽水歌单走收藏混合流兜底：\(fallback.count) 个", level: .info)
            return fallback
        }
        if let lastError { throw lastError }
        return []
    }

    /// 单次 /luna/pc/me/playlist 请求
    private func fetchUserPlaylists(cookieHeader: String, mode: PlaylistRequestMode) async throws -> [Playlist] {
        var comps = URLComponents(string: apiBase + "/luna/pc/me/playlist")
        switch mode {
        case .signed, .full:
            var items = pcQuery().map { URLQueryItem(name: $0.0, value: $0.1) }
            items.append(URLQueryItem(name: "cursor", value: ""))
            items.append(URLQueryItem(name: "count", value: "50"))
            comps?.queryItems = items
        case .qishuiDefault:
            comps?.queryItems = [
                URLQueryItem(name: "aid", value: aid),
                URLQueryItem(name: "iid", value: Self.fixedPCIid),
                URLQueryItem(name: "version_code", value: "30020100"),
            ]
        case .minimal:
            comps?.queryItems = [
                URLQueryItem(name: "aid", value: aid),
                URLQueryItem(name: "iid", value: iid),
                URLQueryItem(name: "version_code", value: "30020100"),
            ]
        }
        guard var url = comps?.url else { throw QishuiError.message("汽水歌单地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 与 qishui-api 对齐：默认档只用官方 PC UA、不带签名头；其余档才带签名头
        var headers: [String: String] = [
            "User-Agent": mode == .qishuiDefault ? Self.pcUAOld : pcUA,
            "Accept": "application/json",
            "Content-Type": "application/json; charset=utf-8",
        ]
        if mode == .signed {
            // 走 SodaM 签名服务：逐请求生成 X-Helios / X-Medusa（失败则退化到静态头）
            let ts = Int64(Date().timeIntervalSince1970 * 1000)
            var signHeaders = headers
            if !cookieHeader.isEmpty { signHeaders["Cookie"] = cookieHeader }
            if let signature = await QishuiSigner.shared.sign(url: url.absoluteString, method: "GET",
                                                              headers: signHeaders, timestamp: ts) {
                headers["X-Helios"] = signature.helios
                headers["X-Medusa"] = signature.medusa
                if let msToken = signature.msToken, !msToken.isEmpty {
                    comps?.queryItems?.append(URLQueryItem(name: "msToken", value: msToken))
                }
                if let aBogus = signature.aBogus, !aBogus.isEmpty {
                    comps?.queryItems?.append(URLQueryItem(name: "a_bogus", value: aBogus))
                }
                if let rebuilt = comps?.url { url = rebuilt }
            } else {
                headers["X-Helios"] = Self.xHelios
                headers["X-Medusa"] = Self.xMedusa
            }
        } else if mode != .qishuiDefault {
            headers["X-Helios"] = Self.xHelios
            headers["X-Medusa"] = Self.xMedusa
        }
        if !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw QishuiError.message("汽水歌单接口 HTTP 异常")
        }
        guard !data.isEmpty else { throw QishuiError.message("汽水歌单接口返回空体") }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let message = Self.apiStatusMessage(json) {
            throw QishuiError.message(message)
        }

        let raw = Self.playlistArray(from: json) ?? []
        let topKeys = (json as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "-"
        let total = Self.intValue(Self.deepFind(json, keys: ["total_num", "total"]))
        BeansLogger.shared.log("汽水歌单响应：playlists=\(raw.count) total=\(total) keys=\(topKeys)", level: .debug)
        return raw.compactMap { Self.playlist(from: $0) }
    }

    /// Cookie 组合阶梯：先最小化，再逐步加回
    private static func pcCookieVariants() -> [(String, String)] {
        let auth = QishuiMusicAuth.shared
        var variants: [(String, String)] = []
        let session = auth.cookies["sessionid"] ?? auth.cookies["sessionid_ss"] ?? auth.cookies["sid_tt"] ?? ""
        if !session.isEmpty {
            variants.append(("sessionid", "sessionid=" + session))
            if let uid = auth.cookies["uid_tt"] ?? auth.cookies["uid_tt_ss"], !uid.isEmpty {
                variants.append(("sessionid+uid", "sessionid=\(session); uid_tt=\(uid)"))
            }
        }
        let full = auth.cookieHeader
        if !full.isEmpty, !variants.contains(where: { $0.1 == full }) {
            variants.append(("full", full))
        }
        return variants
    }

    /// /luna/pc/me/collection/mixed 里的歌单实体
    private func collectionPlaylists() async -> [Playlist] {
        for (label, cookie) in Self.pcCookieVariants() {
            if let list = try? await fetchCollectionPlaylists(cookieHeader: cookie), !list.isEmpty {
                BeansLogger.shared.log("汽水收藏混合流命中：cookie=\(label) 数量=\(list.count)", level: .info)
                return list
            }
        }
        return []
    }

    private func fetchCollectionPlaylists(cookieHeader: String) async throws -> [Playlist] {
        var comps = URLComponents(string: apiBase + "/luna/pc/me/collection/mixed")
        comps?.queryItems = pcQuery().map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps?.url else { return [] }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        var headers = pcHeaders(cookieHeader: cookieHeader)
        headers["X-Helios"] = Self.xHelios
        headers["X-Medusa"] = Self.xMedusa
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if Self.apiStatusMessage(json) != nil { return [] }

        var seen = Set<Int>()
        var playlists: [Playlist] = []
        Self.walkJSON(json) { dict in
            guard let entity = dict["entity"] as? [String: Any],
                  let raw = entity["playlist"] as? [String: Any],
                  let playlist = Self.playlist(from: raw),
                  seen.insert(playlist.id).inserted else { return }
            playlists.append(playlist)
        }
        return playlists
    }

    /// 歌单歌曲。PC 接口一次返回整页 media_resources，字段形状为
    /// `media_resources[].entity.track_wrapper.track`。
    func playlistSongs(playlistID: Int) async throws -> [Song] {
        var cursor = 0
        var songs: [Song] = []
        var seen = Set<Int>()

        func loadPage(_ cookieHeader: String, cursor: Int) async throws -> Any? {
            var comps = URLComponents(string: apiBase + "/luna/pc/playlist/detail")
            var items = pcQuery().map { URLQueryItem(name: $0.0, value: $0.1) }
            items.append(URLQueryItem(name: "playlist_id", value: String(playlistID)))
            items.append(URLQueryItem(name: "cursor", value: String(cursor)))
            items.append(URLQueryItem(name: "cnt", value: "200"))
            comps?.queryItems = items
            guard let url = comps?.url else { return nil }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            for (key, value) in pcHeaders(cookieHeader: cookieHeader) {
                request.setValue(value, forHTTPHeaderField: key)
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                return nil
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            if let message = Self.apiStatusMessage(json) {
                throw QishuiError.message(message)
            }
            return json
        }

        for _ in 0..<20 {
            var pageJSON: Any?
            do {
                pageJSON = try await loadPage(QishuiMusicAuth.shared.cookieHeader, cursor: cursor)
            } catch {
                BeansLogger.shared.log("汽水歌单详情带 Cookie 失败，改匿名重试：\(error.localizedDescription)", level: .warn)
                pageJSON = try await loadPage("", cursor: cursor)
            }
            guard let json = pageJSON else { break }

            let resources = Self.deepFind(json, keys: ["media_resources"]) as? [[String: Any]] ?? []
            if resources.isEmpty { break }

            var newCount = 0
            for item in resources {
                guard let track = Self.trackDict(from: item), let song = Self.song(from: track) else { continue }
                if seen.insert(song.id).inserted {
                    songs.append(song)
                    newCount += 1
                }
            }

            let next = Self.intValue(Self.deepFind(json, keys: ["next_cursor"]))
            if newCount == 0 || next <= cursor { break }
            cursor = next
        }
        return songs
    }

    /// 播放地址：走分享页服务端渲染的 _ROUTER_DATA，免费曲目直接给未加密的 m4a。
    /// VIP 曲目的音频是加密的（encrypt = true），这里直接判失败，交给上层报错。
    func trackPlaybackURL(trackID: Int) async throws -> String? {
        guard let page = try await shareTrackPage(trackID: trackID) else { return nil }
        guard let audio = page["audioWithLyricsOption"] as? [String: Any] else { return nil }
        if (audio["encrypt"] as? Bool) == true { return nil }
        guard let playURL = audio["url"] as? String, !playURL.isEmpty else { return nil }
        return playURL
    }

    /// 加密整曲信息：URL + play_auth（spade 混淆串）
    struct EncryptedStream {
        let url: URL
        let playAuth: String
    }

    /// 播放用地址：优先解密整曲（VIP 可用时），否则回退分享页直链（免费 / 试听）。
    func playableURL(trackID: Int) async -> URL? {
        if let cached = QishuiAudioDecryptor.shared.cachedFile(trackID: trackID) { return cached }
        if let stream = await encryptedStream(trackID: trackID), !stream.playAuth.isEmpty,
           let local = try? await QishuiAudioDecryptor.shared.localFile(
               trackID: trackID,
               remoteURL: stream.url,
               playAuth: stream.playAuth
           ) {
            return local
        }
        if let raw = try? await trackPlaybackURL(trackID: trackID), let url = URL(string: raw) {
            return url
        }
        return nil
    }

    /// 下载用：只返回解密后的本地文件，拿不到就 nil（让下载链路回退）。
    func decryptedLocalFile(trackID: Int) async -> URL? {
        if let cached = QishuiAudioDecryptor.shared.cachedFile(trackID: trackID) { return cached }
        guard let stream = await encryptedStream(trackID: trackID), !stream.playAuth.isEmpty else { return nil }
        return try? await QishuiAudioDecryptor.shared.localFile(
            trackID: trackID,
            remoteURL: stream.url,
            playAuth: stream.playAuth
        )
    }

    /// 请求 PC 端 track_v2，解析 url_player_info → PlayInfoList，拿加密音频地址与 PlayAuth。
    /// 该接口需要登录 Cookie + X-Helios / X-Medusa；拿不到就返回 nil，播放走试听直链。
    func encryptedStream(trackID: Int) async -> EncryptedStream? {
        var comps = URLComponents(string: apiBase + "/luna/pc/track_v2")
        var items = pcQuery().map { URLQueryItem(name: $0.0, value: $0.1) }
        items.append(URLQueryItem(name: "track_id", value: String(trackID)))
        items.append(URLQueryItem(name: "media_type", value: "track"))
        items.append(URLQueryItem(name: "queue_type", value: ""))
        comps?.queryItems = items
        guard let url = comps?.url else { return nil }

        let body: [String: Any] = [
            "track_id": String(trackID),
            "media_type": "track",
            "queue_type": "",
            "scene_name": "search",
        ]
        let bodyData = try? JSONSerialization.data(withJSONObject: body)
        let bodyString = bodyData.map { String(decoding: $0, as: UTF8.self) } ?? ""

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        var headers = pcHeaders(cookieHeader: QishuiMusicAuth.shared.cookieHeader)
        // 优先走签名服务：track_v2 没有有效签名时一律 1000006
        if let signature = await QishuiSigner.shared.sign(url: url.absoluteString, method: "POST",
                                                          body: bodyString, headers: headers,
                                                          timestamp: Int64(Date().timeIntervalSince1970 * 1000)) {
            headers["X-Helios"] = signature.helios
            headers["X-Medusa"] = signature.medusa
            var items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let msToken = signature.msToken, !msToken.isEmpty {
                items.append(URLQueryItem(name: "msToken", value: msToken))
            }
            if let aBogus = signature.aBogus, !aBogus.isEmpty {
                items.append(URLQueryItem(name: "a_bogus", value: aBogus))
            }
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.queryItems = items
            if let rebuilt = comps?.url { request.url = rebuilt }
        } else {
            headers["X-Helios"] = Self.xHelios
            headers["X-Medusa"] = Self.xMedusa
        }
        if let bodyData {
            headers["X-SS-STUB"] = Data(bodyString.utf8).md5Hex().uppercased()
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = bodyData

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }

        // 1) 正规结构：track_player.url_player_info 是二次请求地址
        let infoString = Self.stringValue(Self.deepFind(json, keys: ["url_player_info", "urlPlayerInfo"]))
        if infoString.hasPrefix("http"), let infoURL = URL(string: infoString) {
            var infoRequest = URLRequest(url: infoURL)
            infoRequest.timeoutInterval = 20
            infoRequest.setValue(browserUA, forHTTPHeaderField: "User-Agent")
            if let (infoData, infoResponse) = try? await session.data(for: infoRequest),
               let infoHTTP = infoResponse as? HTTPURLResponse,
               (200..<300).contains(infoHTTP.statusCode),
               let infoJSON = try? JSONSerialization.jsonObject(with: infoData),
               let picked = Self.pickPlayInfo(infoJSON) {
                return picked
            }
        }

        // 2) 平铺结构：直接带 play_auth + 音频地址
        let playAuth = Self.stringValue(Self.deepFind(json, keys: ["play_auth", "playAuth", "PlayAuth", "spade_a", "spadeA"]))
        let direct = Self.stringValue(Self.deepFind(json, keys: ["main_url", "backup_url", "play_url", "audio_url"]))
        if !playAuth.isEmpty, direct.hasPrefix("http"), let directURL = URL(string: direct) {
            return EncryptedStream(url: directURL, playAuth: playAuth)
        }
        return nil
    }

    private static func pickPlayInfo(_ json: Any) -> EncryptedStream? {
        guard let list = deepFind(json, keys: ["PlayInfoList", "play_info_list"]) as? [[String: Any]],
              !list.isEmpty else { return nil }
        let sorted = list.sorted { intValue($0["Size"] ?? $0["size"]) > intValue($1["Size"] ?? $1["size"]) }
        for item in sorted {
            let urlString = stringValue(item["MainPlayUrl"] ?? item["BackupPlayUrl"] ?? item["main_url"] ?? item["backup_url"])
            guard urlString.hasPrefix("http"), let streamURL = URL(string: urlString) else { continue }
            let auth = stringValue(item["PlayAuth"] ?? item["play_auth"] ?? item["SpadeA"] ?? item["spade_a"])
            guard !auth.isEmpty else { continue }
            return EncryptedStream(url: streamURL, playAuth: auth)
        }
        return nil
    }

    /// 歌词：分享页里是 KRC 句子（startMs + text），转成标准 LRC 交给 LyricParser。
    func lyric(trackID: Int) async -> String? {
        guard let page = try? await shareTrackPage(trackID: trackID) else { return nil }
        guard let audio = page["audioWithLyricsOption"] as? [String: Any] else { return nil }
        guard let lyrics = audio["lyrics"] as? [String: Any] else { return nil }
        let sentences = lyrics["sentences"] as? [[String: Any]] ?? []
        guard !sentences.isEmpty else { return nil }

        var lines: [String] = []
        for sentence in sentences {
            var text = sentence["text"] as? String ?? ""
            if text.isEmpty, let words = sentence["words"] as? [[String: Any]] {
                text = words.compactMap { $0["text"] as? String }.joined()
            }
            guard !text.isEmpty else { continue }
            let startSeconds = Self.doubleValue(sentence["startMs"]) / 1000
            let minutes = Int(startSeconds) / 60
            let seconds = startSeconds - Double(minutes * 60)
            lines.append(String(format: "[%02d:%05.2f]%@", minutes, seconds, text))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// 分享页 track_page 节点（服务端渲染，无需登录、无签名）
    private func shareTrackPage(trackID: Int) async throws -> [String: Any]? {
        guard let url = URL(string: "https://music.douyin.com/qishui/share/track?track_id=" + String(trackID)) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        guard let json = Self.routerJSON(from: html) else { return nil }
        guard let loader = json["loaderData"] as? [String: Any],
              let page = loader["track_page"] as? [String: Any] else { return nil }
        return page
    }

    // MARK: - 汽水字段解析

    private static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1"

    /// PC 接口所需的静态设备头（PC 客户端按版本内置，用于通过风控特征校验）
    /// 轮询状态变化记录，避免重复刷日志
    private static var lastQishuiQRState = ""

    /// qishui-api 用的固定 PC 设备标识，比随机 iid 更少触发风控
    private static let fixedPCIid = "27960026095955"
    private static let pcUAOld = "LunaPC/3.0.0(290101097)"

    private static let xHelios = "SicAACJWDNiSHEX4DSBVXo3+TNXAHXt9Af6CkPaMTmSX1Jcg"
    private static let xMedusa = "GBR+aez8IZPMw6JSzT62GUzbH3GODwMBg7ZESAAAAQk/GduVkAZWRUCTX0SGSLVDDQ/gYOFKM/adGsI29F3FyR/OAoj+AK7fOY1Pe1po0w3w850g3Y0xvZOEl35RaWIynTM+dvmKmsQLoBG2LPT9eoaLqF8pi6MjvRdIJK8PMnnwDYrreh4OQ85zqzZdCFytOf6cXPH4NImgdUgBceuFfUtCN8ZdI3bRTDD28J8OxDK8vsWjdzimSPNTIe6C2EKel/U+PcqXfkbs/ZWCvHyxmqgrLfu5tHAtnXuEbQf6J53G8I6wdY8JQ5wm8+7o37XUiWC8FCB6y+09/aB9q4LTwNEMOlv50fAQg/bT9RgB6+7jF+7RXZyIuNkXAuJb2uZeBSzfJVvw6VITls5AFSOdNu376GqKGm4T6M8V9HzT2L8cW8smYgNG6HJPjd3iVVcv8fjeJeAGolEPMBbBvbAjJCSQAOY6jo/RGbRvOUsDyZgJ6fEp8ncjXIcK6Nw1GSPOv7AXWILqyt5sBpFDvPlpJTqih5TWbmWSEBc52+OPX2DJKknmz4qBPrRdJ7QvtxA5nrLDBjc3doDJa2iv1FE/7nUQoGJ5njCFw2BYfT9LE3kxDVUtWzmYLtxzkFGpuhGdAuRYSSC2LiCgbGcaqIkDrUpa2yaVZNimFJi3s08+OCUllT5aQQIh/mv02EEXGXi1IV7UCWqTNEdzjZrat6P2rNQbG0DYXvj3sbTJX8+7mS/c6LD5sWZ4UjKiVo4PMRknYHv3syjwX4VuvF49u/+fHYWtv72Y+buTO0iuGDxIiOk6kNElV895F40J6WpZ59nPpg7Qum8ndQHko5xqtdAXIB/l//3/v+/3//8AAA=="

    /// 非 0 的 status_code 代表业务错误，把上游中文提示带出来。
    private static func apiStatusMessage(_ json: Any) -> String? {
        let code = intValue(deepFind(json, keys: ["status_code"]))
        guard code != 0 else { return nil }
        let message = stringValue(deepFind(json, keys: ["status_msg"]))
        if message.contains("登录") { return "汽水音乐登录已失效，请重新登录" }
        if message.uppercased().contains("FORBIDDEN") { return "汽水接口风控拦截（ERR_REQUEST_FORBIDDEN）" }
        return message.isEmpty ? "汽水接口返回错误 \(code)" : message
    }

    private static func playlistArray(from json: Any) -> [[String: Any]]? {
        let keys = ["playlists", "playlist_list", "collection_list", "mix_items", "items"]
        if let hit = deepFind(json, keys: keys) as? [[String: Any]] { return hit }
        return nil
    }

    /// 深度遍历所有字典节点
    private static func walkJSON(_ node: Any, _ visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for (_, value) in dict { walkJSON(value, visit) }
        } else if let array = node as? [Any] {
            for value in array { walkJSON(value, visit) }
        }
    }

    private static func playlist(from dict: [String: Any]) -> Playlist? {
        guard let rawID = int64Value(dict["id"] ?? dict["playlist_id"]), rawID > 0 else { return nil }
        let title = (dict["title"] as? String) ?? (dict["name"] as? String) ?? ""
        guard !title.isEmpty else { return nil }
        let cover = coverURLString(dict["url_cover"] ?? dict["cover"] ?? dict["cover_url"])
        let count = intValue(dict["count_tracks"] ?? dict["track_count"] ?? dict["count"])
        return Playlist(
            id: Int(rawID),
            name: title,
            coverURL: cover.flatMap { URL(string: $0) },
            trackCount: count,
            source: .qishui
        )
    }

    /// 兼容 PC（entity.track_wrapper.track）与 Web（entity.track）两种包装
    private static func trackDict(from item: [String: Any]) -> [String: Any]? {
        if let entity = item["entity"] as? [String: Any] {
            if let wrapper = entity["track_wrapper"] as? [String: Any],
               let track = wrapper["track"] as? [String: Any] { return track }
            if let track = entity["track"] as? [String: Any] { return track }
        }
        if let wrapper = item["track_wrapper"] as? [String: Any],
           let track = wrapper["track"] as? [String: Any] { return track }
        if item["name"] != nil, item["id"] != nil { return item }
        return nil
    }

    private static func song(from track: [String: Any]) -> Song? {
        guard let rawID = int64Value(track["id"]), rawID > 0, rawID <= Int64(Int.max) else { return nil }
        let name = track["name"] as? String ?? ""
        guard !name.isEmpty else { return nil }
        let artists = (track["artists"] as? [[String: Any]])?
            .compactMap { $0["name"] as? String }
            .joined(separator: " / ") ?? ""
        let albumDict = track["album"] as? [String: Any]
        let album = albumDict?["name"] as? String ?? ""
        let cover = coverURLString(track["url_cover"])
            ?? coverURLString(albumDict?["url_cover"])
        let durationMs = doubleValue(track["duration"])
        let limited = track["limited_free_info"] as? [String: Any]
        let fee = (limited?.isEmpty == false) ? 1 : 0
        return Song(
            id: Int(rawID),
            name: name,
            artists: artists,
            album: album,
            coverURL: cover.flatMap { URL(string: $0) },
            duration: durationMs > 0 ? durationMs / 1000 : 0,
            source: .qishui,
            fee: fee
        )
    }

    /// 封面结构：{"uri": "...", "urls": ["https://p3-luna.douyinpic.com/img/"]}
    private static func coverURLString(_ raw: Any?) -> String? {
        guard let dict = raw as? [String: Any] else {
            if let text = raw as? String, text.hasPrefix("http") { return text }
            return nil
        }
        if let uri = dict["uri"] as? String, !uri.isEmpty {
            if uri.hasPrefix("http") { return uri }
            let prefix = (dict["urls"] as? [String])?.first ?? "https://p3-luna.douyinpic.com/img/"
            return prefix + uri + "~c5_500x500.jpg"
        }
        if let url = dict["url"] as? String, url.hasPrefix("http") { return url }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        switch raw {
        case let text as String: return Int64(text)
        case let number as NSNumber: return number.int64Value
        default: return nil
        }
    }

    private static func doubleValue(_ raw: Any?) -> Double {
        switch raw {
        case let number as NSNumber: return number.doubleValue
        case let text as String: return Double(text) ?? 0
        default: return 0
        }
    }

    /// 从分享页 HTML 里抠出 `_ROUTER_DATA = {...};`，按大括号配对（字符串内的括号不算）。
    private static func routerJSON(from html: String) -> [String: Any]? {
        let bytes = Array(html.utf8)
        let marker = Array("_ROUTER_DATA".utf8)
        guard bytes.count > marker.count else { return nil }

        var markerIndex = -1
        var index = 0
        while index <= bytes.count - marker.count {
            if bytes[index] == marker[0] {
                var matched = true
                for offset in 1..<marker.count where bytes[index + offset] != marker[offset] {
                    matched = false
                    break
                }
                if matched { markerIndex = index; break }
            }
            index += 1
        }
        guard markerIndex >= 0 else { return nil }

        var start = markerIndex
        while start < bytes.count, bytes[start] != 0x7B { start += 1 }
        guard start < bytes.count else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var end = -1
        var cursor = start
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
            } else if byte == 0x22 {
                inString = true
            } else if byte == 0x7B {
                depth += 1
            } else if byte == 0x7D {
                depth -= 1
                if depth == 0 {
                    end = cursor + 1
                    break
                }
            }
            cursor += 1
        }
        guard end > start else { return nil }

        let data = Data(bytes[start..<end])
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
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
    private static func harvestPassportCookies(includeDouyin: Bool = true) -> [String: String] {
        // 同名 Cookie 可能同时存在于 douyin.com 与 qishui.com，qishui 域优先，
        // 否则会把抖音网页的旧 sessionid 带进汽水接口，直接变成「登录失效」。
        var best: [String: (value: String, isQishui: Bool)] = [:]
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            let domain = cookie.domain.lowercased()
            let isQishui = domain.contains("qishui.com")
            guard isQishui || (includeDouyin && domain.contains("douyin.com")) else { continue }
            guard !cookie.name.isEmpty, !cookie.value.isEmpty else { continue }
            if let previous = best[cookie.name], previous.isQishui, !isQishui { continue }
            best[cookie.name] = (cookie.value, isQishui)
        }
        return best.mapValues { $0.value }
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
