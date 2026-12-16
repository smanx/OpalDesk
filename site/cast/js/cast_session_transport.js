/**
 * TLS TOFU trust negotiation, WebSocket session transport, adaptive bitrate
 * & file drop transfer for OpalDesk Web Cast.
 */

import { probeHttpsHealth } from './activation_client.js';
import { formatEndpointAuthority } from './endpoint.js';
import { OpalFileBrowserClient } from './file_browser_client.js';
import { acquireMediaTarget, mediaTargetKey } from './cast_target_gate.js';
import { createReversePairing, drawReverseQr } from './reverse_pairing.js';
import {
  computeAdaptiveAutoBitrateStep,
  evaluateCertificateTrust,
} from './desktop_bridge.js';
import {
  decodeFrame,
  DISPLAY_MODE_DEX,
  encodeFileTransferChunk,
  encodeHello,
  encodePingPong,
  encodeResizeConfig,
  encodeSystemAction,
  FILE_FLAG_DATA,
  FILE_FLAG_END,
  FILE_FLAG_START,
  fitDimensionsToMaxBounds,
  SESSION_ROLE_DESKTOP,
  SESSION_ROLE_STANDALONE_APP,
  shouldRequestSessionAudio,
  SYS_DISCONNECT,
  TYPE_FILE_TRANSFER_CHUNK,
  TYPE_HELLO,
  TYPE_PING,
  TYPE_RESIZE_CONFIG,
  TYPE_REQUEST_IDR,
  FLAG_IDR_AV1_DECODE_FAILED,
  TYPE_SYSTEM_ACTION,
  VIDEO_CODEC_HEVC,
  VIDEO_CODEC_AV1,
} from './protocol.js';
import { resolvePopoutLaunchGeometry } from './standalone_prefs.js';
import {
  detectBrowserName,
  FILE_CHUNK_SIZE,
  isSafariBrowser,
} from './cast_storage.js';
import { flushPendingCustomAdbPath } from './cast_desktop_discovery.js';
import { t } from './i18n.js';

export {
  flushPendingCustomAdbPath,
  refreshDesktopUsbPanel,
  refreshDesktopUsbTetherPanel,
  renderDesktopMdnsDevices,
  renderDesktopUsbTetherDevices,
  restoreRememberedAdbPath,
  saveCustomAdbPath,
  syncCustomAdbPathUi,
  syncDesktopUsbTetherUi,
} from './cast_desktop_discovery.js';

const $ = (id) => document.getElementById(id);

export function promptTofuConfirmation(app, host, port, evalRes) {
  const prevChain = app._tofuPromptChain || Promise.resolve();
  const nextPromise = prevChain.catch(() => {}).then(() => new Promise((resolve) => {
    if (app.tofuResolver) {
      const stale = app.tofuResolver;
      app.tofuResolver = null;
      stale(false);
    }
    app.tofuResolver = resolve;
    const isChanged = evalRes.status === 'changed';
    $('tofuModalTitle').textContent = isChanged ? t('tofu.titleChanged') : t('tofu.titleFirst');
    $('tofuModalDesc').textContent = isChanged
      ? t('tofu.descChanged', { host, port, expected: evalRes.expectedShort })
      : t('tofu.descFirst', { name: evalRes.mdnsDevice?.displayName || host, host, port });
    const mdnsBadge = $('tofuMdnsBadge');
    mdnsBadge.hidden = false;
    if (evalRes.mdnsVerified) {
      mdnsBadge.className = 'status-pill ok mono';
      mdnsBadge.textContent = t('tofu.badgeMdnsOk');
    } else {
      mdnsBadge.className = 'status-pill warn mono';
      mdnsBadge.textContent = isChanged ? t('tofu.badgeChanged') : t('tofu.badgeManual');
    }
    $('tofuShortFp').textContent = evalRes.actualShort || '----';
    $('tofuFullFp').textContent = evalRes.actualFingerprint || '';
    $('tofuModalOverlay').hidden = false;
  }));
  app._tofuPromptChain = nextPromise.catch(() => {});
  return nextPromise;
}

export function resolveTofuModal(app, approved) {
  $('tofuModalOverlay').hidden = true;
  const fn = app.tofuResolver;
  app.tofuResolver = null;
  if (fn) fn(Boolean(approved));
}

