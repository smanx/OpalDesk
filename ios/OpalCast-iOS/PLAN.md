# OpalCast iOS 开发计划（方案 B：WKWebView + 原生能力层）

## 0. 结论先行：为什么这样可以打开"局域网 HTTPS"

网页控制端（`site/cast/`）本身是 GitHub Pages 上的静态站点（合法证书），真正的问题是它要连接
`wss://<局域网IP>:19878/ws`，而主机用的是**自签名证书**。iOS Safari / WKWebView 不信任它。

参考仓库里 Windows 客户端（`windows/src-tauri/src/tls_bridge.rs`）的成熟做法：
**不让 WebView 去信任自签证书**，而是——

1. 原生层在 `127.0.0.1` 上开一个随机端口的明文 WebSocket 中继；
2. 中继用**证书指纹 pin**（叶证书 DER 的 SHA-256）与主机建立 TLS 1.2/1.3 连接；
3. 双向字节透传；
4. 网页只连 `ws://127.0.0.1:<port>/ws`，从头到尾不接触自签证书。

这样既绕开了 iOS 的 HTTPS 限制，又**保持了比浏览器更强的安全性**（浏览器端 JS 根本读不到
TLS 对端证书，只能每次重新确认；原生 App 可以做真正的 TOFU pin）。

---

## 1. 架构总览

```
┌──────────────────────────────────────────────────────────────┐
│ SwiftUI UI                                                   │
│  ContentView → 设备列表 / 信任确认弹窗 / CastView(WKWebView)   │
└───────────────────────────┬──────────────────────────────────┘
                            │
┌───────────────────────────▼──────────────────────────────────┐
│ WKWebView 容器                                               │
│  - WKURLSchemeHandler 加载 bundle 内的 site/cast（无需服务器） │
│  - 文档开始时注入 `__TAURI__` shim → 前端"以为"在桌面客户端里  │
│  - WKScriptMessageHandler 接收 JS→Native invoke               │
└───────────────────────────┬──────────────────────────────────┘
                            │ {command,args,id}
┌───────────────────────────▼──────────────────────────────────┐
│ NativeBridge（命令分发器，对齐 Tauri command 名）              │
│  ├─ 发现      BonjourDiscovery (_opaldesk._tcp)              │
│  ├─ 信任      FingerprintUtil / TrustStore / CertificateProbe │
│  ├─ 隧道      TlsWsTunnel (NWListener + pin TLS + 字节透传)    │
│  ├─ 剪贴板    UIPasteboard                                    │
│  ├─ 文件      分块下载 / 保存 / 打开                          │
│  └─ 设置/日志 UserDefaults / os.Logger                        │
└───────────────────────────┬──────────────────────────────────┘
                            │ pinned TLS 1.2/1.3
                  ┌─────────▼──────────┐
                  │ OpalDesk 主机 :19878 │
                  │ OPD1 二进制协议 / WS │
                  └────────────────────┘
```

### 关键复用点（不重复造轮子）
- `site/cast/` 前端**零改动**：注入 `window.__TAURI__.core.invoke` shim 后，`desktop_bridge.js`
  的 `isTauriDesktop()` 自动返回 true，原生能力全部启用。
- 命令名、payload、TOFU 状态机完全对齐 Windows 版，前端 `evaluateCertificateTrust` /
  `promptTofuConfirmation` 直接可用。
- 指纹算法与 macOS/Windows 完全一致：64 位小写 SHA-256，≥16 位前缀匹配，短码
  `XXXX-XXXX-XXXX-XXXX`。

---

## 2. 阶段划分与验收标准

### P0 — 工程骨架（本次完成）
- [x] 目录结构、`project.yml`（XcodeGen）、`Info.plist`、同步前端脚本
- [x] `FingerprintUtil` / `TrustStore` / 数据模型
- 验收：XcodeGen 生成工程后能在模拟器启动到空壳首页

### P1 — 证书信任核心（本次完成）
- [x] `CertificateProbe`（握手前提取叶证书指纹，立即断开）
- [x] `TLSChallengeVerifier`（备用：WKWebView 直接加载 HTTPS 时的质询处理）
- [x] `TlsWsTunnel`（回环监听 + pin TLS + 双向透传）
- 验收：`start_tls_ws_tunnel` 返回 `ws://127.0.0.1:<port>/ws`，指纹不符时拒绝

### P2 — JS Bridge（本次完成）
- [x] 注入 `window.__TAURI__` / `__TAURI_INTERNALS__` / `event.listen`
- [x] `NativeBridge` 命令分发（发现/信任/隧道/剪贴板/文件/设置/日志）
- 验收：前端 `OpalDesktopBridge.enabled === true`，设备列表非空

### P3 — Web 容器（本次完成）
- [x] `WKURLSchemeHandler` 从 bundle 加载 `site/cast`
- [x] `WKWebView` 封装、导航/加载状态、错误页
- 验收：本地页面正常渲染，ES module / CSS / SVG 全部加载

