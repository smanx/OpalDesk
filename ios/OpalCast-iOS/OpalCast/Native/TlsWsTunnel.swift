import Foundation
import Network
import Security

/// 本地WebSocket隧道信息。Web UI 只连接 `ws://127.0.0.1:<localPort>/ws`。
public struct LocalWsTunnelInfo: Codable, Sendable {
    public let localPort: UInt16
    public let localWsUrl: String
    public let verifiedFingerprint: String
    public let shortFingerprint: String

    public init(localPort: UInt16, path: String, verifiedFingerprint: String) {
        self.localPort = localPort
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        self.localWsUrl = "ws://127.0.0.1:\(localPort)\(normalizedPath)"
        self.verifiedFingerprint = verifiedFingerprint
        self.shortFingerprint = FingerprintUtil.formatShort(verifiedFingerprint)
    }
}

public enum TunnelError: Error, LocalizedError {
    case fingerprintMismatch(expected: String, actual: String)
    case listenerFailed(String)
    case invalidFingerprint

    public var errorDescription: String? {
        switch self {
        case let .fingerprintMismatch(expected, actual):
            return "TLS 证书指纹不匹配（预期 \(FingerprintUtil.formatShort(expected))，实际 \(FingerprintUtil.formatShort(actual))），已中止以防中间人攻击"
        case .listenerFailed(let reason): return "本地隧道启动失败：\(reason)"
        case .invalidFingerprint: return "缺少有效的 64 位证书指纹"
        }
    }
}

/// 与 Windows `tls_bridge.rs` 同构的本地回环中继：
/// 1. 在 127.0.0.1 上监听随机端口；
/// 2. 每个接入连接都用「叶证书 SHA-256 pin」建立到主机的 TLS 1.2/1.3 连接；
/// 3. 双向字节透传。Web UI 只看到明文 ws://127.0.0.1，从未接触自签证书。
public final class TlsWsTunnel: @unchecked Sendable {
    private final class ActiveTunnel {
        let listener: NWListener
        let fingerprint: String
        let queue: DispatchQueue
        var relays: [ObjectIdentifier: PinnedRelay] = [:]

        init(listener: NWListener, fingerprint: String, queue: DispatchQueue) {
            self.listener = listener
            self.fingerprint = fingerprint
            self.queue = queue
        }

        func cancelRelays() {
            relays.values.forEach { $0.forceClose() }
            relays.removeAll()
        }
    }

    private let lock = NSLock()
    private var tunnels: [String: ActiveTunnel] = [:]
    private let verifyQueue = DispatchQueue(label: "io.github.lengsukq.opalcast.tls-verify", qos: .userInitiated)
    private let relayQueue = DispatchQueue(label: "io.github.lengsukq.opalcast.tls-relay", qos: .userInitiated, attributes: .concurrent)

    public init() {}

    /// 关闭某个指纹对应的隧道。
    public func close(fingerprint: String) {
        let key = FingerprintUtil.normalize(fingerprint)
        lock.lock()
        let tunnel = tunnels.removeValue(forKey: key)
        lock.unlock()
        tunnel?.listener.cancel()
        tunnel?.cancelRelays()
    }

    public func closeAll() {
        lock.lock()
        let all = Array(tunnels.values)
        tunnels.removeAll()
        lock.unlock()
        all.forEach {
            $0.listener.cancel()
            $0.cancelRelays()
        }
    }

