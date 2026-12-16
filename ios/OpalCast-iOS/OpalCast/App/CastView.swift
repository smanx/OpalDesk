import SwiftUI

struct CastView: View {
    let target: ConnectionTarget
    @ObservedObject var state: AppState

    @State private var trustPrompt: TrustPrompt?
    @State private var errorText: String?
    @Environment(\.dismiss) private var dismiss

    private var queryItems: [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let host = target.host, !host.isEmpty {
            items.append(URLQueryItem(name: "host", value: host))
            items.append(URLQueryItem(name: "port", value: String(target.port)))
        }
        if let pin = target.expectedFingerprint, !pin.isEmpty {
            items.append(URLQueryItem(name: "fp", value: pin))
        }
        items.append(URLQueryItem(name: "role", value: "desktop"))
        // 原生层已在跳转前完成主机可达性验证，这里让前端加载后立即自动建连并显示画面，
        // 而不是停在大厅要求用户再点一次“开始投屏”。
        items.append(URLQueryItem(name: "autoconnect", value: "1"))
        return items
    }

    var body: some View {
        CastWebView(
            bridge: state.bridge,
            trustStore: state.trustStore,
            expectedPin: target.expectedFingerprint,
            queryItems: queryItems,
            onError: { message in
                errorText = message
            },
            onTrustPrompt: { full, short, callback in
                trustPrompt = TrustPrompt(
                    full: full,
                    short: short,
                    title: target.displayName,
                    callback: callback
                )
            }
        )
        .ignoresSafeArea()
        .navigationTitle(target.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("断开") { dismiss() }
            }
        }
        .alert("确认设备证书", isPresented: Binding(
            get: { trustPrompt != nil },
            set: { if !$0 { trustPrompt?.callback(false); trustPrompt = nil } }
        )) {
            Button("取消", role: .cancel) {
                trustPrompt?.callback(false)
                trustPrompt = nil
            }
            Button("信任并连接") {
                if let prompt = trustPrompt {
                    state.trustStore.trust(
                        deviceName: target.displayName,
                        fullFingerprint: prompt.full,
                        host: target.host,
                        port: target.port
                    )
                    state.refreshTrusted()
                    prompt.callback(true)
                }
                trustPrompt = nil
            }
        } message: {
            if let prompt = trustPrompt {
                Text("设备：\(prompt.title)\n证书短指纹：\(prompt.short)\n\n请与主机屏幕上显示的指纹核对，一致后再信任。完整指纹：\(prompt.full)")
            }
        }
        .alert("加载失败", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("返回", role: .cancel) { dismiss() }
        } message: {
            Text(errorText ?? "")
        }
    }
}