export async function ensureDesktopTlsTunnel(app, host, port, wsPath, explicitPin = '') {
  await app.desktop.refreshTrustedDevices();
  const probed = await app.desktop.probeCertificate(host, port, 4500);
  const evalRes = evaluateCertificateTrust({
    host,
    port,
    probedFingerprint: probed.fingerprint,
    trustedDevices: app.desktop.trustedDevices,
    mdnsDevices: app.desktop.mdnsDevices,
    explicitPin,
  });
  if (evalRes.status === 'invalid') {
    throw new Error(t('cast.errInvalidCert'));
  }
  if (evalRes.status === 'mismatch') {
    throw new Error(t('cast.errCertMismatch', { expected: evalRes.expectedShort, actual: evalRes.actualShort }));
  }
  // iOS 原生客户端：授权由被控端（主机）弹出请求并确认，控制端不再弹 TOFU 信任框。
  // 这里静默记录探测到的证书指纹仅用于 TLS pin（防连到假冒主机），authToken 留空，
  // 这样主机侧 verifyToken 返回 needsApproval，必然走 requestAndAwait 弹授权请求。
  const isIosNative = app.desktop.runtimeInfo?.platform === 'ios';
  if (evalRes.status === 'tofu_required' || evalRes.status === 'changed') {
    if (!isIosNative) {
      const ok = await promptTofuConfirmation(app, host, port, evalRes);
      if (!ok) return null;
    }
    await app.desktop.upsertTrustedDevice({
      host,
      port,
      displayName: evalRes.mdnsDevice?.displayName || host,
      model: evalRes.mdnsDevice?.model || '',
      certFingerprint: evalRes.actualFingerprint,
      authToken: '',
      permanent: false,
      lastConnectedAtMs: Date.now(),
    });
    app.renderRecentDevices();
  }
  return app.desktop.startTlsWsTunnel(host, port, wsPath, evalRes.actualFingerprint);
}

export async function startCastConnection(app, { audioOverride = null, codecOverride = null } = {}) {
  if (app.castConnectInFlight) return;
  app.castConnectInFlight = true;
  try {
    await startCastConnectionInternal(app, audioOverride, codecOverride);
  } finally {
    app.castConnectInFlight = false;
  }
}

async function startCastConnectionInternal(app, audioOverride, codecOverride) {
  app.setCastError('');
  $('castTrustBox').hidden = true;

  const isUsb = app.transportMode === 'usb';
  const host = isUsb ? '127.0.0.1' : $('castHostInput').value.trim();
  const port = Number($('castPortInput').value) || 19878;
  if (!host) {
    app.setCastError(t('cast.errMissingHost'));
    return;
  }

  $('connectCastBtn').disabled = true;
  $('connectCastBtn').textContent = t('cast.probingBtn');
  const defaultBtnLabel = app.desktop.enabled ? t('cast.connectDesktopBtn') : t('cast.connectWebBtn');

  if (app.desktop.enabled) {
    try {
      if (isUsb) {
        if (app.sessionRole === SESSION_ROLE_STANDALONE_APP && port !== 19878) {
          app.activeHost = '127.0.0.1';
          app.activePort = port;
          app.activeUsbLocalPort = port;
          await openCastWebSocket(app, `ws://127.0.0.1:${port}/ws`, '127.0.0.1', port, true, audioOverride, codecOverride);
          return;
        }
        await flushPendingCustomAdbPath(app);
        const status = await app.desktop.refreshAdbStatus();
        if (status.available) {
          const devices = await app.desktop.scanAdbDevices();
          const chosen = app.selectedAdbSerial
            ? devices.find((d) => d.serial === app.selectedAdbSerial && d.state === 'device')
            : devices.find((d) => d.state === 'device');
          if (!chosen) throw new Error(t('cast.errNoUsbDevice'));
          $('connectCastBtn').textContent = t('cast.usbBootstrappingBtn');
          const fwd = await app.desktop.bootstrapAndForwardUsb(chosen.serial);
          app.selectedAdbSerial = chosen.serial;
          app.activeHost = '127.0.0.1';
          app.activePort = fwd.localPort;
          app.activeUsbLocalPort = fwd.localPort;
          await openCastWebSocket(app, fwd.localWsUrl, '127.0.0.1', fwd.localPort, true, audioOverride, codecOverride);
          return;
        }
        app.activeHost = '127.0.0.1';
        app.activePort = port;
        await openCastWebSocket(app, `ws://127.0.0.1:${port}/ws`, '127.0.0.1', port, true, audioOverride, codecOverride);
        return;
      }

      const tunnel = await ensureDesktopTlsTunnel(app, host, port, '/ws', app.explicitCertPin);
      if (!tunnel) {
        $('connectCastBtn').disabled = false;
        $('connectCastBtn').textContent = defaultBtnLabel;
        return;
      }
      app.activeHost = host;
      app.activePort = port;
      app.activeVerifiedFingerprint = tunnel.verifiedFingerprint;
      await openCastWebSocket(app, tunnel.localWsUrl, host, port, false, audioOverride, codecOverride);
    } catch (err) {
      $('connectCastBtn').disabled = false;
      $('connectCastBtn').textContent = defaultBtnLabel;
      app.setCastError(String(err?.message || err || t('cast.errDesktopConnectFailed')));
    }
    return;
  }

  if (!isUsb) {
    const probe = await probeHttpsHealth(host, port);
    if (!probe.ok) {
      $('connectCastBtn').disabled = false;
      $('connectCastBtn').textContent = defaultBtnLabel;
      if (probe.needsTrust) {
        $('castTrustBox').hidden = false;
        $('castTrustMsg').textContent = t('cast.trustProbeMsg', { host, port });
      } else {
        app.setCastError(t('cast.errProbeFailed', { host, port, error: probe.error }));
      }
      return;
    }
  }

  app.activeHost = host;
  app.activePort = port;
  const wsUrl = `${isUsb ? 'ws' : 'wss'}://${formatEndpointAuthority(host, port)}/ws`;
  await openCastWebSocket(app, wsUrl, host, port, isUsb, audioOverride, codecOverride);
}