    public func ensureTunnel(host: String, port: UInt16, path: String, expectedFingerprint: String) async throws -> LocalWsTunnelInfo {
        guard FingerprintUtil.isValidFullHex(expectedFingerprint) else {
            throw TunnelError.invalidFingerprint
        }
        let pin = FingerprintUtil.normalize(expectedFingerprint)

        // 已存在同一指纹的有效隧道直接复用。
        if let existing = lock.withLock({ tunnels[pin] }) {
            return LocalWsTunnelInfo(localPort: existing.listener.port?.rawValue ?? 0,
                                     path: path,
                                     verifiedFingerprint: pin)
        }

        // 关闭旧隧道（指纹变更时）。
        let stale = lock.withLock { () -> [ActiveTunnel] in
            let old = Array(tunnels.values).filter { $0.fingerprint != pin }
            tunnels = tunnels.filter { $0.value.fingerprint == pin }
            return old
        }
        stale.forEach { $0.listener.cancel() }

        let tunnel = try await startListener(pin: pin, host: host, port: port)
        return LocalWsTunnelInfo(localPort: tunnel.listener.port?.rawValue ?? 0,
                                 path: path,
                                 verifiedFingerprint: pin)
    }

    private func startListener(pin: String, host: String, port: UInt16) async throws -> ActiveTunnel {
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw TunnelError.listenerFailed(error.localizedDescription)
        }

        let tunnel = ActiveTunnel(listener: listener, fingerprint: pin, queue: relayQueue)

        listener.newConnectionHandler = { [weak self, weak tunnel] local in
            guard let self, let tunnel else { return }
            let id = ObjectIdentifier(local)
            let relay = PinnedRelay(local: local,
                                    host: host,
                                    port: port,
                                    pin: pin,
                                    verifyQueue: self.verifyQueue,
                                    queue: self.relayQueue,
                                    onError: nil,
                                    onFinish: { [weak self, weak tunnel] in
                                        guard let self, let tunnel else { return }
                                        self.lock.lock()
                                        tunnel.relays.removeValue(forKey: id)
                                        self.lock.unlock()
                                    })
            relay.start()
            self.lock.lock()
            tunnel.relays[id] = relay
            self.lock.unlock()
        }

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard !resumed else { return }
                    resumed = true
                    guard let self else {
                        continuation.resume(throwing: TunnelError.listenerFailed("deallocated"))
                        return
                    }
                    self.lock.lock()
                    self.tunnels[pin] = tunnel
                    self.lock.unlock()
                    continuation.resume(returning: tunnel)
                case .failed(let error):
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: TunnelError.listenerFailed(error.localizedDescription))
                case .cancelled:
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: TunnelError.listenerFailed("cancelled"))
                default:
                    break
                }
            }
            listener.start(queue: tunnel.queue)
        }
    }
}

/// 单条连接的 pin TLS 中继。
private final class PinnedRelay {
    private let local: NWConnection
    private let remote: NWConnection
    private let queue: DispatchQueue
    private let onFinish: () -> Void
    private var closed = false

    init(local: NWConnection,
         host: String,
         port: UInt16,
         pin: String,
         verifyQueue: DispatchQueue,
         queue: DispatchQueue,
         onError: ((Error) -> Void)?,
         onFinish: @escaping () -> Void) {
        self.local = local
        self.queue = queue
        self.onFinish = onFinish
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                onError?(TunnelError.fingerprintMismatch(expected: pin, actual: ""))
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let actual = FingerprintUtil.sha256Hex(of: der)
            let ok = FingerprintUtil.matches(actualFullHex: actual, expected: pin)
            complete(ok)
            if !ok { onError?(TunnelError.fingerprintMismatch(expected: pin, actual: actual)) }
        }, verifyQueue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        self.remote = NWConnection(to: .hostPort(host: NWEndpoint.Host(host),
                                                 port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: 19878)),
                                   using: params)
    }

    func start() {
        local.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        remote.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        local.start(queue: queue)
        remote.start(queue: queue)
        pump(from: local, to: remote)
        pump(from: remote, to: local)
    }

    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, contentContext: .defaultMessage, isComplete: false,
                                 completion: .contentProcessed { _ in
                                    self.pump(from: source, to: destination)
                                 })
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.pump(from: source, to: destination)
            }
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        local.cancel()
        remote.cancel()
        onFinish()
    }

    func forceClose() {
        close()
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
