import SwiftUI
import WebKit

/// 可见的官方安全验证页：2046 / 持续 2156 时让用户在真实浏览器里完成验证
struct QishuiVerificationSheet: View {
    @Environment(\.dismiss) private var dismiss

    let url: URL
    var onFinish: () -> Void

    var body: some View {
        NavigationView {
            QishuiVerificationWebView(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("汽水安全验证")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("我已完成") {
                            onFinish()
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
        }
    }
}

private struct QishuiVerificationWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 与登录 WebView 共用持久化仓库，验证产生的 Cookie 才能被登录流程读到
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.url == nil { webView.load(URLRequest(url: url)) }
    }
}
