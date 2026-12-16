# OpalCast iOS（方案 B：WKWebView + 原生能力层）

把 OpalDesk 的 `site/cast/` 网页控制端装进 iOS App，并用 Swift 原生层补上浏览器做不到的能力：
**局域网发现、TLS 证书指纹信任、本地回环隧道、剪贴板与文件**。

详细设计与阶段划分见 [PLAN.md](./PLAN.md)。

## 原理（一句话）

不是让 WKWebView 去信任自签证书，而是原生层在 `127.0.0.1` 开一个明文 WebSocket 中继，
由原生层用**证书指纹 pin**跟主机建立 TLS 1.2/1.3，再双向透传字节。网页只连
`ws://127.0.0.1:<port>/ws`，永远碰不到自签证书。这就是上游 Windows 客户端的做法。

前端 `site/cast/` 通过注入的 `window.__TAURI__` shim 以为自己运行在桌面客户端里，
`OpalDesktopBridge` 自动启用，设备列表 / TOFU 确认 / 隧道/文件/剪贴板全部走原生。

## 目录

```
OpalCast-iOS/
├── PLAN.md                     开发计划
├── project.yml                 XcodeGen 工程定义
├── scripts/sync-frontend.sh    从 OpalDesk 同步 site/cast/ 到 Bundle
├── OpalCast/
│   ├── App/                    SwiftUI 页面（设备列表 / 信任确认 / Cast 页）
│   ├── Web/                    WKWebView、JS Bridge shim、本地 scheme、质询兜底
│   ├── Native/                 指纹、信任存储、mDNS、证书探测、pin TLS 隧道
│   ├── Tests/                  （见 OpalCastTests/）
│   └── Resources/cast/         同步过来的网页前端（生成，勿手改）
└── OpalCastTests/              纯逻辑单元测试
```

## 构建（需要 Mac + Xcode）

前置条件：

- macOS + Xcode 16+（含 iOS 17+ SDK）
- `xcodegen`（`brew install xcodegen`）
- 本机另有一份 OpalDesk 仓库，默认在 `../OpalDesk`

```bash
cd OpalCast-iOS

# 1) 同步网页前端（会写入 OpalCast/Resources/cast/）
./scripts/sync-frontend.sh
# 若 OpalDesk 不在 ../OpalDesk：
# OPALDESK_ROOT=/path/to/OpalDesk ./scripts/sync-frontend.sh

# 2) 生成 Xcode 工程
xcodegen generate

# 3) 打开并在 Xcode 里设置 Signing Team
open OpalCast.xcodeproj
```

选择你的 iPhone/iPad 作为目标设备（模拟器无法做 mDNS 局域网发现），按 ⌘R 运行。

> 当前源码在 Linux 环境下编写，无法在此编译；首次在 Xcode 打开时如有 Swift 版本/Signing 提示，
> 按 Xcode 指引处理即可。若 `Bundle identifier` 冲突，改 `project.yml` 里的 `CFBundleIdentifier`。

## GitHub 自动打包到 Release

仓库根目录的 `.github/workflows/ios-release.yml` 支持两种触发方式：

1. **推送 tag**：`git tag ios-v0.1.0 && git push origin ios-v0.1.0`
2. **手动触发**：GitHub 仓库 → Actions → "OpalCast iOS Release" → Run workflow，填写标签（如 `ios-v0.1.0`）

流程：macOS Runner → 同步 `site/cast/` → `xcodegen generate` → `xcodebuild` → 打包 IPA →
上传 Artifact 并发布到 GitHub Release。

默认产出**未签名 IPA**（可用 Sideloadly / AltStore 重签安装）。如需已签名 IPA，在仓库
Settings → Secrets and variables → Actions 中配置：

| Secret | 说明 |
|---|---|
| `IOS_P12_BASE64` | 签名证书 p12 的 base64 |
| `IOS_P12_PASSWORD` | p12 密码 |
| `IOS_PROVISIONING_PROFILE_BASE64` | 描述文件 base64（可选） |
| `IOS_TEAM_ID` | Developer Team ID |
| `IOS_CODE_SIGN_IDENTITY` | 如 `iPhone Developer`（可选） |
| `IOS_PROVISIONING_PROFILE_SPECIFIER` | 描述文件名称（可选） |
| `IOS_KEYCHAIN_PASSWORD` | 临时钥匙串密码（可选） |

本地也可直接打包：`./scripts/build-ipa.sh 0.1.0 1`。

## 权限说明（Info.plist 已配置）

- `NSLocalNetworkUsageDescription`：首次连接时系统弹「本地网络」授权，必须同意。
- `NSBonjourServices`：`_opaldesk._tcp`，用于 mDNS 发现。
- `NSAppTransportSecurity`：全局仍禁明文；只对 `127.0.0.1` / `localhost` 开例外，供本地隧道使用。

没有使用 `NSAllowsArbitraryLoads = true`，避免 App Store 审核风险。

## 真机验收清单

1. WebCodecs：前端顶部徽标显示 `VideoDecoder` / `AAC AudioDecoder` 可用（iOS 26+ 完整；16.4–18.7 部分支持，需实测 H.264/HEVC/AAC）。
2. mDNS 发现：首页能列出同一局域网的 OpalDesk 主机；手动地址 `192.168.x.x:19878` 也能连。
3. TOFU：首次连接弹出短指纹 `XXXX-XXXX-XXXX-XXXX`，与主机屏幕核对后信任。
4. 隧道：连接成功后网页日志/ws 地址为 `ws://127.0.0.1:<port>/ws`。
5. 功能：视频、音频、触控/键鼠、剪贴板、文件传输。
6. 地址变化：主机换 IP 后，已信任设备仍可直接连接（指纹绑定，非地址绑定）。

## 已知限制 / 后续（P4+）

- 单应用浮窗、设备文件窗口（`window.open` 弹窗）第一版未接入（P4）。
- BLE 附近发现（CoreBluetooth）返回 `supported: false`（P4）。
- 后台 Companion 长连接、画中画、通知增强尚未实现（P4）。
- 旧 iOS 上 WebCodecs 不完整时，视频可能不可用；前端已有降级提示。

## 安全说明

- 信任基于叶证书 DER 的 SHA-256（64 位小写 hex），兼容上游 ≥16 位前缀匹配与短码展示。
- 只有在指纹匹配（mDNS 宣告前缀或已保存完整 pin）或用户明确核对短指纹后，才放行 TLS。
- 凭据（authToken）只存原生 TrustStore，不写入浏览器 localStorage；与上游行为一致。