export async function openCastWebSocket(app, wsUrl, host, port, isUsb, audioOverride = null, codecOverride = null) {
  teardownCastSocket(app);
  if (app.sessionRole === SESSION_ROLE_DESKTOP) app.companion?.onCastOwnerChanged?.();
  // Keep the same endpoint key in parent and child windows. On USB the
  // forwarded port is the transport's unique address, not the lobby port.
  const key = mediaTargetKey(host, port, isUsb);
  if (app.standalone?.mayCastToEndpoint && !await app.standalone.mayCastToEndpoint(host, port, isUsb)) {
    $('connectCastBtn').disabled = false;
    $('connectCastBtn').textContent = app.desktop.enabled ? t('cast.connectDesktopBtn') : t('cast.connectWebBtn');
    app.setCastError(t('cast.otherTargetBusy'));
    return;
  }
  const release = await acquireMediaTarget(key);
  if (!release) {
    $('connectCastBtn').disabled = false;
    $('connectCastBtn').textContent = app.desktop.enabled ? t('cast.connectDesktopBtn') : t('cast.connectWebBtn');
    app.setCastError(t('cast.otherTargetBusy'));
    return;
  }
  let ws;
  try {
    ws = new WebSocket(wsUrl);
  } catch (err) {
    release();
    $('connectCastBtn').disabled = false;
    $('connectCastBtn').textContent = app.desktop.enabled ? t('cast.connectDesktopBtn') : t('cast.connectWebBtn');
    const detail = err?.message || String(err || '');
    if (isUsb) {
      app.setCastError(
        isSafariBrowser()
          ? t('cast.errSafariUsb', { port, detail })
          : t('cast.errWsInitUsb', { url: wsUrl, detail })
      );
    } else {
      app.setCastError(t('cast.errWsInit', { url: wsUrl, detail }));
    }
    return;
  }
  ws.binaryType = 'arraybuffer';
  ws.addEventListener('close', release, { once: true });
  app.ws = ws;
  // A file request belongs to this exact socket, never the next cast target.
  app.fileBrowserClient = new OpalFileBrowserClient({
    sendFrame: (type, flags, payload) => app.ws === ws && app.authenticated &&
      ws.readyState === WebSocket.OPEN && app.sendOpalFrame(type, flags, payload),
    getBufferedAmount: () => app.ws === ws ? Number(ws.bufferedAmount || 0) : 0,
  });

  const reqSpec = computeInitialStreamSpec(app);
  // iOS 原生客户端：授权权在被控端（主机）。即便本地信任库留有历史 token 也不带上，
  // 确保主机 verifyToken 返回 needsApproval，每次都弹出连接请求让用户确认。
  const isIosNativeHello = app.desktop.runtimeInfo?.platform === 'ios';
  let savedToken = isUsb || isIosNativeHello
    ? ''
    : (app.desktop.enabled
        ? app.desktop.getTrustedToken(app.activeVerifiedFingerprint)
        : '');
  const wantAudio = shouldRequestSessionAudio(app.sessionRole, audioOverride ?? Boolean($('castAudioCheck')?.checked));
  app.audio.setMuted(!wantAudio);
  app.enterStageView(host, !savedToken && !isUsb);
  const qrCard = $('reversePairingCard');
  const qrCanvas = $('reversePairingQr');
  if (qrCard) qrCard.hidden = true;
  if (qrCanvas) qrCanvas.width = qrCanvas.height = 0;
  const qrRequested = !isUsb && !savedToken && app.sessionRole === SESSION_ROLE_DESKTOP
    && Boolean($('reversePairingCheck')?.checked) && qrCanvas && qrCard;

  const sendHello = async () => {
    if (!isUsb && app.desktop.enabled && app.sessionRole === SESSION_ROLE_STANDALONE_APP && app.desktop.takeCastHandover) {
      const handover = await app.desktop.takeCastHandover(app.activeVerifiedFingerprint).catch(() => '');
      if (app.ws !== ws || ws.readyState !== WebSocket.OPEN) return;
      if (handover) savedToken = handover;
    }
    let commitment = '';
    if (qrRequested) {
      try {
        const fp = app.desktop.enabled ? app.activeVerifiedFingerprint : '';
        if (app.desktop.enabled && !fp) throw new Error('TLS fingerprint unavailable');
        const pairing = await createReversePairing(fp);
        if (app.ws !== ws || ws.readyState !== WebSocket.OPEN) return;
        drawReverseQr(qrCanvas, pairing.secret);
        qrCard.hidden = false;
        if ($('approvalDesc')) $('approvalDesc').hidden = true;
        commitment = pairing.commitment;
      } catch (_) {
        if (app.ws === ws) disconnectCast(app, t('cast.reversePairingFailed'));
        return;
      }
    } else if ($('approvalDesc')) {
      $('approvalDesc').hidden = false;
      $('approvalDesc').textContent = t(app.desktop.enabled ? 'stage.approvalDesc' : 'stage.approvalDescBrowser');
    }
    if (app.ws !== ws || ws.readyState !== WebSocket.OPEN) return;
    const chosenCodec = codecOverride || $('castCodecSelect')?.value || 'h264';
    let reqCodec = chosenCodec;
    if (chosenCodec === 'av1') {
      let supported = false;
      if (app.codecCaps?.av1) {
        try {
          const level = reqSpec.width * reqSpec.height * reqSpec.fps > 267386880 ? '15' :
            reqSpec.width * reqSpec.height * reqSpec.fps > 133693440 ? '13' : '09';
          supported = Boolean((await globalThis.VideoDecoder.isConfigSupported({
            codec: 'av01.0.' + level + 'M.08', codedWidth: reqSpec.width, codedHeight: reqSpec.height,
            hardwareAcceleration: 'prefer-hardware', optimizeForLatency: true
          })).supported);
        } catch { /* fall back below */ }
      }
      if (app.ws !== ws || ws.readyState !== WebSocket.OPEN) return;
      if (!supported) reqCodec = app.codecCaps?.hevc ? 'hevc' : 'h264';
    }
    app.diagnostics?.log(
      'I',
      'Video',
      `HELLO codec=${reqCodec} size=${reqSpec.width}x${reqSpec.height}@${reqSpec.fps}fps dpi=${reqSpec.dpi} br=${reqSpec.bitrateKbps} role=${app.sessionRole}`
    );
    const helloPayload = encodeHello({
      clientName: detectBrowserName(),
      clientId: app.clientId,
      preferredCodec: reqCodec,
      av1FallbackHevc: Boolean(app.codecCaps?.hevc),
      width: reqSpec.width,
      height: reqSpec.height,
      dpi: reqSpec.dpi,
      fps: reqSpec.fps,
      bitrateKbps: reqSpec.bitrateKbps,
      displayMode: DISPLAY_MODE_DEX,
      audioEnabled: wantAudio,
      authToken: savedToken,
      pinCode: commitment,
      transportHint: isUsb ? 'usb' : 'wifi_tls',
      clientPlatform: app.desktop.enabled ? 'windows' : 'web',
      sessionRole: app.sessionRole,
      appPackage: app.standaloneAppPkg,
      appActivity: app.standaloneAppCls,
      appUserId: app.standaloneAppUserId,
    });
    if (!app.sendOpalFrame(TYPE_HELLO, 0, helloPayload)) {
      throw new Error('HELLO was not sent');
    }
    app.connected = true;
    // 认证超时保护：本地隧道 WS 总是能连上，但主机不可达时永远收不到 AUTH_RESULT，
    // 界面会卡在空白 stage。这里限时未认证则主动断开并报错。
    clearTimeout(app._authTimer);
    app._authTimer = setTimeout(() => {
      if (app.ws === ws && !app.authenticated) {
        app.diagnostics?.log('E', 'Transport', 'AUTH_RESULT timeout');
        disconnectCast(app, t('cast.errWsHandshake'));
      }
    }, 9000);
  };

  ws.onopen = () => sendHello().catch((err) => {
    if (app.ws !== ws) return;
    const detail = String(err?.message || err || 'HELLO failed');
    app.diagnostics?.log('E', 'Transport', `HELLO failed: ${detail}`);
    disconnectCast(app, t('cast.errHelloFailed', { detail }));
  });

  ws.onmessage = (ev) => {
    if (app.ws !== ws || !(ev.data instanceof ArrayBuffer)) return;
    let frame;
    try {
      frame = decodeFrame(ev.data);
    } catch {
      return;
    }
    app.handleDownlinkFrame(frame);
  };

  ws.onerror = () => {
    if (app.ws !== ws) return;
    if (!app.authenticated) {
      if (isUsb) {
        const usbTip = app.desktop.enabled
          ? t('cast.errUsbHandshakeDesktop', { port })
          : t('cast.errUsbHandshakeWeb', { port });
        disconnectCast(app, usbTip);
      } else {
        disconnectCast(app, t('cast.errWsHandshake'));
        if (!app.desktop.enabled) $('castTrustBox').hidden = false;
      }
    }
  };

  ws.onclose = (ev) => {
    const wasAuth = app.authenticated;
    if (app.ws !== ws) return;
    const defaultFail = isUsb ? t('cast.errUsbSessionFail', { port }) : t('cast.errSessionFail');
    const reason = ev.reason || (wasAuth ? t('cast.errDisconnected') : defaultFail);
    disconnectCast(app, reason);
  };
}

