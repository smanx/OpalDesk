import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 通过 mDNS `_opaldesk._tcp.local.` 发现局域网内的 OpalDesk 主机。
/// 语义对齐 Windows `mdns.rs` / macOS `BonjourBrowser`：TXT 记录键 name/model/fp/ver。
public final class BonjourDiscovery: NSObject, @unchecked Sendable {
    private let browser = NetServiceBrowser()
    private let lock = NSLock()
    private var services: [String: NetService] = [:]
    private var resolved: [String: DiscoveredDevice] = [:]
    private var listeners: [String: ([DiscoveredDevice]) -> Void] = [:]

    public override init() {
        super.init()
        browser.delegate = self
    }

    /// 多个消费者（UI 与 JS Bridge）可同时订阅设备列表变化。
    public func addListener(key: String, _ callback: @escaping ([DiscoveredDevice]) -> Void) {
        lock.lock()
        listeners[key] = callback
        let current = Array(resolved.values)
        lock.unlock()
        callback(current)
    }

    public func removeListener(key: String) {
        lock.lock()
        listeners.removeValue(forKey: key)
        lock.unlock()
    }

    public func start() {
        browser.searchForServices(ofType: OpalCastConfig.bonjourServiceType, inDomain: "local.")
    }

    public func stop() {
        browser.stop()
        lock.lock()
        services.removeAll()
        resolved.removeAll()
        lock.unlock()
    }

    /// 强制重新浏览：丢弃旧结果并重新发起 mDNS 查询。
    public func refresh() {
        stop()
        start()
    }

    public func devices() -> [DiscoveredDevice] {
        lock.lock(); defer { lock.unlock() }
        return resolved.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func emit() {
        lock.lock()
        let callbacks = Array(listeners.values)
        lock.unlock()
        let list = devices()
        DispatchQueue.main.async {
            callbacks.forEach { $0(list) }
        }
    }

    private func isCurrent(_ service: NetService) -> Bool {
        // 只确认服务仍在当前浏览结果中，避免已移除的服务回调写入列表。
        lock.lock(); defer { lock.unlock() }
        return services[service.name] != nil
    }
}

extension BonjourDiscovery: NetServiceBrowserDelegate {
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        lock.lock()
        services[service.name] = service
        lock.unlock()
        service.delegate = self
        service.resolve(withTimeout: 5)
        if !moreComing { emit() }
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        lock.lock()
        services.removeValue(forKey: service.name)
        resolved.removeValue(forKey: service.name)
        lock.unlock()
        if !moreComing { emit() }
    }

    public func netServiceBrowserDidStopSearch(_ browser: NetServiceBrowser) {}

    public func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        NSLog("[OpalCast] Bonjour search error: \(errorDict)")
    }
}

extension BonjourDiscovery: NetServiceDelegate {
    public func netServiceDidResolveAddress(_ sender: NetService) {
        guard isCurrent(sender) else { return }
        // txtRecordDictionary() 在较新 SDK 中不可用；改用 txtRecordData + dictionary(fromTXTRecord:)
        let txt: [String: String]
        if let txtData = sender.txtRecordData(),
           let raw = NetService.dictionary(fromTXTRecord: txtData) as? [String: Data] {
            txt = raw.mapValues { String(data: $0, encoding: .utf8) ?? "" }
        } else {
            txt = [:]
        }
        let address = Self.preferredIPv4(from: sender.addresses)
        let device = DiscoveredDevice(
            serviceName: sender.name,
            domain: sender.domain,
            displayName: txt["name"] ?? sender.name,
            model: txt["model"] ?? "",
            fingerprintPrefix: txt["fp"] ?? "",
            protocolVersion: txt["ver"] ?? "2",
            host: address,
            port: UInt16(sender.port)
        )
        lock.lock()
        resolved[sender.name] = device
        lock.unlock()
        emit()
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        NSLog("[OpalCast] Bonjour resolve failed for \(sender.name): \(errorDict)")
    }

    private static func preferredIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for address in addresses {
            var raw = address
            let host = raw.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> String? in
                var sockaddr = sockaddr_in()
                withUnsafeMutableBytes(of: &sockaddr) { $0.copyBytes(from: bytes.prefix(MemoryLayout<sockaddr_in>.size)) }
                guard sockaddr.sin_family == sa_family_t(AF_INET) else { return nil }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let ptr = withUnsafePointer(to: &sockaddr.sin_addr) { $0.withMemoryRebound(to: in_addr.self, capacity: 1) { $0 } }
                return inet_ntop(AF_INET, ptr, &buffer, socklen_t(INET_ADDRSTRLEN)) == nil ? nil : String(cString: buffer)
            }
            if let host { return host }
        }
        return nil
    }
}
