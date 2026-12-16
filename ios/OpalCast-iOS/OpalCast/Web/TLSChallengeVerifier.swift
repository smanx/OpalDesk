import Foundation
import Security
import WebKit

/// 决定用户是否接受某个 TLS 质询。
public enum TLSDecision {
    /// 指纹匹配已有信任记录或 Bonjour pin，放行。
    case allow(TrustedDevice?)
    /// 需要用户在 UI 上核对短指纹后确认。关联完整指纹与展示用短指纹。
    case askUser(fullFingerprint: String, shortFingerprint: String)
    /// 明确拒绝（指纹不匹配已知 pin / 无证书）。
    case reject(reason: String)
}

/// 处理 WKWebView 的 `didReceive challenge`：
/// 从 `SecTrust` 提取叶证书 DER -> SHA-256 -> 与 TrustStore / Bonjour pin 比对。
/// 绝不无条件信任所有证书。
public final class TLSChallengeVerifier {
    private let trustStore: TrustStore

    public init(trustStore: TrustStore) {
        self.trustStore = trustStore
    }

    /// - Parameters:
    ///   - challenge: WKWebView 给出的认证质询
    ///   - expectedPin: Bonjour TXT 中的指纹前缀（可能为空）
    /// - Returns: 决策；调用方据此调用 `completionHandler`。
    public func decide(challenge: URLAuthenticationChallenge, expectedPin: String?) -> TLSDecision {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return .reject(reason: "对端未提供有效的 TLS 叶证书")
        }

        let der = SecCertificateCopyData(leaf) as Data
        let full = FingerprintUtil.sha256Hex(of: der)

        // 1) 主机端 Bonjour 宣告的指纹前缀优先（TOFU 首次连接）。
        if let expectedPin, !expectedPin.isEmpty,
           FingerprintUtil.matches(actualFullHex: full, expected: expectedPin) {
            return .allow(nil)
        }

        // 2) 已保存的可信记录（完整 64 位 pin），地址变化不影响。
        if let known = trustStore.find(byFingerprint: full) {
            return .allow(known)
        }

        // 3) 未知证书：交给 UI 让用户核对短指纹。
        return .askUser(fullFingerprint: full, shortFingerprint: FingerprintUtil.formatShort(full))
    }

    /// 用户确认后构造凭据。只在明确放行时调用。
    public func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        guard let trust = challenge.protectionSpace.serverTrust else { return nil }
        return URLCredential(trust: trust)
    }
}
