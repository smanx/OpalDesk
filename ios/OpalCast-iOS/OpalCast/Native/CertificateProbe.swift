import Foundation
import Network
import Security

public enum CertificateProbeError: Error, LocalizedError {
    case noPeerCertificate
    case timedOut
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noPeerCertificate: return "对端未提供 TLS 叶证书"
        case .timedOut: return "探测证书超时，请确认主机已开启无线大屏服务且处于同一局域网"
        case .connectionFailed(let reason): return "连接失败：\(reason)"
        }
    }
}

/// 在真正发送任何 OpalCast 字节之前，短暂连接主机 TLS 端口，
/// 取出叶证书的完整 SHA-256 指纹，然后立即中断握手。
/// 与 macOS `OpalCastTLSConfiguration.probeCertificateFingerprint` 行为一致。
public enum CertificateProbe {
    public static func fingerprint(host: String, port: UInt16, timeout: Double = 5) async throws -> String {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host),
                                           port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: 19878))
        return try await fingerprint(endpoint: endpoint, timeout: timeout)
    }

    public static func fingerprint(endpoint: NWEndpoint, timeout: Double = 5) async throws -> String {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var connection: NWConnection?
            var timeoutTask: Task<Void, Never>?
        }
        let box = Box()
        let queue = DispatchQueue(label: "io.github.lengsukq.opalcast.cert-probe", qos: .userInitiated)

        return try await withCheckedThrowingContinuation { continuation in
            func finish(_ result: Result<String, Error>) {
                let resources: (NWConnection?, Task<Void, Never>?)? = box.lock.withLock {
                    guard !box.finished else { return nil }
                    box.finished = true
                    let c = box.connection
                    let t = box.timeoutTask
                    box.connection = nil
                    box.timeoutTask = nil
                    return (c, t)
                }
                guard let (connection, task) = resources else { return }
                task?.cancel()
                connection?.cancel()
                continuation.resume(with: result)
            }

            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, verifyComplete in
                // 永远拒绝握手：探测阶段不允许任何业务数据离开设备。
                verifyComplete(false)
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      let leaf = chain.first else {
                    finish(.failure(CertificateProbeError.noPeerCertificate))
                    return
                }
                let der = SecCertificateCopyData(leaf) as Data
                finish(.success(FingerprintUtil.sha256Hex(of: der)))
            }, queue)

            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = max(1, Int(ceil(timeout)))
            let params = NWParameters(tls: tls, tcp: tcp)
            let connection = NWConnection(to: endpoint, using: params)

            box.lock.withLock {
                box.connection = connection
                box.timeoutTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(timeout, 0.5) * 1_000_000_000))
                    } catch { return }
                    finish(.failure(CertificateProbeError.timedOut))
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .failed(let error):
                    finish(.failure(CertificateProbeError.connectionFailed(error.localizedDescription)))
                case .waiting(let error):
                    finish(.failure(CertificateProbeError.connectionFailed(error.localizedDescription)))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
