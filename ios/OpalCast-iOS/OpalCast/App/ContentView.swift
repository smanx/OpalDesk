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
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if !state.devices.isEmpty {
                    Section("局域网设备") {
                        ForEach(state.devices) { device in
                            Button {
                                active = .discovered(device)
                            } label: {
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
                            Button {
                                active = .trusted(device)
                            } label: {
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
                    active = .manual(host: host, port: port, name: nil)
                }
            }
            .navigationDestination(item: $active) { target in
                CastView(target: target, state: state)
            }
            .alert("连接错误", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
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