### P4 — UI 与权限（本次完成）
- [x] 设备列表、手动输入、信任确认弹窗、Cast 全屏页
- [x] `NSLocalNetworkUsageDescription`、`NSBonjourServices`、ATS 回环例外
- 验收：首次连接弹出"本地网络"授权；用户可核对短指纹后确认

### P5 — 能力补齐（骨架已就位，可按需增强）
- [ ] BLE 附近发现（CoreBluetooth，协议常量已由研究确认）
- [ ] 文件下载断点续传、文件窗口（BroadcastChannel 中介）
- [ ] 画中画、后台音频会话、通知
- 验收：按真机实测逐项勾选

### P6 — 兼容性 & 测试
- [x] `FingerprintUtil` 单元测试
- [ ] WebCodecs 能力探测（前端已有 `probeVideoCodecs`，`app.js` 已有 Safari 警告）
- [ ] 真机矩阵：iOS 26+ 完整；iOS 16.4–18.7 部分支持，需实测 H.264/HEVC/AAC
- 验收：目标机型上可解码并显示远端桌面

### P7 — 打包上架
- [ ] 签名 / 团队 ID / Bundle ID
- [ ] App Store 隐私说明：本地网络用途、证书 pin 的安全说明
- 验收：Archive 通过，审核说明中解释"为何需要本地网络与局域网 TLS"

---

## 3. JS ↔ Native 契约

**JS → Native**
```js
window.webkit.messageHandlers.opalNative.postMessage({
  kind: 'invoke', id: 'i1', command: 'start_tls_ws_tunnel',
  args: { host, port, path, expectedFingerprint }, options: null
});
// 回复：window.__opalReceive({kind:'invokeResult', id:'i1', ok:true, result:{...}})
```

**Native → JS 事件**
```js
window.__opalReceive({kind:'event', event:'opaldesk:call-state', payload:{...}});
```
前端通过 `window.__TAURI__.event.listen(event, cb)` 订阅（shim 已实现）。

---

## 3.1 关键命令对应关系（与 Windows 完全一致）

| 前端调用 | Native 实现 |
|---|---|
| `desktop_runtime_info` | 平台/版本/偏好/ADB 状态 |
| `list_mdns_devices` / `refresh_mdns_devices` | `BonjourDiscovery.devices()` / `refresh()` |
| `list_trusted_devices` / `upsert_trusted_device` / `revoke_trusted_device` | `TrustStore` |
| `probe_tls_certificate` | `CertificateProbe` → `{fingerprint}` |
| `start_tls_ws_tunnel` | `TlsWsTunnel` → `{localWsUrl, verifiedFingerprint}` |
| `probe`/`upsert`/`tofu` | 前端 `desktop_bridge_policy.js` 状态机（零改动） |
| `read/write_clipboard_*` | `UIPasteboard` |
| `save_binary_file` / `begin_file_download` / … | 本地文件 + 分块落盘 |
| `get_client_prefs` / `update_client_prefs` | `UserDefaults` |

---

## 4. 风险与应对

| 风险 | 应对 |
|---|---|
| WebCodecs 在 iOS 16.4–18.7 只有部分支持 | 目标 iOS 17+，运行时特性检测 + 旧版降级提示；关键功能在 iOS 26+ 完整可用 |
| `NSAllowsArbitraryLoads` 审核风险 | 不全局放行；仅对 `127.0.0.1` 加 ATS 例外，并说明用于本地隧道 |
| 本地网络权限弹窗 | 配置 `NSLocalNetworkUsageDescription`，首次连接时系统弹窗，用户须同意 |
| App Store 审核对"证书 pin"的理解 | pin 用于增强安全（防中间人），不是绕过；UI 展示短指纹供用户核对 |
| `WKWebView` 的 WebSocket 不经过导航质询代理 | 正是采用回环明文隧道的原因，彻底规避 |
| `window.open` 弹窗（单应用/文件窗口） | `WKUIDelegate.createWebViewWithConfiguration` 支持弹窗；第一版可先禁用并提示 |

---

## 5. 本次交付范围与后续

**本次交付**：P0–P3 全部源码 + 工程配置 + 前端同步脚本 + 单元测试 + 使用说明。
由于当前环境是 Linux 且无 Xcode/Swift，**无法在此编译或在真机验证**；需在 Mac 上
`xcodegen generate` 后用 Xcode 打开、选 Team 签名、真机运行。

**真机必测清单**（见 README）：
1. WebCodecs `VideoDecoder` / AAC `AudioDecoder` 能力
2. mDNS 发现 + 手动地址连接
3. TOFU 首次信任流程与短指纹核对
4. 隧道建立后的视频/音频/触控/剪贴板/文件
5. 本地网络权限弹窗

**后续可做（P4+）**：BLE 附近发现（CoreBluetooth）、单应用浮窗、后台 Companion 连接、
App Store 上架所需的隐私清单与审核说明。
