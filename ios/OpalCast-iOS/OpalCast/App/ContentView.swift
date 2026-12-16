import SwiftUI

final class AppState: ObservableObject {
    let trustStore = TrustStore()
    let discovery = BonjourDiscovery()
    let tunnel = TlsWsTunnel()
    lazy var bridge = NativeBridge(trustStore: trustStore, discovery: discovery, tunnel: tunnel)

    @Published var devices: [DiscoveredDevice] = []
    @Published var trusted: [TrustedDevice] = []

    func refreshTrusted() {
        trusted = trustStore.allDevices()
    }
}

struct TrustPrompt: Identifiable {
    let id = UUID()
    let full: String
    let short: String
    let title: String
    let callback: (Bool) -> Void
}

struct ContentView: View {
    @StateObject private var state = AppState()
    @State private var manualHost = ""
    @State private var manualPort = "19878"
    @State private var showManual = false
    @State private var active: ConnectionTarget?
    @State private var isConnecting = false
    @State private var connectError: String?

    var body: some View {
        NavigationStack {
            List {
                if !state.devices.isEmpty {
                    Section("局域网设备") {
                        ForEach(state.devices) { device in
                            Button { connect(to: .discovered(device)) } label: {
                                DeviceRow(title: device.displayName,
                                          subtitle: device.shortFingerprint.isEmpty ? device.model : device.shortFingerprint,
                                          detail: device.host.map { "\($0):\(device.port ?? 19878)" } ?? "mDNS")
                            }
                        }
                    }
                }

                if !state.trusted.isEmpty {
                    Section("已信任设备") {
                        ForEach(state.trusted) { device in
                            Button { connect(to: .trusted(device)) } label: {
                                DeviceRow(title: device.deviceName,
                                          subtitle: device.shortFingerprint,
                                          detail: device.lastHost.map { "\($0):\(device.lastPort ?? 19878)" } ?? "")
                            }
                        }
                        .onDelete { indexSet in
                            for index in indexSet {
                                state.trustStore.remove(deviceId: state.trusted[index].id)
                            }
                            state.refreshTrusted()
                        }
                    }
                }

                Section {
                    Button { showManual = true } label: {
                        Label("手动输入地址", systemImage: "plus.circle")
                    }
                } footer: {
                    Text("连接前会先确认主机在线；连上后请在被控端手机上确认授权请求。")
                }
            }
            .navigationTitle("OpalCast")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { state.discovery.refresh() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .sheet(isPresented: $showManual) {
                ManualConnectView(host: $manualHost, port: $manualPort) { host, port in
                    connect(to: .manual(host: host, port: port, name: nil))
                }
            }
            .navigationDestination(item: $active) { target in
                CastView(target: target, state: state)
            }
            .alert("连接错误", isPresented: Binding(
                get: { connectError != nil },
                set: { if !$0 { connectError = nil } }
            )) {
                Button("好", role: .cancel) { connectError = nil }
            } message: {
                Text(connectError ?? "")
            }
            .overlay {
                if isConnecting {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                            Text("正在确认主机…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
            .onAppear {
                state.discovery.addListener(key: "ui") { list in
                    state.devices = list
                }
                state.discovery.start()
                state.refreshTrusted()
            }
            .onDisappear {
                state.discovery.removeListener(key: "ui")
                state.discovery.stop()
                state.tunnel.closeAll()
            }
        }
    }

    // MARK: - 跳转前只验证主机可达；授权完全交给被控端

    /// 用 TLS 探测确认主机在线（错误 IP / 未开机会在这里失败并提示），随后静默记录
    /// 探测到的证书指纹仅用于 TLS pin。不弹控制端信任框，也不带任何 authToken——
    /// 真正的连接授权由被控端（主机）弹出请求，用户在被控端确认后才建立会话并显示画面。
    private func connect(to target: ConnectionTarget) {
        guard let host = target.host, !host.isEmpty else {
            connectError = "请输入有效的主机地址。"
            return
        }
        let port = target.port
        isConnecting = true
        Task {
            do {
                let probed = try await CertificateProbe.fingerprint(host: host, port: port, timeout: 5)
                let full = FingerprintUtil.normalize(probed)
                await MainActor.run {
                    self.isConnecting = false
                    // 静默记录证书 pin（authToken 留空 => permanent=false => HELLO 不带 token）。
                    self.state.trustStore.trust(
                        deviceName: host,
                        fullFingerprint: full,
                        host: host,
                        port: port
                    )
                    self.state.refreshTrusted()
                    self.active = target
                }
            } catch {
                await MainActor.run {
                    self.isConnecting = false
                    self.connectError = "无法连接 \(host):\(port) — \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct DeviceRow: View {
    let title: String
    let subtitle: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            HStack {
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Text(detail).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ManualConnectView: View {
    @Binding var host: String
    @Binding var port: String
    let connect: (String, UInt16) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("主机地址") {
                    TextField("192.168.1.10 或 [fe80::1]", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                }
                Section {
                    Button("连接") {
                        let parsedPort = UInt16(port).flatMap { $0 > 0 ? $0 : nil } ?? 19878
                        connect(host.trimmingCharacters(in: .whitespaces), parsedPort)
                        dismiss()
                    }
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("连接前会先确认主机是否在线；进入后请在被控端手机上确认授权。")
                }
            }
            .navigationTitle("手动连接")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}