# 汽水登录第三方说明

- `Beans/QishuiPassportSession.swift` 与 `Beans/QishuiPassportWeb.swift` 的 Passport 会话及扫码流程移植、改写自用户提供的 `Heartbeat-main` 源码，依据 **GNU Affero General Public License v3.0 or later** 使用。完整许可证见仓库根目录 `QISHUI-AGPL-3.0.txt`，源文件保留 SPDX 标识。
- `Beans/QishuiVerificationAssets/react.production.min.js` 与 `react-dom.production.min.js` 为 **React 17.0.2** 官方生产构建，用于加载汽水官方安全验证组件；React 使用 MIT 许可证，脚本内保留原始许可声明。
- 登录、账号校验和歌单同步仅访问 `api.qishui.com` 及汽水官方安全验证所需的域名。不会将账号 Cookie 发送到第三方签名服务。
