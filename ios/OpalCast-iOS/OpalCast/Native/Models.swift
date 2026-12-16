import Foundation

/// 已配对的可信 OpalDesk 主机记录。字段与 macOS `TrustedDevice` 对齐。
public struct TrustedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var deviceName: String
    public var model: String
    public var certFingerprint: String
    public var authToken: String
    public var lastHost: String?
    public var lastPort: UInt16?
    public var trustedAt: Date
    public var lastConnectedAt: Date

    public init(
        id: String,
        deviceName: String,
        model: String = "",
        certFingerprint: String,
        authToken: String = "",
        lastHost: String? = nil,
        lastPort: UInt16? = nil,
        trustedAt: Date = Date(),
        lastConnectedAt: Date = Date()
    ) {
        self.id = id
        self.deviceName = deviceName
        self.model = model
        self.certFingerprint = FingerprintUtil.normalize(certFingerprint)
        self.authToken = authToken
        self.lastHost = lastHost
        self.lastPort = lastPort
        self.trustedAt = trustedAt
        self.lastConnectedAt = lastConnectedAt
    }

    public var shortFingerprint: String {
        FingerprintUtil.formatShort(certFingerprint)
    }
}

/// Bonjour 发现到的主机。
public struct DiscoveredDevice: Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let serviceName: String
    public let domain: String
    public let displayName: String
    public let model: String
    /// 来自 TXT 记录 `fp` 的指纹前缀（>=16 位）。
    public let fingerprintPrefix: String
    public let protocolVersion: String
    /// 解析出的主机地址（当可解析时）。用于拼接连接 URL。
    public var host: String?
    public var port: UInt16?

    public init(
        serviceName: String,
        domain: String,
        displayName: String,
        model: String,
        fingerprintPrefix: String,
        protocolVersion: String,
        host: String? = nil,
        port: UInt16? = nil
    ) {
        self.id = "\(serviceName).\(domain)"
        self.serviceName = serviceName
        self.domain = domain
        self.displayName = displayName.isEmpty ? serviceName : displayName
        self.model = model
        self.fingerprintPrefix = FingerprintUtil.normalize(fingerprintPrefix)
        self.protocolVersion = protocolVersion
        self.host = host
        self.port = port
    }

    public var shortFingerprint: String {
        FingerprintUtil.formatShort(fingerprintPrefix)
    }
}

/// 连接目标：已发现设备、手动输入地址，或最近一次连接。
public enum ConnectionTarget: Sendable, Equatable, Identifiable, Hashable {
    case discovered(DiscoveredDevice)
    case manual(host: String, port: UInt16, name: String?)
    case trusted(TrustedDevice)

    public var id: String {
        switch self {
        case .discovered(let device): return "discovered:" + device.id
        case .manual(let host, let port, _): return "manual:\(host):\(port)"
        case .trusted(let device): return "trusted:" + device.id
        }
    }

    /// navigationDestination(item:) 要求 D: Hashable。关联值中的 TrustedDevice
    /// 并非 Hashable，因此基于唯一 id 手动实现，避免强制所有关联值 Hashable。
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public var displayName: String {
        switch self {
        case .discovered(let device): return device.displayName
        case .manual(let host, let port, let name): return name ?? "\(host):\(port)"
        case .trusted(let device): return device.deviceName
        }
    }

    public var host: String? {
        switch self {
        case .discovered(let device): return device.host
        case .manual(let host, _, _): return host
        case .trusted(let device): return device.lastHost
        }
    }

    public var port: UInt16 {
        switch self {
        case .discovered(let device): return device.port ?? OpalCastConfig.defaultWifiPort
        case .manual(_, let port, _): return port
        case .trusted(let device): return device.lastPort ?? OpalCastConfig.defaultWifiPort
        }
    }

    /// 用于 TLS pin 的期望指纹（可能是完整 64 位或 TXT 前缀）。
    public var expectedFingerprint: String? {
        switch self {
        case .discovered(let device):
            return device.fingerprintPrefix.isEmpty ? nil : device.fingerprintPrefix
        case .manual:
            return nil
        case .trusted(let device):
            return device.certFingerprint
        }
    }
}

public enum OpalCastConfig {
    public static let bonjourServiceType = "_opaldesk._tcp"
    public static let defaultWifiPort: UInt16 = 19878
    /// App 本地承载 Web UI 使用的自定义 scheme（WKURLSchemeHandler）。
    public static let localScheme = "opalcast"
    public static let localHost = "local"
    /// JS -> Native 以及 Native -> JS 共用的 message handler 名称。
    public static let bridgeName = "opalNative"
}
