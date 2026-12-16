import Foundation

private struct TrustStoreSnapshot: Codable, Sendable {
    var clientId: String
    var devices: [TrustedDevice]
}

/// 线程安全、原子落盘的信任存储。
/// 语义对齐 macOS 端 `TrustStore`：先写盘成功再更新内存，避免 RAM 与磁盘不一致。
public final class TrustStore: @unchecked Sendable {
    private let storageURL: URL
    private let lock = NSLock()
    private var snapshot: TrustStoreSnapshot

    public static func defaultStorageURL() -> URL {
        let dirs = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let base = dirs.first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("OpalCast", isDirectory: true)
            .appendingPathComponent("trust-store.json")
    }

    public init(storageURL: URL = TrustStore.defaultStorageURL()) {
        self.storageURL = storageURL
        self.snapshot = Self.load(from: storageURL)
    }

    public var clientId: String {
        lock.lock(); defer { lock.unlock() }
        return snapshot.clientId
    }

    public func allDevices() -> [TrustedDevice] {
        lock.lock(); defer { lock.unlock() }
        return snapshot.devices.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    }

    public func find(byFingerprint fingerprint: String) -> TrustedDevice? {
        let needle = FingerprintUtil.normalize(fingerprint)
        lock.lock(); defer { lock.unlock() }
        return snapshot.devices.first { FingerprintUtil.matches(actualFullHex: $0.certFingerprint, expected: needle) }
    }

    public func find(host: String, port: UInt16) -> TrustedDevice? {
        lock.lock(); defer { lock.unlock() }
        return snapshot.devices.first { $0.lastHost == host && $0.lastPort == port }
    }

    /// 校验通过（TOFU 建立信任）后调用。写入完整 64 位指纹。
    @discardableResult
    public func trust(
        deviceName: String,
        model: String = "",
        fullFingerprint: String,
        authToken: String = "",
        host: String?,
        port: UInt16
    ) -> TrustedDevice {
        lock.lock()
        let canonical = FingerprintUtil.normalize(fullFingerprint)
        var device = TrustedDevice(
            id: canonical,
            deviceName: deviceName,
            model: model,
            certFingerprint: canonical,
            authToken: authToken,
            lastHost: host,
            lastPort: port
        )
        var devices = snapshot.devices.filter { $0.id != canonical }
        devices.insert(device, at: 0)
        let next = TrustStoreSnapshot(clientId: snapshot.clientId, devices: devices)
        lock.unlock()
        persist(next)
        lock.lock()
        snapshot = next
        lock.unlock()
        return device
    }

    public func touch(deviceId: String, host: String? = nil, port: UInt16? = nil) {
        lock.lock()
        var devices = snapshot.devices
        if let index = devices.firstIndex(where: { $0.id == deviceId }) {
            devices[index].lastConnectedAt = Date()
            if let host { devices[index].lastHost = host }
            if let port { devices[index].lastPort = port }
        }
        let next = TrustStoreSnapshot(clientId: snapshot.clientId, devices: devices)
        lock.unlock()
        persist(next)
        lock.lock()
        snapshot = next
        lock.unlock()
    }

    public func remove(deviceId: String) {
        lock.lock()
        let devices = snapshot.devices.filter { $0.id != deviceId }
        let next = TrustStoreSnapshot(clientId: snapshot.clientId, devices: devices)
        lock.unlock()
        persist(next)
        lock.lock()
        snapshot = next
        lock.unlock()
    }

    private func persist(_ snapshot: TrustStoreSnapshot) {
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: storageURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            // 存储失败不阻止连接；仅记录。生产版可接入 os.Logger。
            NSLog("[OpalCast] trust store persist failed: \(error.localizedDescription)")
        }
    }

    private static func load(from url: URL) -> TrustStoreSnapshot {
        guard let data = try? Data(contentsOf: url) else {
            return TrustStoreSnapshot(clientId: UUID().uuidString.lowercased(), devices: [])
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var decoded = try decoder.decode(TrustStoreSnapshot.self, from: data)
            var seen = Set<String>()
            decoded.devices = decoded.devices.filter {
                let fp = FingerprintUtil.normalize($0.certFingerprint)
                return FingerprintUtil.isValidFullHex(fp) && seen.insert(fp).inserted
            }
            if decoded.clientId.isEmpty {
                decoded.clientId = UUID().uuidString.lowercased()
            }
            return decoded
        } catch {
            // 损坏文件备份后重建，避免反复崩溃。
            let backup = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            return TrustStoreSnapshot(clientId: UUID().uuidString.lowercased(), devices: [])
        }
    }
}
