import Foundation
import UIKit

/// 汽水音乐（Soda Music，Android 包名 com.luna.music）登录态。
///
/// 三条登录通道最终都归一到同一份 Cookie：
/// 1. 应用内网页登录：WKWebView 打开抖音 / 汽水网页版，用户自己完成登录，App 直接读取 Cookie。
/// 2. 抖音 passport 扫码登录：sso.douyin.com 下发二维码，确认后回收 sessionid 等登录态。
/// 3. 手动粘贴 Cookie：电脑浏览器 F12 复制，最稳的兜底通道。
///
/// 登录成功后由 `QishuiMusicAPI` 调用 `https://api.qishui.com/luna/pc/me` 换取昵称、头像和会员标识，
/// 拿不到资料时退化成 Cookie 里解析出的账号信息，不影响登录状态本身。
final class QishuiMusicAuth: ObservableObject {
    static let shared = QishuiMusicAuth()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var uid = ""
    @Published private(set) var nickname = ""
    @Published private(set) var avatarURL: URL?
    @Published private(set) var vipBadge: String?

    private let defaults = UserDefaults.standard
    private let cookiesKey = "beans.qishui.cookies.v1"
    private let nicknameKey = "beans.qishui.nickname.v1"
    private let avatarKey = "beans.qishui.avatar.v1"
    private let uidKey = "beans.qishui.uid.v1"
    private let vipKey = "beans.qishui.vip.v1"

    /// 当前登录态 Cookie，键名保持浏览器里的原样
    private(set) var cookies: [String: String] = [:]

    private init() {
        if let saved = defaults.dictionary(forKey: cookiesKey) as? [String: String] {
            cookies = saved.filter { !$0.value.isEmpty }
        }
        applySnapshot(
            nickname: defaults.string(forKey: nicknameKey) ?? "",
            avatar: defaults.string(forKey: avatarKey),
            uid: defaults.string(forKey: uidKey) ?? "",
            vip: defaults.string(forKey: vipKey),
            notify: false
        )
    }

    var accountID: String {
        if !uid.isEmpty { return uid }
        return Self.accountID(from: cookies)
    }

    /// 发给 api.qishui.com 的 Cookie 串。登录态相关字段排前面，便于服务端优先级判断。
    var cookieHeader: String {
        let order = [
            "sessionid", "sessionid_ss", "sid_tt", "sid_guard",
            "uid_tt", "uid_tt_ss", "sso_uid_tt", "sso_uid_tt_ss",
            "passport_csrf_token", "passport_auth_status", "passport_auth_status_ss",
            "sid_ucp_v1", "ssid_ucp_v1", "odin_tt", "ttwid", "d_ticket",
        ]
        var pairs: [String] = []
        for key in order {
            guard let value = cookies[key], !value.isEmpty else { continue }
            pairs.append(key + "=" + value)
        }
        for key in cookies.keys.sorted() where !order.contains(key) {
            guard let value = cookies[key], !value.isEmpty else { continue }
            pairs.append(key + "=" + value)
        }
        return pairs.joined(separator: "; ")
    }

    // MARK: - 导入 / 更新 / 退出

    /// 网页登录、扫码登录、粘贴 Cookie 统一入口。
    /// 覆盖而不是合并：三个通道拿到的都是同一账号的完整 Cookie，残留会污染下次校验。
    func importCookies(_ dict: [String: String], nickname: String? = nil, uid: String? = nil) {
        let filtered = dict.filter { !$0.key.isEmpty && !$0.value.isEmpty }
        guard !filtered.isEmpty else { return }
        cookies = filtered
        defaults.set(filtered, forKey: cookiesKey)
        let resolvedUID = uid ?? Self.accountID(from: filtered)
        let resolvedNickname = nickname ?? Self.fallbackNickname(filtered)
        applySnapshot(
            nickname: resolvedNickname,
            avatar: nil,
            uid: resolvedUID,
            vip: nil,
            notify: true
        )
        Task { await QishuiMusicAPI.shared.refreshProfile() }
    }

    /// 由 `/luna/pc/me` 回填真实资料；字段为空时保留旧值。
    func updateProfile(nickname: String?, avatar: String?, uid: String?, vipBadge: String?) {
        var nextNickname = self.nickname
        var nextAvatar = self.avatarURL
        var nextUID = self.uid
        var nextVip = self.vipBadge

        if let nickname, !nickname.isEmpty { nextNickname = nickname }
        if let avatar, !avatar.isEmpty { nextAvatar = URL(string: avatar) }
        if let uid, !uid.isEmpty { nextUID = uid }
        if let vipBadge { nextVip = vipBadge.isEmpty ? nil : vipBadge }

        applySnapshot(nickname: nextNickname, avatar: nextAvatar?.absoluteString, uid: nextUID, vip: nextVip, notify: false)
    }

