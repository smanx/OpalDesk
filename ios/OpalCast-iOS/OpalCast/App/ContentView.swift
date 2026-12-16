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
    let host: String
    let port: UInt16
    let callback: (Bool) -> Void
}

/// 手动连接时的首次信任（TOFU）确认。验证阶段已拿到主机证书指纹，
/// 用户核对主机屏幕上的短指纹一致后再放行跳转。
struct ManualTrustCandidate: Identifiable {
    let id = UUID()
    let host: String
    let port: UInt16
    let fullFingerprint: String
    var shortFingerprint: String { FingerprintUtil.formatShort(fullFingerprint) }
}

struct ContentView: View {
    @StateObject private var state = AppState()
    @State private var manualHost = ""
    @State private var manualPort = "19878"
    @State private var showManual = false
    @State private var active: ConnectionTarget?
    @State private var errorText: String?
    @State private var isConnecting = false
    @State private var connectError: String?
    @State private var manualCandidate: ManualTrustCandidate?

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
                    Text("首次连接需要核对主机显示的设备指纹。控制端使用证书指纹信任，IP 变化不会丢失配对。")
                }
            }
            .navigationTitle("OpalCast")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        state.discovery.refresh()
                    } label: {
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
            .alert("确认设备证书（首次连接）", isPresented: Binding(
                get: { manualCandidate != nil },
                set: { if !$0 { manualCandidate = nil } }
            )) {
                Button("取消", role: .cancel) { manualCandidate = nil }
                Button("信任并连接") {
                    if let candidate = manualCandidate { acceptManual(candidate) }
                }
            } message: {
                if let candidate = manualCandidate {
                    Text("主机：\(candidate.host):\(candidate.port)\n证书短指纹：\(candidate.shortFingerprint)\n\n请与主机屏幕上显示的指纹核对，一致后再信任。\n\n完整指纹：\(candidate.fullFingerprint)")
                }
            }
            .overlay {
                if isConnecting {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                            Text("正在验证主机…").font(.subheadline).foregroundStyle(.secondary)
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

    // MARK: - 连接验证（跳转前必须真实连通）

    /// 先用 TLS 探测主机证书，确认主机真实可达且指纹可信后，才允许跳转到投屏页。
    /// 这样错误的 IP / 未开机的主机会在列表页直接报错，而不是跳过去一片空白。
    private func connect(to target: ConnectionTarget) {
        guard let host = target.host, !host.isEmpty else {
            connectError = "请输入有效的主机地址。"
            return
        }
        let port = target.port
        isConnecting = true
        Task {
            do {
                // 真实建立一次 TLS 连接取叶证书指纹；错误 IP 会抛 connectionFailed / timedOut。
                let probed = try await CertificateProbe.fingerprint(host: host, port: port, timeout: 5)
                let full = FingerprintUtil.normalize(probed)

                await MainActor.run {
                    self.isConnecting = false
                    switch target {
                    case .manual:
                        // 手动输入没有预置 pin：先让用户核对指纹（TOFU），确认后才跳转。
                        self.manualCandidate = ManualTrustCandidate(
                            host: host, port: port, fullFingerprint: full
                        )
                    case .discovered(let device):
                        if !device.fingerprintPrefix.isEmpty &&
                           !FingerprintUtil.matches(actualFullHex: full, expected: device.fingerprintPrefix) {
                            self.connectError = "证书指纹不匹配，可能连接到了错误设备。请重新发现设备后再试。"
                            return
                        }
                        self.active = target
                    case .trusted(let device):
                        if !FingerprintUtil.matches(actualFullHex: full, expected: device.certFingerprint) {
                            self.connectError = "设备证书已变更，请核对主机屏幕指纹后重新配对。"
                            return
                        }
                        self.active = target
                    }
                }
            } catch {
                await MainActor.run {
                    self.isConnecting = false
                    self.connectError = "无法连接 \(host):\(port) — \(error.localizedDescription)"
                }
            }
        }
    }

    private func acceptManual(_ candidate: ManualTrustCandidate) {
        state.trustStore.trust(
            deviceName: candidate.host,
            fullFingerprint: candidate.fullFingerprint,
            host: candidate.host,
            port: candidate.port
        )
        state.refreshTrusted()
        manualCandidate = nil
        // 信任写入后跳转；前端会用信任库里的 pin 建立隧道并显示画面。
        active = .manual(host: candidate.host, port: candidate.port, name: nil)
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
                    Text("连接前会先验证主机是否可达，验证通过后才会进入投屏画面。")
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
```