export function computeInitialStreamSpec(app) {
  const isStandalone = app.sessionRole === SESSION_ROLE_STANDALONE_APP;
  const isWired = app.transportMode === 'usb';
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const vw = Math.max(640, Math.round(window.innerWidth * dpr));
  const vh = Math.max(480, Math.round(window.innerHeight * dpr));
  let width;
  let height;
  let standaloneGeo = null;
  if (isStandalone) {
    standaloneGeo = resolvePopoutLaunchGeometry(app.standalone.getCurrentStandalonePref());
    width = standaloneGeo.streamWidth;
    height = standaloneGeo.streamHeight;
  } else if (app.resizeMode && app.resizeMode !== 'auto') {
    const [pw, ph] = app.resizeMode.split('x').map(Number);
    width = pw || 1920;
    height = ph || 1080;
  } else {
    const maxW = isWired ? 3840 : 2560;
    const maxH = isWired ? 2160 : 1600;
    const fitted = fitDimensionsToMaxBounds(vw, vh, maxW, maxH, 8);
    width = fitted.width;
    height = fitted.height;
  }
  const savedDpi = Number($('liveDpiSelect')?.value) || 0;
  const dpi = isStandalone
    ? (standaloneGeo?.dpi || 360)
    : (savedDpi > 0 ? savedDpi : Math.max(160, Math.min(320, Math.round(160 * dpr))));
  const fps = Number($('castFpsSelect').value) || 60;
  const brCfg = app.resolveSelectedBitrateConfig('castBitrateSelect', 'castCustomBitrateInput');
  app.bitrateMode = brCfg.mode;
  app.autoAdaptiveBitrateKbps = 0;
  app.autoHealthyStreak = 0;
  return { width, height, dpi, fps, bitrateKbps: brCfg.bitrateKbps };
}

