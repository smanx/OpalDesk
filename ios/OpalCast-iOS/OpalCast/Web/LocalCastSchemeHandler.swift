import Foundation
import WebKit

/// 用自定义 scheme 直接从 App Bundle 加载 `site/cast/`，
/// 避免 file:// 下 ES module / fetch 的 CORS 限制，也不需要内置 HTTP 服务器。
public final class LocalCastSchemeHandler: NSObject, WKURLSchemeHandler {
    private static let mime: [String: String] = [
        "html": "text/html", "htm": "text/html", "js": "text/javascript",
        "mjs": "text/javascript", "css": "text/css", "json": "application/json",
        "svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg",
        "jpeg": "image/jpeg", "webp": "image/webp", "ico": "image/x-icon",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf",
        "map": "application/json", "txt": "text/plain"
    ]

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let url = request.url else {
            fail(urlSchemeTask, message: "Invalid URL")
            return
        }

        let resource = Self.resourceURL(for: url)
        guard let resource, FileManager.default.fileExists(atPath: resource.path) else {
            fail(urlSchemeTask, message: "Resource not found: \(url.path)")
            return
        }

        do {
            let data = try Data(contentsOf: resource)
            let ext = (resource.pathExtension as NSString).lowercased
            let mime = Self.mime[ext] ?? "application/octet-stream"
            var headers: [String: String] = [
                "Content-Type": mime,
                "Cache-Control": "no-cache"
            ]
            // 让 pages 与侧窗的 postMessage / BroadcastChannel 正常工作。
            headers["Access-Control-Allow-Origin"] = "*"
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            fail(urlSchemeTask, message: error.localizedDescription)
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private func fail(_ task: WKURLSchemeTask, message: String) {
        let error = NSError(domain: "OpalCastLocalScheme", code: 404,
                            userInfo: [NSLocalizedDescriptionKey: message])
        task.didFailWithError(error)
    }

    /// `opalcast://local/js/app.js` -> Bundle/cast/js/app.js
    /// `opalcast://assets/icon.svg` -> Bundle/cast/assets/icon.svg（兼容 `../assets/` 引用）
    private static func resourceURL(for url: URL) -> URL? {
        let bundle = Bundle.main
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let candidates: [URL?] = [
            bundle.url(forResource: "cast/" + relative, withExtension: nil),
            bundle.resourceURL?.appendingPathComponent("cast").appendingPathComponent(relative),
            bundle.url(forResource: relative, withExtension: nil)
        ]
        return candidates.compactMap { $0 }.first
    }
}
