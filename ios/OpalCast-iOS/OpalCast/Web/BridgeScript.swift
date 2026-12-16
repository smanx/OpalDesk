import Foundation
import WebKit

/// 在文档开始时注入的 JS shim。
/// 它伪装成 Tauri v2 的 `window.__TAURI__`，让未改动的 `site/cast/` 前端
/// （`desktop_bridge.js` / `isTauriDesktop()`）以为自己运行在桌面客户端里，
/// 从而启用原生设备发现、证书 pin、隧道、文件与剪贴板能力。
public enum BridgeScript {
    public static let source: String = ##"""
(function () {
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.opalNative;
  if (!handler) return;
  var pending = Object.create(null);
  var seq = 0;
  var eventListeners = Object.create(null);

  function invoke(command, args, options) {
    var id = 'i' + (++seq);
    // Tauri 的二进制命令把字节数组直接作为 args、元数据放在 options.headers。
    // 这里统一转成 { data: [number...], 'x-opal-*': ... }，Swift 端据此解码。
    var payload = {};
    if (args instanceof ArrayBuffer) {
      payload = { data: Array.from(new Uint8Array(args)) };
    } else if (ArrayBuffer.isView(args)) {
      var view = new Uint8Array(args.buffer, args.byteOffset, args.byteLength);
      payload = { data: Array.from(view) };
    } else if (args && typeof args === 'object') {
      payload = Object.assign({}, args);
    }
    if (options && options.headers) {
      payload = Object.assign({}, payload, options.headers);
    }
    return new Promise(function (resolve, reject) {
      pending[id] = { resolve: resolve, reject: reject };
      try {
        handler.postMessage({ kind: 'invoke', id: id, command: command, args: payload, options: options || null });
      } catch (e) {
        delete pending[id];
        reject(e);
      }
    });
  }

  // Swift -> JS 入口。由 NativeBridge 通过 evaluateJavaScript 调用。
  window.__opalReceive = function (message) {
    if (!message) return;
    if (message.kind === 'invokeResult') {
      var entry = pending[message.id];
      if (!entry) return;
      delete pending[message.id];
      if (message.ok) entry.resolve(message.result);
      else {
        var err = new Error(message.error || 'Native command failed');
        err.nativeCode = message.errorCode;
        entry.reject(err);
      }
      return;
    }
    if (message.kind === 'event') {
      var list = eventListeners[message.event] || [];
      for (var i = 0; i < list.length; i++) {
        try { list[i]({ event: message.event, payload: message.payload }); } catch (_) {}
      }
      var wildcard = eventListeners['*'] || [];
      for (var j = 0; j < wildcard.length; j++) {
        try { wildcard[j]({ event: message.event, payload: message.payload }); } catch (_) {}
      }
    }
  };

  var eventApi = {
    listen: function (eventName, cb) {
      if (!eventListeners[eventName]) eventListeners[eventName] = [];
      eventListeners[eventName].push(cb);
      return Promise.resolve(function () {
        var list = eventListeners[eventName] || [];
        var idx = list.indexOf(cb);
        if (idx >= 0) list.splice(idx, 1);
      });
    },
    emit: function (eventName, payload) {
      handler.postMessage({ kind: 'emit', event: eventName, payload: payload || null });
      return Promise.resolve();
    },
    once: function (eventName, cb) {
      return eventApi.listen(eventName, function (event) {
        eventApi.unlisten(eventName, cb);
        cb(event);
      });
    },
    unlisten: function () { return Promise.resolve(); }
  };

  window.__TAURI__ = {
    core: { invoke: invoke },
    event: eventApi
  };
  window.__TAURI_INTERNALS__ = {
    invoke: invoke,
    convertFileSrc: function (path) { return String(path || ''); }
  };
})();
"""##

    public static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    /// 安全地把 Native -> JS 消息序列化为 `window.__opalReceive(<json>)`。
    public static func receiveCall(message: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: message, options: [])) ?? Data("{}".utf8)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return "window.__opalReceive(\(json));"
    }
}