export function handleAutoCodecFallback(app, nextCodec, detail = '') {
  if (!['hevc', 'h264'].includes(nextCodec) || app.hevcFallbackInProgress || !app.connected) return;
  const av1Failure = nextCodec === 'hevc';
  if (nextCodec === 'hevc' && !app.codecCaps?.hevc) nextCodec = 'h264';
  if (av1Failure) {
    const ws = app.ws;
    const startedAt = performance.now();
    app.hevcFallbackInProgress = true;
    app.showToast(t('cast.av1AutoFallbackToast'));
    const retry = () => {
      if (app.ws !== ws || !app.connected || app.remoteCodecId !== VIDEO_CODEC_AV1) {
        if (app.ws === ws) app.hevcFallbackInProgress = false;
        return;
      }
      if (performance.now() - startedAt >= 10000) {
        const audioOverride = !app.audio.muted;
        app.hevcFallbackInProgress = false;
        disconnectCast(app, '');
        app.startCastConnection({ audioOverride, codecOverride: nextCodec });
        return;
      }
      app.sendOpalFrame(TYPE_REQUEST_IDR, FLAG_IDR_AV1_DECODE_FAILED);
      setTimeout(retry, 1000);
    };
    retry();
    return;
  }
  app.hevcFallbackInProgress = true;
  app.diagnostics?.log('W', 'Video', `Auto-downgrading session -> ${nextCodec} (${detail})`);
  const audioOverride = !app.audio.muted;
  disconnectCast(app, '');
  app.showToast(t(av1Failure ? 'cast.av1AutoFallbackToast' : 'cast.hevcAutoFallbackToast'));
  setTimeout(() => {
    app.hevcFallbackInProgress = false;
    if (!app.connected) {
      app.startCastConnection({ audioOverride, codecOverride: nextCodec });
    }
  }, 250);
}