    func logout() {
        cookies = [:]
        defaults.removeObject(forKey: cookiesKey)
        defaults.removeObject(forKey: nicknameKey)
        defaults.removeObject(forKey: avatarKey)
        defaults.removeObject(forKey: uidKey)
        defaults.removeObject(forKey: vipKey)
        updatePublishedState {
            self.isLoggedIn = false
            self.uid = ""
            self.nickname = ""
            self.avatarURL = nil
            self.vipBadge = nil
        }
        NotificationCenter.default.post(name: .beansQishuiLoginDidUpdate, object: nil)
    }

    // MARK: - Cookie 解析 / 校验

    /// 网页登录关注的 Cookie 名（WKWebView 读取时按此优先过滤）。
    /// 抖音与汽水共用 ByteDance passport，登录态字段基本一致。
    static let webCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_tt", "sid_guard",
        "uid_tt", "uid_tt_ss", "sso_uid_tt", "sso_uid_tt_ss",
        "passport_csrf_token", "passport_auth_status", "passport_auth_status_ss",
        "sid_ucp_v1", "ssid_ucp_v1", "odin_tt", "ttwid", "d_ticket",
        "s_v_web_id", "msToken", "n_mh", "__ac_nonce", "__ac_signature",
        "LOGIN_STATUS", "UIFID", "UIFID_TEMP", "store-region", "store-region-src",
        "passport_fe_beating_status",
    ]

    /// 判断 Cookie 是否具备登录态：至少要有 sessionid 系凭证。
    static func loginValidationMessage(_ dict: [String: String]) -> String? {
        let credentials = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "sid_ucp_v1"]
        guard credentials.contains(where: { !(dict[$0] ?? "").isEmpty }) else {
            return "未读取到汽水音乐登录凭证（sessionid），请确认网页里已经登录成功"
        }
        return nil
    }

    /// 解析浏览器复制出来的完整 Cookie 字符串："a=b; c=d"
    static func parseCookieHeader(_ header: String) -> [String: String] {
        var dict: [String: String] = [:]
        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, !value.isEmpty {
                dict[key] = value
            }
        }
        return dict
    }

    static func accountID(from cookies: [String: String]) -> String {
        for key in ["uid_tt", "uid_tt_ss", "sso_uid_tt", "sso_uid_tt_ss"] {
            if let value = cookies[key], !value.isEmpty {
                return value
            }
        }
        return ""
    }

    static func fallbackNickname(_ dict: [String: String]) -> String {
        if let nick = dict["nickname"], !nick.isEmpty {
            return nick.removingPercentEncoding ?? nick
        }
        let id = accountID(from: dict)
        return id.isEmpty ? "汽水音乐用户" : "汽水音乐用户 " + id
    }

    // MARK: - 状态落盘 + 主线程发布

    private func applySnapshot(nickname: String, avatar: String?, uid: String, vip: String?, notify: Bool) {
        let nextAvatarURL: URL?
        if let avatar, !avatar.isEmpty {
            nextAvatarURL = URL(string: avatar)
        } else {
            nextAvatarURL = self.avatarURL
        }
        let nextIsLoggedIn = Self.loginValidationMessage(cookies) == nil
        let nextVip = (vip?.isEmpty ?? true) ? self.vipBadge : vip

        updatePublishedState {
            if self.isLoggedIn != nextIsLoggedIn { self.isLoggedIn = nextIsLoggedIn }
            if self.uid != uid { self.uid = uid }
            if self.nickname != nickname { self.nickname = nickname }
            if self.avatarURL != nextAvatarURL { self.avatarURL = nextAvatarURL }
            if self.vipBadge != nextVip { self.vipBadge = nextVip }
            self.defaults.set(uid, forKey: self.uidKey)
            self.defaults.set(nickname, forKey: self.nicknameKey)
            if let urlString = nextAvatarURL?.absoluteString {
                self.defaults.set(urlString, forKey: self.avatarKey)
            } else {
                self.defaults.removeObject(forKey: self.avatarKey)
            }
            if let nextVip {
                self.defaults.set(nextVip, forKey: self.vipKey)
            } else {
                self.defaults.removeObject(forKey: self.vipKey)
            }
        }
        if notify {
            NotificationCenter.default.post(name: .beansQishuiLoginDidUpdate, object: nil)
        }
    }

    /// 网络回调可能在非主线程，SwiftUI 观察的属性统一在主线程一次性刷新。
    private func updatePublishedState(_ update: @escaping () -> Void) {
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.sync(execute: update)
        }
    }
}
