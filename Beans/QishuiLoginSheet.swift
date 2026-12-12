import SwiftUI
import UIKit
import WebKit

// MARK: - 汽水音乐登录入口（网页登录 / 扫码登录 / 粘贴 Cookie）

struct QishuiLoginSheet: View {
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode: QishuiLoginMode = .web

    enum QishuiLoginMode: String, CaseIterable, Identifiable {
        case web = "网页登录"
        case qr = "扫码登录"
        case paste = "粘贴Cookie"
        var id: String { rawValue }
    }

    var body: some View {
        let _ = theme.accent
        ZStack {
            GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
            VStack(spacing: 16) {
                Capsule()
                    .fill(Color.beansComment.opacity(0.3))
                    .frame(width: 38, height: 4)
                    .padding(.top, 12)

                HStack {
                    Text("登录汽水音乐")
                        .font(BeansFont.appFont(20, .bold))
                        .foregroundStyle(Color.beansLabel)
                    Spacer()
                    Button {
                        BeansHaptics.tap()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Color.beansComment)
                    }
                    .buttonStyle(GlassPressButtonStyle(scale: 0.9))
                }
                .padding(.horizontal, 24)

                Picker("登录方式", selection: $mode) {
                    ForEach(QishuiLoginMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 24)

                Group {
                    switch mode {
                    case .web:
                        QishuiWebLoginPanel(onSuccess: { dismiss() })
                    case .qr:
                        QishuiQRLoginPanel(onSuccess: { dismiss() })
                    case .paste:
                        QishuiCookieImportPanel(onSuccess: { dismiss() })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - 网页登录（应用内打开抖音网页版，登录后读取 passport Cookie）

struct QishuiWebLoginPanel: View {
    @EnvironmentObject private var theme: ThemeStore
    @State private var pageLoaded = false
    @State private var syncing = false
    @State private var message = ""
    let onSuccess: () -> Void

    var body: some View {
        let _ = theme.accent
        VStack(spacing: 10) {
            Text("这里只登录抖音账号（能显示昵称、播放试听）。汽水歌单接口需要汽水客户端会话，同步失败时请用「粘贴 Cookie」导入汽水会话。")
                .font(BeansFont.appFont(12))
                .foregroundStyle(Color.beansComment)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            ZStack {
                QishuiWebView(onLoaded: { pageLoaded = true })
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                    .padding(.horizontal, 16)

                if !pageLoaded {
                    ProgressView("正在加载汽水音乐网页…")
                        .tint(Color.beansAmber)
                }
            }
            .frame(maxHeight: .infinity)

            if !message.isEmpty {
                Text(message)
                    .font(BeansFont.appFont(12))
                    .foregroundStyle(message.hasPrefix("✓") ? Color.beansSage : Color.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }

            Button {
                syncNow()
            } label: {
                HStack(spacing: 6) {
                    if syncing {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(syncing ? "正在读取登录状态…" : "同步登录状态")
                }
                .font(BeansFont.appFont(14, .semibold))
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.beansAmber, in: Capsule())
            }
            .buttonStyle(GlassPressButtonStyle(scale: 0.96))
            .disabled(syncing)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }

    private func syncNow() {
        syncing = true
        message = ""
        readCookies { dict in
            let issue = QishuiMusicAuth.loginValidationMessage(dict)
            guard issue == nil else {
                syncing = false
                message = issue ?? "未读取到登录态"
                return
            }
            QishuiMusicAuth.shared.importCookies(dict)
            syncing = false
            message = "✓ 汽水音乐登录态已保存，正在拉取账号资料…"
            BeansHaptics.success()
            ToastCenter.shared.show("汽水音乐已登录")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                onSuccess()
            }
        }
    }

    /// 从 WKWebView 默认 Cookie 存储读取抖音 / 汽水登录态
    private func readCookies(_ completion: @escaping ([String: String]) -> Void) {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            var dict: [String: String] = [:]
            for cookie in cookies {
                let domain = cookie.domain.lowercased()
                guard domain.contains("qishui.com") || domain.contains("douyin.com") else { continue }
                guard !cookie.name.isEmpty, !cookie.value.isEmpty else { continue }
                dict[cookie.name] = cookie.value
            }
            DispatchQueue.main.async {
                completion(dict)
            }
        }
    }
}

// MARK: - 扫码登录（抖音 passport 共用账号体系）

struct QishuiQRLoginPanel: View {
    @EnvironmentObject private var theme: ThemeStore
    @State private var qr: QishuiMusicAPI.QRLogin?
    @State private var status: QRStatus = .loading
    @State private var timer: Timer?
    @State private var showVerification = false
    let onSuccess: () -> Void

    var body: some View {
        let _ = theme.accent
        VStack(spacing: 18) {
            qrArea
                .frame(width: 240, height: 240)
                .padding(16)
                .background { BeansSurface(shape: RoundedRectangle(cornerRadius: 28, style: .continuous)) }
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 18, y: 8)

            statusView

            Text("扫码登录已改为官方 scan_login 路由。若提示「需要安全验证」，点验证按钮在官方页面完成一次即可；仍不行就用「粘贴 Cookie」导入汽水客户端会话。")
                .font(BeansFont.appFont(11))
                .foregroundStyle(Color.beansComment)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer(minLength: 0)
        }
        .onAppear { startLogin() }
        .onDisappear { timer?.invalidate() }
        .sheet(isPresented: $showVerification) {
            if let url = QishuiPassportWeb.pendingVerificationURL {
                QishuiVerificationSheet(url: url) {
                    startLogin()
                }
            }
        }
    }

    @ViewBuilder
    private var qrArea: some View {
        ZStack {
            if let qr {
                if let imageData = qr.imageData, let image = UIImage(data: imageData) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 210, height: 210)
                } else {
                    QRCodeView(text: qr.scanURL, size: 210)
                }
            } else {
                ProgressView().tint(Color.beansAmber)
            }

            if status == .expired || isError {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 34))
                    Text(isError ? errorText : "二维码已过期")
                        .font(BeansFont.appFont(13))
                    GlassButton(title: "刷新", systemName: "arrow.clockwise", prominent: true) {
                        startLogin()
                    }
                    if QishuiPassportWeb.pendingVerificationURL != nil {
                        GlassButton(title: "去安全验证", systemName: "lock.shield", prominent: false) {
                            showVerification = true
                        }
                    }
                }
                .foregroundStyle(Color.beansLabel)
                .frame(width: 200, height: 200)
                .background(.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var statusView: some View {
        Group {
            switch status {
            case .loading:
                Text("正在生成二维码…")
            case .waiting:
                Label("请使用抖音 App 扫码", systemImage: "qrcode.viewfinder")
            case .scanned:
                Label("已扫码，请在手机上确认登录", systemImage: "checkmark.circle")
            case .success:
                Label("登录成功，正在同步账号…", systemImage: "checkmark.seal.fill")
            case .expired:
                Text("二维码已过期")
            case .error(let text):
                Text(text)
            }
        }
        .font(BeansFont.appFont(13))
        .foregroundStyle(isError ? Color.red.opacity(0.85) : Color.beansComment)
        .multilineTextAlignment(.center)
        .frame(height: 44)
        .padding(.horizontal, 20)
    }

    private var isError: Bool {
        if case .error = status { return true }
        return false
    }

    private var errorText: String {
        if case .error(let text) = status { return text }
        return ""
    }

    private func startLogin() {
        timer?.invalidate()
        timer = nil
        status = .loading
        qr = nil
        Task {
            do {
                let fresh = try await QishuiMusicAPI.shared.fetchQRCode()
                await MainActor.run {
                    qr = fresh
                    status = .waiting
                    startPolling(fresh)
                }
            } catch {
                await MainActor.run { status = .error(error.localizedDescription) }
            }
        }
    }

    private func startPolling(_ login: QishuiMusicAPI.QRLogin) {
        let token = login.token
        let channel = login.channel
        let cookies = login.cookies
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task {
                do {
                    let state = try await QishuiMusicAPI.shared.pollQR(token: token, channel: channel, cookies: cookies)
                    await MainActor.run { handle(state) }
                } catch {
                    BeansLogger.shared.log("汽水轮询失败：\(error.localizedDescription)", level: .debug)
                }
            }
        }
    }

    private func handle(_ state: QishuiMusicAPI.QRState) {
        switch state {
        case .waiting:
            if status == .scanned { status = .waiting }
        case .scanned:
            status = .scanned
        case .expired:
            timer?.invalidate()
            timer = nil
            status = .expired
        case .success(let name):
            timer?.invalidate()
            timer = nil
            status = .success
            BeansHaptics.success()
            ToastCenter.shared.show("汽水音乐已登录：" + name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                onSuccess()
            }
        case .error(let text):
            status = .error(text)
        }
    }
}

// MARK: - 手动粘贴 Cookie（浏览器 F12 复制，最稳的兜底）

struct QishuiCookieImportPanel: View {
    @EnvironmentObject private var theme: ThemeStore
    @State private var cookieText = ""
    @State private var message = ""
    let onSuccess: () -> Void

    var body: some View {
        let _ = theme.accent
        VStack(spacing: 12) {
            Text("在汽水音乐 PC 客户端（或安卓 App 抓包）里登录后，复制请求头里的整段 Cookie（含 sessionid）粘贴到下方。这是目前唯一能拿到汽水会话的方式。")
                .font(BeansFont.appFont(12))
                .foregroundStyle(Color.beansComment)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            TextEditor(text: $cookieText)
                .font(BeansFont.appFont(11, .regular, .monospaced))
                .beansScrollContentBackgroundHidden()
                .padding(10)
                .background { BeansSurface(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(height: 170)
                .padding(.horizontal, 20)

            if !message.isEmpty {
                Text(message)
                    .font(BeansFont.appFont(12))
                    .foregroundStyle(message.hasPrefix("✓") ? Color.beansSage : Color.red.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }

            Button {
                importCookie()
            } label: {
                Label("导入 Cookie", systemImage: "arrow.down.doc")
                    .font(BeansFont.appFont(14, .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.beansAmber, in: Capsule())
            }
            .buttonStyle(GlassPressButtonStyle(scale: 0.96))
            .padding(.horizontal, 20)

            Spacer(minLength: 8)
        }
        .padding(.top, 8)
    }

    private func importCookie() {
        let dict = QishuiMusicAuth.parseCookieHeader(cookieText)
        guard QishuiMusicAuth.loginValidationMessage(dict) == nil else {
            message = "Cookie 里没有 sessionid，请确认复制的是登录成功后的完整 Cookie"
            return
        }
        QishuiMusicAuth.shared.importCookies(dict)
        message = "✓ 汽水音乐登录成功"
        BeansHaptics.success()
        ToastCenter.shared.show("汽水音乐登录成功")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            onSuccess()
        }
    }
}

// MARK: - WKWebView 封装（打开抖音网页版登录页）

struct QishuiWebView: UIViewRepresentable {
    let onLoaded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoaded: onLoaded)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
        if let url = URL(string: "https://www.douyin.com/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onLoaded: () -> Void
        init(onLoaded: @escaping () -> Void) {
            self.onLoaded = onLoaded
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoaded()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onLoaded()
        }
    }
}