export function applyLiveResizeConfig(app, { bitrateOverrideKbps = null, silent = false, bitrateOnly = false } = {}) {
  if (!app.authenticated) return;
  // Zero geometry/fps fields mean unchanged on the daemon. Never recalculate
  // canvas dimensions during ABR or a user bitrate-only change.
  if (typeof bitrateOverrideKbps === 'number' && bitrateOverrideKbps > 0) {
    app.sendOpalFrame(TYPE_RESIZE_CONFIG, 0, encodeResizeConfig({ width: 0, height: 0, dpi: 0, fps: 0, bitrateKbps: bitrateOverrideKbps }));
    return;
  }
  const isStandalone = app.sessionRole === SESSION_ROLE_STANDALONE_APP;
  const isFullscreenFill = !isStandalone && app.isStageFullscreen();
  let w;
  let h;
  if (app.resizeMode === 'auto' || isFullscreenFill) {
    const rect = $('canvasWrap').getBoundingClientRect();
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const isWired = app.transportMode === 'usb';
    const minW = isStandalone ? 480 : 640;
    const rawW = Math.max(minW, Math.round(rect.width * dpr));
    const rawH = Math.max(480, Math.round(rect.height * dpr));
    const maxW = isStandalone ? 2560 : (isWired ? 3840 : 2560);
    const maxH = isStandalone ? 2560 : (isWired ? 2160 : 1600);
    const fitted = fitDimensionsToMaxBounds(rawW, rawH, maxW, maxH, 8);
    w = fitted.width;
    h = fitted.height;
  } else {
    const [pw, ph] = app.resizeMode.split('x').map(Number);
    w = pw || 1920;
    h = ph || 1080;
  }
  const fps = Number($('liveFpsSelect').value) || Number($('castFpsSelect').value) || 60;
  const dpi = Number($('liveDpiSelect')?.value) || 0;
  let bitrateKbps;
  if (typeof bitrateOverrideKbps === 'number' && bitrateOverrideKbps > 0) {
    bitrateKbps = bitrateOverrideKbps;
  } else {
    const brCfg = app.resolveSelectedBitrateConfig('liveBitrateSelect', 'liveCustomBitrateInput', {
      notifyOnClamp: !silent,
    });
    app.bitrateMode = brCfg.mode;
    bitrateKbps = brCfg.bitrateKbps;
    if (brCfg.mode === 'auto') {
      app.autoAdaptiveBitrateKbps = 0;
      app.autoHealthyStreak = 0;
    }
    if ($('castFpsSelect')?.querySelector(`option[value="${fps}"]`)) {
      $('castFpsSelect').value = String(fps);
    }
    if ($('castBitrateSelect')) {
      $('castBitrateSelect').value = brCfg.mode === 'auto'
        ? 'auto'
        : (brCfg.mode === 'custom' ? 'custom' : String(bitrateKbps));
    }
    app.syncBitrateInputsUi('both');
    app.persistCastPrefs({
      targetFps: fps,
      bitrateMode: brCfg.mode,
      bitrateKbps,
      resizeMode: app.resizeMode,
      liveDpi: dpi,
    });
  }
  app.sendOpalFrame(TYPE_RESIZE_CONFIG, 0, encodeResizeConfig(bitrateOnly && bitrateKbps > 0
    ? { width: 0, height: 0, dpi: 0, fps: 0, bitrateKbps }
    : { width: w, height: h, dpi, fps, bitrateKbps }));
}

