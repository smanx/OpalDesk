import CryptoKit
import Foundation

/// SHA-256 证书指纹的规范化、格式化与 TOFU 匹配工具。
/// 与 OpalDesk macOS 客户端 `FingerprintUtil` 保持完全一致的语义，
/// 保证 iOS 端与主机端、Windows 端可以互相识别同一份指纹。
public enum FingerprintUtil {
    public static let fullHexLength = 64
    public static let minimumPrefixHexLength = 16

    /// 计算 DER 编码证书的 SHA-256，输出 64 位小写十六进制字符串。
    public static func sha256Hex(of derData: Data) -> String {
        let digest = SHA256.hash(data: derData)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 只保留 ASCII 十六进制字符并转小写。
    public static func normalize(_ raw: String) -> String {
        raw.lowercased().filter { $0.isASCII && $0.isHexDigit }
    }

    public static func isValidFullHex(_ raw: String) -> Bool {
        normalize(raw).count == fullHexLength
    }

    /// 取前 16 位格式化成人类可读的 `XXXX-XXXX-XXXX-XXXX`，用于 UI 核对。
    public static func formatShort(_ raw: String) -> String {
        let hex = normalize(raw).uppercased()
        let prefix = String(hex.prefix(minimumPrefixHexLength))
        guard !prefix.isEmpty else { return "—" }
        var groups: [String] = []
        var index = prefix.startIndex
        while index < prefix.endIndex {
            let next = prefix.index(index, offsetBy: 4, limitedBy: prefix.endIndex) ?? prefix.endIndex
            groups.append(String(prefix[index..<next]))
            index = next
        }
        return groups.joined(separator: "-")
    }

    /// 实际指纹与期望 pin 比对。
    /// - 期望值可以是完整 64 位，也可以是 Bonjour TXT 中 >= 16 位的前缀。
    /// - 比对使用常量时间实现，避免时序侧信道。
    public static func matches(actualFullHex: String, expected: String) -> Bool {
        let actual = normalize(actualFullHex)
        let target = normalize(expected)
        guard actual.count == fullHexLength else { return false }
        guard target.count >= minimumPrefixHexLength && target.count <= fullHexLength else { return false }
        if target.count == fullHexLength {
            return constantTimeEqual(actual, target)
        }
        let actualPrefix = String(actual.prefix(target.count))
        return constantTimeEqual(actualPrefix, target)
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
