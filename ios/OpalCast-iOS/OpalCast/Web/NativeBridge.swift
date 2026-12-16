import Foundation
import UIKit
import UserNotifications
import WebKit

/// JS ↔ Native 命令分发器。命令名与 Windows `desktop_bridge.js` / `generate_handler!` 对齐，
/// 这样 `site/cast/` 前端无需任何修改即可获得原生能力。
public final class NativeBridge: NSObject, WKScriptMessageHandler, @unchecked Sendable {
    private let trustStore: TrustStore
    private let discovery: BonjourDiscovery
    private let tunnel: TlsWsTunnel
    private weak var webView: WKWebView?

    private let lock = NSLock()
    private var handovers: [String: (token: String, expiry: Date)] = [:]
    private var logs: [[String: Any]] = []
    private var downloadSessions: [String: URL] = [:]

    private let prefsKey = "opalcast-ios-prefs-v1"

    /// 前端连接失败时通过 emit 事件回传，由 CastWebView 转成原生错误提示。
    public var onConnectionError: ((String) -> Void)?

    public init(trustStore: TrustStore, discovery: BonjourDiscovery, tunnel: TlsWsTunnel) {
        self.trustStore = trustStore
        self.discovery = discovery
        self.tunnel = tunnel
    }

    public func attach(webView: WKWebView) {
        self.webView = webView
        discovery.addListener(key: "native-bridge") { [weak self] _ in
            self?.sendEvent(name: "opaldesk:mdns-updated", payload: nil)
        }
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(_ userContentController: WKUserContentController,
                                      didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "invoke":
            let id = (body["id"] as? String) ?? ""
            let command = (body["command"] as? String) ?? ""
            let args = (body["args"] as? [String: Any]) ?? [:]
            Task {
                do {
                    let result = try await dispatch(command: command, args: args)
                    await MainActor.run { self.resolve(id: id, result: result) }
                } catch {
                    await MainActor.run { self.reject(id: id, error: error) }
                }
            }
        case "emit":
            if let event = body["event"] as? String {
                // 前端把连接失败原因回传，让原生层在 stage 视图也能显示错误。
                if event == "opaldesk:native-connection-error" {
                    let message = (body["payload"] as? [String: Any])?["message"] as? String
                        ?? (body["payload"] as? String)
                        ?? "连接失败"
                    DispatchQueue.main.async { [weak self] in
                        self?.onConnectionError?(message)
                    }
                    return
                }
                sendEvent(name: event, payload: body["payload"])
            }
        default:
            break
        }
    }

    // MARK: - 回复 JS

    private func resolve(id: String, result: Any) {
        let value: Any = JSONSerialization.isValidJSONObject(result) ? result : String(describing: result)
        send([ "kind": "invokeResult", "id": id, "ok": true, "result": value ])
    }

    private func reject(id: String, error: Error) {
        let ns = error as NSError
        send([
            "kind": "invokeResult", "id": id, "ok": false,
            "error": ns.localizedDescription,
            "errorCode": ns.code
        ])
    }

    /// 原生主动推送事件，前端通过 `__TAURI__.event.listen` 接收。
    public func sendEvent(name: String, payload: Any?) {
        var message: [String: Any] = ["kind": "event", "event": name]
        message["payload"] = payload ?? NSNull()
        send(message)
    }