export async function sendDroppedFiles(app, files) {
  const socket = app.ws;
  const isCurrent = () => Boolean(socket && app.ws === socket &&
    app.authenticated && socket.readyState === WebSocket.OPEN);
  for (const file of files) {
    if (!isCurrent()) return;
    const transferId = app.transferSeq++;
    const canSlice = typeof file.slice === 'function' && Number.isFinite(Number(file.size));
    const fallbackBuf = canSlice ? null : new Uint8Array(await file.arrayBuffer());
    const totalSize = canSlice ? Math.max(0, Math.round(Number(file.size))) : fallbackBuf.byteLength;
    app.showToast(t('cast.fileSendingToast', { name: file.name, mb: (totalSize / 1024 / 1024).toFixed(2) }));

    let offset = 0;
    let isFirst = true;
    while (offset < totalSize || isFirst) {
      const end = Math.min(totalSize, offset + FILE_CHUNK_SIZE);
      const slice = canSlice
        ? (end > offset ? new Uint8Array(await file.slice(offset, end).arrayBuffer()) : new Uint8Array(0))
        : fallbackBuf.subarray(offset, end);
      let flags = FILE_FLAG_DATA;
      if (isFirst) flags |= FILE_FLAG_START;
      if (end >= totalSize) flags |= FILE_FLAG_END;
      if (!isCurrent()) {
        app.showToast(t('cast.fileFailToast', { error: t('cast.errDisconnected') }));
        return;
      }
      const sent = app.sendOpalFrame(
        TYPE_FILE_TRANSFER_CHUNK,
        0,
        encodeFileTransferChunk(transferId, flags, {
          fileName: file.name,
          totalSize,
          data: slice,
        })
      );
      if (!sent) {
        app.showToast(t('cast.fileFailToast', { error: t('cast.errDisconnected') }));
        return;
      }
      isFirst = false;
      offset = end;
      while (isCurrent() && socket.bufferedAmount > 2 * 1024 * 1024) {
        await new Promise((r) => setTimeout(r, 30));
      }
    }
  }
}

