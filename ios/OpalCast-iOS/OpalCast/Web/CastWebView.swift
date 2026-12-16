import SwiftUI
import WebKit

/// SwiftUI 对 WKWebView 的封装：加载 bundle 内 `site/cast/`，注入 Tauri shim 与 Native Bridge。
struct CastWebView: UIViewRepresentable {
    let bridge: NativeBridge
    let trustStore: TrustStore
    let expectedPin: String?

    var queryItems: [URLQueryItem] = []
    var onLoaded: (() -> Void)?
    var onError: ((String) -> Void)?
    var onTrustPrompt: ((String, String, @escaping (Bool) -> Void) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(owner: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(context.coordinator.schemeHandler,
                                          forURLScheme: OpalCastConfig.localScheme)
        configuration.userContentController.add(bridge, name: OpalCastConfig.bridgeName)
        configuration.userContentController.addUserScript(BridgeScript.userScript())
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.bounces = false
        webView.backgroundColor = UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1)

        bridge.attach(webView: webView)
        // 前端连接失败事件转发给当前 CastView 的 onError，确保 stage 视图也能看到错误。
        let coordinator = context.coordinator
        bridge.onConnectionError = { message in
            coordinator.owner.onError?(message)
        }

        var components = URLComponents(string: "\(OpalCastConfig.localScheme)://\(OpalCastConfig.localHost)/index.html")!
        if !queryItems.isEmpty { components.queryItems = queryItems }
        webView.load(URLRequest(url: components.url!))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.owner = self
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: OpalCastConfig.bridgeName)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let schemeHandler = LocalCastSchemeHandler()
        private let verifier: TLSChallengeVerifier
        var owner: CastWebView
        private var pendingChallenge: (challenge: URLAuthenticationChallenge,
                                       completion: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)?

        init(owner: CastWebView) {
            self.owner = owner
            self.verifier = TLSChallengeVerifier(trustStore: owner.trustStore)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(.allow)
        }

        /// 正常情况下页面走本地回环隧道，不会触发自签证书质询。
        /// 这里作为兜底：若某些页面直接访问 https://host:port，仍按指纹 pin 处理。
        func webView(_ webView: WKWebView,
                     didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            switch verifier.decide(challenge: challenge, expectedPin: owner.expectedPin) {
            case .allow:
                if let credential = verifier.credential(for: challenge) {
                    completionHandler(.useCredential, credential)
                } else {
                    completionHandler(.performDefaultHandling, nil)
                }
            case .reject(let reason):
                owner.onError?(reason)
                completionHandler(.cancelAuthenticationChallenge, nil)
            case .askUser(let full, let short):
                pendingChallenge = (challenge, completionHandler)
                owner.onTrustPrompt?(full, short) { [weak self] accepted in
                    guard let self, let pending = self.pendingChallenge else { return }
                    self.pendingChallenge = nil
                    if accepted, let credential = self.verifier.credential(for: pending.challenge) {
                        pending.completion(.useCredential, credential)
                    } else {
                        pending.completion(.cancelAuthenticationChallenge, nil)
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            owner.onLoaded?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            owner.onError?(error.localizedDescription)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            owner.onError?(error.localizedDescription)
        }

        /// 第一版不支持弹窗（单应用浮窗 / /trust 页）；P4 会接入。
        func webView(_ webView: WKWebView,
                     createWebViewWithConfiguration configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }
    }
}
