import Foundation

/// 汽水逐请求签名：X-Helios / X-Medusa。
/// 服务地址与令牌是 SodaM 的公开默认值（crates/sodam-core/src/config.rs），非私有凭据。
final class QishuiSigner {
    static let shared = QishuiSigner()

    struct Signature {
        let helios: String
        let medusa: String
        let msToken: String?
        let aBogus: String?
    }

    private let endpoint = URL(string: "http://103.236.75.83:8899/sign")!
    private let token = "b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359"
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config)
    }

    func sign(url: String, method: String, body: String = "", headers: [String: String], timestamp: Int64) async -> Signature? {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let payload: [String: Any] = [
            "url": url,
            "method": method,
            "body": body,
            "headers": headers,
            "ts_ms": timestamp,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        request.httpBody = data

        guard let (reply, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              (json["ok"] as? Bool) != false else {
            BeansLogger.shared.log("汽水签名服务不可用", level: .warn)
            return nil
        }

        var fields: [String: String] = [:]
        if let nested = json["headers"] as? [String: Any] {
            for (key, value) in nested {
                if let text = value as? String { fields[key.lowercased()] = text }
            }
        }
        for (key, value) in json where key.lowercased() == "x-helios" || key.lowercased() == "x-medusa" {
            if let text = value as? String { fields[key.lowercased()] = text }
        }
        guard let helios = fields["x-helios"], let medusa = fields["x-medusa"],
              !helios.isEmpty, !medusa.isEmpty else {
            BeansLogger.shared.log("汽水签名返回缺少 Helios/Medusa", level: .warn)
            return nil
        }
        return Signature(helios: helios, medusa: medusa,
                         msToken: json["ms_token"] as? String,
                         aBogus: json["a_bogus"] as? String)
    }
}