export function disconnectCast(app, reasonMessage = '') {
  clearTimeout(app._authTimer);
  app._authTimer = null;
  app.hevcFallbackInProgress = false;
  // Flush held input while the authenticated transport can still deliver releases.
  app.input.setEnabled(false);
  if (app.ws && app.ws.readyState === WebSocket.OPEN && app.authenticated) {
    try {
      app.sendOpalFrame(TYPE_SYSTEM_ACTION, 0, encodeSystemAction(SYS_DISCONNECT));
    } catch {
      // Ignore send race
    }
  }
  app.mic.stop();
  app.micEnabled = false;
  app.syncMicUi();
  app.camera.stop();
  app.cameraEnabled = false;
  app.syncCameraUi();
  app.blackoutActive = false;
  app.remoteFullscreenTitle = '';
  app.injectStatus = 0;
  app.inputBlockedWarned = false;
  app.autoAdaptiveBitrateKbps = 0;
  app.autoHealthyStreak = 0;
  if (app.recorder?.isRecording) {
    app.recorder.stop();
  }
  app.fileBrowserClient?.reset(t('cast.errDisconnected'));
  if (app.fileBrowserClient && app.fileBrowser?.client === app.fileBrowserClient) app.fileBrowser.clearSessionCaches?.();
  app.syncBlackoutUi();
  app.syncRemoteFullscreenUi();
  teardownCastSocket(app);
  app.companion?.onCastOwnerChanged?.();
  app.video.reset();
  app.audio.reset();
  $('stageView').hidden = true;
  $('lobbyView').hidden = false;
  $('approvalOverlay').hidden = true;
  if ($('reversePairingCard')) $('reversePairingCard').hidden = true;
  if ($('reversePairingQr')) $('reversePairingQr').width = $('reversePairingQr').height = 0;
  if ($('approvalDesc')) $('approvalDesc').hidden = false;
  $('qualityPopover').hidden = true;
  $('appsPopover').hidden = true;
  $('connectCastBtn').disabled = false;
  $('connectCastBtn').textContent = app.desktop.enabled ? t('cast.connectDesktopBtn') : t('cast.connectWebBtn');
  if (app.isNativeFullscreen && app.desktop?.enabled) {
    app.isNativeFullscreen = false;
    app.desktop.setCurrentWindowFullscreen(false).catch(() => {});
  }
  if (document.fullscreenElement) {
    document.exitFullscreen().catch(() => {});
  }
  app.syncFullscreenUi?.();
  if (reasonMessage) {
    app.setCastError(reasonMessage);
  }
}

export function teardownCastSocket(app) {
  clearTimeout(app._authTimer);
  app._authTimer = null;
  app.hevcFallbackInProgress = false;
  app.fileBrowserClient?.reset(t('cast.errDisconnected'));
  if (app.fileBrowserClient && app.fileBrowser?.client === app.fileBrowserClient) app.fileBrowser.clearSessionCaches?.();
  app.input.setEnabled(false);
  clearInterval(app.pingTimer);
  app.pingTimer = null;
  clearTimeout(app.toolbarFadeTimer);
  clearTimeout(app.revealHoverTimer);
  app.revealHoverTimer = null;
  clearTimeout(app.resizeDebounceTimer);
  app.pingSentMap.clear();
  app.connected = false;
  app.authenticated = false;
  app.authenticatedDeviceFingerprint = '';
  if (app.ws) {
    app.ws.onopen = null;
    app.ws.onmessage = null;
    app.ws.onerror = null;
    app.ws.onclose = null;
    try { app.ws.close(1000, 'bye'); } catch {}
    app.ws = null;
  }
}

export function startHeartbeat(app) {
  clearInterval(app.pingTimer);
  app.pingTimer = setInterval(() => {
    if (!app.authenticated) return;
    const id = app.pingIdSeq++;
    app.pingSentMap.set(id, performance.now());
    if (app.pingSentMap.size > 16) {
      const firstKey = app.pingSentMap.keys().next().value;
      app.pingSentMap.delete(firstKey);
    }
    app.sendOpalFrame(TYPE_PING, 0, encodePingPong(id));
    evaluateAutoAdaptiveBitrate(app);
  }, 3000);
}

export function evaluateAutoAdaptiveBitrate(app) {
  if (!app.authenticated || app.bitrateMode !== 'auto') return;
  const targetFps = Number($('liveFpsSelect')?.value) || Number($('castFpsSelect')?.value) || 60;
  const step = computeAdaptiveAutoBitrateStep({
    currentKbps: app.autoAdaptiveBitrateKbps,
    targetFps,
    actualFps: app.remoteFps,
    rttMs: app.lastRttMs,
    isWired: app.transportMode === 'usb',
    width: app.remoteWidth,
    height: app.remoteHeight,
    preferHevc: app.remoteCodecId === VIDEO_CODEC_HEVC || app.remoteCodecId === VIDEO_CODEC_AV1,
    healthyStreak: app.autoHealthyStreak,
  });
  app.autoHealthyStreak = step.healthyStreak;
  if (app.autoAdaptiveBitrateKbps <= 0) {
    app.autoAdaptiveBitrateKbps = step.nextKbps;
  }
  if (step.changed) {
    app.autoAdaptiveBitrateKbps = step.nextKbps;
    applyLiveResizeConfig(app, { bitrateOverrideKbps: step.nextKbps, silent: true });
    app.updateTelemetry();
  }
}
