import Foundation
import Security
import UIKit

/// 汽水音乐账号会话。账号 Cookie 仅保存到系统钥匙串，昵称等非敏感资料仍由 UserDefaults 保存。
final class QishuiMusicAuth: ObservableObject {
    static let shared = QishuiMusicAuth()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var uid = ""
    @Published private(set) var nickname = ""
    @Published private(set) var avatarURL: URL?
    @Published private(set) var vipBadge: String?

    private let defaults = UserDefaults.standard
    private let legacyCookiesKey = "beans.qishui.cookies.v1"
    private let nicknameKey = "beans.qishui.nickname.v1"
    private let avatarKey = "beans.qishui.avatar.v1"
    private let uidKey = "beans.qishui.uid.v1"
    private let vipKey = "beans.qishui.vip.v1"
    private let keychainService = "com.beans.app.qishui.account"
    private let keychainAccount = "session-cookies"

    private(set) var cookies: [String: String] = [:]

    static let accountCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_guard", "sid_tt", "uid_tt", "uid_tt_ss",
        "ssid_ucp_v1", "sid_ucp_v1", "session_tlb_tag",
        "passport_csrf_token", "passport_csrf_token_default",
    ]

    private init() {
        if let data = Self.readKeychain(service: keychainService, account: keychainAccount),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            cookies = Self.accountCookies(saved)
        } else if let legacy = defaults.dictionary(forKey: legacyCookiesKey) as? [String: String] {
            // 从旧版本迁移后立即删除 UserDefaults 中的会话凭证。
            cookies = Self.accountCookies(legacy)
            persistCookies()
            defaults.removeObject(forKey: legacyCookiesKey)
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

    var cookieHeader: String {
        let order = [
            "sessionid", "sessionid_ss", "sid_guard", "sid_tt", "uid_tt", "uid_tt_ss",
            "ssid_ucp_v1", "sid_ucp_v1", "session_tlb_tag",
            "passport_csrf_token", "passport_csrf_token_default",
        ]
        return order.compactMap { key in
            guard let value = cookies[key], !value.isEmpty else { return nil }
            return key + "=" + value
        }.joined(separator: "; ")
    }

    // MARK: - 登录 / 退出

    func importCookies(_ dict: [String: String],
                       nickname: String? = nil,
                       avatar: String? = nil,
                       uid: String? = nil) {
        let resolvedUID = uid ?? Self.accountID(from: dict)
        let resolvedNickname = nickname ?? Self.fallbackNickname(dict)
        let filtered = Self.accountCookies(dict)
        guard Self.loginValidationMessage(filtered) == nil else { return }
        cookies = filtered
        persistCookies()
        applySnapshot(nickname: resolvedNickname,
                      avatar: avatar,
                      uid: resolvedUID,
                      vip: nil,
                      notify: true)
        Task { await QishuiMusicAPI.shared.refreshProfile() }
    }

    func updateProfile(nickname: String?, avatar: String?, uid: String?, vipBadge: String?) {
        let nextNickname = nickname?.isEmpty == false ? nickname! : self.nickname
        let nextAvatar = avatar?.isEmpty == false ? URL(string: avatar!) : self.avatarURL
        let nextUID = uid?.isEmpty == false ? uid! : self.uid
        let nextVip: String?
        if let vipBadge {
            nextVip = vipBadge.isEmpty ? nil : vipBadge
        } else {
            nextVip = self.vipBadge
        }
        applySnapshot(nickname: nextNickname,
                      avatar: nextAvatar?.absoluteString,
                      uid: nextUID,
                      vip: nextVip,
                      notify: false)
    }

    func logout() {
        cookies = [:]
        Self.deleteKeychain(service: keychainService, account: keychainAccount)
        defaults.removeObject(forKey: legacyCookiesKey)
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

    static let webCookieNames = accountCookieNames

    static func accountCookies(_ dict: [String: String]) -> [String: String] {
        dict.filter { accountCookieNames.contains($0.key) && !$0.value.isEmpty }
    }

    static func loginValidationMessage(_ dict: [String: String]) -> String? {
        guard ["sessionid", "sessionid_ss"].contains(where: { !(dict[$0] ?? "").isEmpty }) else {
            return "未读取到汽水音乐登录凭证（sessionid），请确认已经登录成功"
        }
        return nil
    }

    static func parseCookieHeader(_ header: String) -> [String: String] {
        header.split(separator: ";").reduce(into: [:]) { result, part in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !value.isEmpty { result[key] = value }
        }
    }

    static func accountID(from cookies: [String: String]) -> String {
        for key in ["uid_tt", "uid_tt_ss"] {
            if let value = cookies[key], !value.isEmpty { return value }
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

    // MARK: - 状态发布

    private func applySnapshot(nickname: String, avatar: String?, uid: String, vip: String?, notify: Bool) {
        let nextAvatarURL: URL?
        if let avatar, !avatar.isEmpty {
            nextAvatarURL = URL(string: avatar)
        } else if notify {
            nextAvatarURL = nil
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
            if let value = nextAvatarURL?.absoluteString {
                self.defaults.set(value, forKey: self.avatarKey)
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

    private func updatePublishedState(_ update: @escaping () -> Void) {
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.sync(execute: update)
        }
    }

    // MARK: - 钥匙串

    private func persistCookies() {
        guard let data = try? JSONEncoder().encode(cookies) else { return }
        let status = Self.writeKeychain(data: data, service: keychainService, account: keychainAccount)
        if status != errSecSuccess {
            BeansLogger.shared.log("汽水账号凭证写入钥匙串失败：\(status)", level: .error)
        }
    }

    private static func keychainQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func readKeychain(service: String, account: String) -> Data? {
        var query = keychainQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func writeKeychain(data: Data, service: String, account: String) -> OSStatus {
        let query = keychainQuery(service: service, account: account)
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }

    private static func deleteKeychain(service: String, account: String) {
        SecItemDelete(keychainQuery(service: service, account: account) as CFDictionary)
    }
}