    private func send(_ message: [String: Any]) {
        let script = BridgeScript.receiveCall(message: message)
        if Thread.isMainThread {
            webView?.evaluateJavaScript(script, completionHandler: nil)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.webView?.evaluateJavaScript(script, completionHandler: nil)
            }
        }
    }

    // MARK: - 命令分发

    private func dispatch(command: String, args: [String: Any]) async throws -> Any {
        switch command {
        // ---- 运行时 / 设置 ----
        case "desktop_runtime_info":
            return [
                "platform": "ios",
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1",
                "prefs": currentPrefs(),
                "adb": adbStatus()
            ]
        case "get_client_prefs":
            return currentPrefs()
        case "update_client_prefs":
            return updatePrefs(args["patch"] as? [String: Any] ?? [:])

        // ---- 设备发现 ----
        case "list_mdns_devices":
            return discovery.devices().map(Self.deviceDict)
        case "refresh_mdns_devices":
            discovery.refresh()
            try await Task.sleep(nanoseconds: 600_000_000)
            return discovery.devices().map(Self.deviceDict)

        // ---- 信任存储 ----
        case "list_trusted_devices":
            return trustStore.allDevices().map(Self.trustedDict)
        case "upsert_trusted_device":
            return upsertTrusted(args["device"] as? [String: Any] ?? [:])
        case "revoke_trusted_device":
            trustStore.remove(deviceId: String(value: args["id"]))
            return ["ok": true]
        case "stage_cast_handover":
            return stageHandover(fingerprint: String(value: args["fingerprint"]),
                                 token: String(value: args["token"]))
        case "take_cast_handover":
            return takeHandover(fingerprint: String(value: args["fingerprint"]))

        // ---- TLS / 隧道（核心）----
        case "probe_tls_certificate":
            let host = String(value: args["host"])
            let port = UInt16((args["port"] as? Int) ?? 19878) ?? 19878
            let timeoutMs = (args["timeoutMs"] as? Int) ?? 4500
            let fingerprint = try await CertificateProbe.fingerprint(host: host, port: port,
                                                                     timeout: Double(timeoutMs) / 1000.0)
            return [
                "host": host, "port": Int(port),
                "fingerprint": fingerprint,
                "shortFingerprint": FingerprintUtil.formatShort(fingerprint)
            ]
        case "start_tls_ws_tunnel":
            let host = String(value: args["host"])
            let port = UInt16((args["port"] as? Int) ?? 19878) ?? 19878
            let path = String(value: args["path"]).isEmpty ? "/ws" : String(value: args["path"])
            let pin = String(value: args["expectedFingerprint"])
            // 若前端只给了 mDNS 前缀，则从信任存储升级为完整 64 位 pin（防降级）。
            let expected = trustStore.find(byFingerprint: pin)?.certFingerprint ?? pin
            let info = try await tunnel.ensureTunnel(host: host, port: port, path: path,
                                                     expectedFingerprint: expected)
            return [
                "localPort": Int(info.localPort),
                "localWsUrl": info.localWsUrl,
                "verifiedFingerprint": info.verifiedFingerprint,
                "shortFingerprint": info.shortFingerprint
            ]
        case "close_tls_ws_tunnel":
            tunnel.close(fingerprint: String(value: args["expectedFingerprint"]))
            return ["ok": true]

        // ---- 剪贴板 ----
        case "read_clipboard_text":
            return UIPasteboard.general.string ?? ""
        case "write_clipboard_text":
            UIPasteboard.general.string = String(value: args["text"])
            return ["ok": true]
        case "write_clipboard_png":
            writeClipboardPNG(args)
            return ["ok": true]

        // ---- 文件 ----
        case "save_binary_file":
            return saveBinaryFile(args)
        case "begin_file_download":
            return beginDownload(args)
        case "write_file_download_chunk":
            return writeChunk(args)
        case "file_download_checkpoint":
            return checkpoint(args)
        case "suspend_file_download":
            return ["ok": true]
        case "finish_file_download":
            return finishDownload(args)
        case "abort_file_download":
            return abortDownload(args)
        case "remove_temp_preview_file":
            removeTempPreview(path: String(value: args["path"]))
            return ["ok": true]
        case "reveal_in_explorer", "open_file_in_os":
            return Self.stubResult()
        case "open_shared_web_link":
            openWebLink(String(value: args["url"]))
            return ["ok": true]

        // ---- 日志 / 诊断 ----
        case "append_client_log":
            appendLog(args)
            return ["ok": true]
        case "get_client_logs":
            return lock.withLock { logs }
        case "clear_client_logs":
            lock.lock(); logs.removeAll(); lock.unlock()
            return ["ok": true]
        case "build_diagnostic_report":
            return ["content": "OpalCast iOS diagnostics", "ok": true]
        case "export_diagnostic_report":
            return ["ok": true]

        // ---- ADB / USB（iOS 不适用，但保持协议形状）----
        case "get_adb_status", "set_custom_adb_path":
            return adbStatus()
        case "list_adb_devices", "scan_usb_tether_devices":
            return []
        case "adb_bootstrap_and_forward":
            throw BridgeError.unsupported("iOS 不支持 ADB 转发")

        // ---- 窗口 / 通知 / 反馈（第一版骨架）----
        case "open_standalone_window", "open_device_files_window":
            throw BridgeError.unsupported("单应用浮窗/文件窗口将在 P4 支持")
        case "list_standalone_windows", "list_app_shortcuts":
            return []
        case "get_call_hud_state":
            return ["active": false]
        case "update_call_hud_state", "hide_call_hud", "dispatch_call_hud_action",
             "set_current_window_size", "set_current_window_fullscreen", "get_current_window_fullscreen",
             "set_current_window_always_on_top", "get_current_window_always_on_top",
             "find_current_window_always_on_top", "set_standalone_window_always_on_top",
             "close_current_window", "focus_standalone_window", "close_standalone_window",
             "close_all_standalone_windows",
             "update_tray_status", "create_app_shortcut", "remove_app_shortcut",
             "register_url_protocol", "trigger_ble_hotspot":
            return Self.stubResult()
        case "send_native_notification":
            sendNotification(title: String(value: args["title"]), body: String(value: args["body"]))
            return ["ok": true]
        case "scan_ble_nearby":
            return ["supported": false, "devices": [], "note": "iOS BLE 附近发现将在 P4 支持"]
        case "cast_check_update":
            return ["available": false]
        case "cast_download_update", "cast_cancel_update":
            return Self.stubResult()
        case "get_feedback_state", "submit_feedback_report", "refresh_feedback_statuses",
             "lookup_feedback_by_code", "remove_feedback_record", "clear_feedback_history":
            return Self.stubResult()

        default:
            throw BridgeError.unsupported("未知命令: \(command)")
        }
    }

    // MARK: - 具体命令实现

    private func currentPrefs() -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: prefsKey) ?? [:]
    }

    private func updatePrefs(_ patch: [String: Any]) -> [String: Any] {
        var prefs = currentPrefs()
        for (key, value) in patch {
            if value is NSNull { prefs.removeValue(forKey: key) } else { prefs[key] = value }
        }
        UserDefaults.standard.set(prefs, forKey: prefsKey)
        return prefs
    }

    private func adbStatus() -> [String: Any] {
        ["available": false, "adbPath": NSNull(), "customAdbPath": NSNull()]
    }

    private func upsertTrusted(_ device: [String: Any]) -> [String: Any] {
        let saved = trustStore.trust(
            deviceName: String(value: device["displayName"] ?? device["deviceName"]),
            model: String(value: device["model"]),
            fullFingerprint: String(value: device["certFingerprint"]),
            authToken: String(value: device["authToken"]),
            host: device["host"] as? String,
            port: UInt16((device["port"] as? Int) ?? 19878) ?? 19878
        )
        return Self.trustedDict(saved)
    }

    private func stageHandover(fingerprint: String, token: String) -> [String: Any] {
        lock.lock()
        handovers[fingerprint] = (token, Date().addingTimeInterval(90))
        lock.unlock()
        return ["ok": true]
    }

    private func takeHandover(fingerprint: String) -> [String: Any] {
        lock.lock()
        let entry = handovers.removeValue(forKey: fingerprint)
        lock.unlock()
        guard let entry, entry.expiry > Date() else { return ["token": ""] }
        return ["token": entry.token]
    }

    private func writeClipboardPNG(_ args: [String: Any]) {
        var data: Data?
        if let base64 = firstString(args, keys: ["pngBase64", "base64", "data"]),
           let decoded = Data(base64Encoded: base64) {
            data = decoded
        } else if let numbers = args["data"] as? [NSNumber] {
            data = Data(numbers.map { UInt8(truncating: $0) })
        } else if let bytes = args["bytes"] as? [UInt8] {
            data = Data(bytes)
        }
        if let data, data.count <= 32 * 1024 * 1024 {
            UIPasteboard.general.setData(data, forPasteboardType: "public.png")
        }
    }

    private func downloadsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("OpalCastDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func saveBinaryFile(_ args: [String: Any]) -> [String: Any] {
        let rawName = String(value: args["x-opal-file-name"] ?? args["fileName"] ?? args["name"])
        let name = Self.safeFileName(rawName.removingPercentEncoding ?? rawName)
        let target = downloadsDirectory().appendingPathComponent(name)
        if let data = decodeBytes(args) {
            try? data.write(to: target, options: .atomic)
            return ["path": target.path, "ok": true]
        }
        return ["ok": false]
    }

    private func beginDownload(_ args: [String: Any]) -> [String: Any] {
        let sessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let name = Self.safeFileName(String(value: args["fileName"]))
        let url = downloadsDirectory().appendingPathComponent(name + ".opalpart")
        try? Data().write(to: url)
        lock.lock(); downloadSessions[sessionId] = url; lock.unlock()
        return ["sessionId": sessionId]
    }

    private func writeChunk(_ args: [String: Any]) -> [String: Any] {
        let sessionId = String(value: args["x-opal-session-id"] ?? args["sessionId"])
        lock.lock(); let url = downloadSessions[sessionId]; lock.unlock()
        guard let url, let data = decodeBytes(args) else { return ["ok": false] }
        guard let handle = try? FileHandle(forWritingTo: url) else { return ["ok": false] }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        return ["ok": true]
    }

    private func checkpoint(_ args: [String: Any]) -> [String: Any] {
        let sessionId = String(value: args["sessionId"])
        lock.lock(); let url = downloadSessions[sessionId]; lock.unlock()
        let size = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        return ["offset": size, "sha256Prefix": ""]
    }

    private func finishDownload(_ args: [String: Any]) -> [String: Any] {
        let sessionId = String(value: args["sessionId"])
        lock.lock(); let url = downloadSessions[sessionId]; lock.unlock()
        guard let url else { return ["ok": false, "path": ""] }
        let final = url.deletingPathExtension()
        try? FileManager.default.removeItem(at: final)
        try? FileManager.default.moveItem(at: url, to: final)
        lock.lock(); downloadSessions.removeValue(forKey: sessionId); lock.unlock()
        return ["ok": true, "path": final.path]
    }

    private func abortDownload(_ args: [String: Any]) -> [String: Any] {
        let sessionId = String(value: args["sessionId"])
        lock.lock(); let url = downloadSessions.removeValue(forKey: sessionId); lock.unlock()
        if let url { try? FileManager.default.removeItem(at: url) }
        return ["ok": true]
    }

    private func removeTempPreview(path: String) {
        guard !path.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    private func openWebLink(_ urlString: String) {
        guard let url = URL(string: urlString), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return }
        Task { await MainActor.run { UIApplication.shared.open(url, options: [:], completionHandler: nil) } }
    }

    private func appendLog(_ args: [String: Any]) {
        let entry: [String: Any] = [
            "level": String(value: args["level"]),
            "tag": String(value: args["tag"]),
            "message": String(value: args["message"]),
            "time": Date().timeIntervalSince1970
        ]
        lock.lock()
        logs.append(entry)
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
        lock.unlock()
        NSLog("[OpalCast:%@] %@", String(value: args["tag"]), String(value: args["message"]))
    }

    private func sendNotification(title: String, body: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    private func decodeBytes(_ args: [String: Any]) -> Data? {
        if let base64 = firstString(args, keys: ["base64", "pngBase64", "data"]),
           let decoded = Data(base64Encoded: base64) { return decoded }
        if let numbers = args["data"] as? [NSNumber] { return Data(numbers.map { UInt8(truncating: $0) }) }
        if let bytes = args["bytes"] as? [UInt8] { return Data(bytes) }
        return nil
    }

    // MARK: - 工具

    private enum BridgeError: Error, LocalizedError {
        case unsupported(String)
        var errorDescription: String? {
            switch self { case .unsupported(let detail): return detail }
        }
    }

    private static func stubResult() -> [String: Any] { ["ok": true] }

    private static func deviceDict(_ d: DiscoveredDevice) -> [String: Any] {
        [
            "id": d.id, "serviceName": d.serviceName, "displayName": d.displayName,
            "model": d.model, "host": d.host ?? "", "port": Int(d.port ?? 19878),
            "fingerprintPrefix": d.fingerprintPrefix,
            "shortFingerprint": d.shortFingerprint,
            "protocolVersion": d.protocolVersion
        ]
    }

    private static func trustedDict(_ d: TrustedDevice) -> [String: Any] {
        [
            "id": d.id, "displayName": d.deviceName, "model": d.model,
            "host": d.lastHost ?? "", "port": Int(d.lastPort ?? 19878),
            "certFingerprint": d.certFingerprint,
            "shortFingerprint": d.shortFingerprint,
            "authToken": d.authToken,
            "permanent": !d.authToken.isEmpty,
            "lastConnectedAtMs": Int64(d.lastConnectedAt.timeIntervalSince1970 * 1000)
        ]
    }

    private static func safeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
        return cleaned.isEmpty ? "download.bin" : String(cleaned.prefix(200))
    }

    private func firstString(_ args: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = args[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }
}

private extension String {
    init(value: Any?) {
        switch value {
        case let string as String: self = string
        case let number as NSNumber: self = number.stringValue
        default: self = ""
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
