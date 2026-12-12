import SwiftUI

/// 手动导入汽水 VIP 播放凭证：抓包拿到 MainPlayUrl + PlayAuth 后，本地解密成可播放 m4a
struct QishuiCredentialSheet: View {
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.dismiss) private var dismiss

    @State private var trackIDText = ""
    @State private var urlText = ""
    @State private var authText = ""
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        let _ = theme.accent
        ZStack {
            GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
            VStack(spacing: 14) {
                Capsule()
                    .fill(Color.beansComment.opacity(0.3))
                    .frame(width: 38, height: 4)
                    .padding(.top, 12)

                HStack {
                    Text("粘贴汽水解密凭证")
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

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("汽水 PC 客户端播放 VIP 歌时，用 Fiddler/Charles 抓 `/luna/media-player` 响应，复制 `MainPlayUrl` 与 `PlayAuth` 填到下面。解密结果按歌曲 ID 缓存，之后播放直接命中。")
                            .font(BeansFont.appFont(12))
                            .foregroundStyle(Color.beansComment)
                            .fixedSize(horizontal: false, vertical: true)

                        field("歌曲 ID（track_id）", text: $trackIDText, keyboard: .numberPad)
                        field("音频地址 MainPlayUrl", text: $urlText, keyboard: .URL)
                        field("PlayAuth（spade 串）", text: $authText, keyboard: .default)

                        if !message.isEmpty {
                            Text(message)
                                .font(BeansFont.appFont(12))
                                .foregroundStyle(message.hasPrefix("✓") ? Color.beansSage : Color.red.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Button {
                            decrypt()
                        } label: {
                            HStack(spacing: 8) {
                                if busy {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "lock.open")
                                }
                                Text(busy ? "下载解密中…" : "下载并解密")
                            }
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.beansAmber, in: Capsule())
                        }
                        .buttonStyle(GlassPressButtonStyle(scale: 0.96))
                        .disabled(busy)

                        Text("解密后回播放器重新点这首 VIP 歌即可；换歌或重启 App 后缓存仍有效。")
                            .font(BeansFont.appFont(11))
                            .foregroundStyle(Color.beansComment)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
                .beansScrollIndicatorsHidden()
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(BeansFont.appFont(12, .medium))
                .foregroundStyle(Color.beansComment)
            TextField(title, text: text)
                .font(BeansFont.appFont(13, .regular, .monospaced))
                .keyboardType(keyboard)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(10)
                .background { BeansSurface(shape: RoundedRectangle(cornerRadius: 12, style: .continuous)) }
        }
    }

    private func decrypt() {
        let idText = trackIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trackID = Int(idText), trackID > 0 else {
            message = "歌曲 ID 无效，请填数字 track_id"
            return
        }
        let urlTextTrimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlTextTrimmed), url.scheme?.lowercased().hasPrefix("http") == true else {
            message = "音频地址无效，需要完整 https 链接"
            return
        }
        let auth = authText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !auth.isEmpty else {
            message = "PlayAuth 不能为空"
            return
        }

        busy = true
        message = ""
        Task {
            do {
                let local = try await QishuiAudioDecryptor.shared.localFile(trackID: trackID, remoteURL: url, playAuth: auth)
                await MainActor.run {
                    busy = false
                    message = "✓ 已解密：\(local.lastPathComponent)，回播放器重新点播即可"
                    BeansHaptics.success()
                    ToastCenter.shared.show("汽水 VIP 已解密，重新播放生效")
                }
            } catch {
                await MainActor.run {
                    busy = false
                    message = error.localizedDescription
                }
            }
        }
    }
}
