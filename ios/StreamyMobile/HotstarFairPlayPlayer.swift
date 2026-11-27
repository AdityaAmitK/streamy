import AVFoundation
import AVKit
import Foundation
import WebKit

/// Experimental JioHotstar Safari-FairPlay handoff to native `AVPlayer` + `AVContentKeySession`.
///
/// Flow:
/// 1. The signed-in `WKWebView` loads the JioHotstar page as usual.
/// 2. `HotstarFairPlayProbe.userScript()` passively observes the page's HLS `.m3u8` URL, FairPlay
///    application certificate (`setServerCertificate` / cert fetch), and FairPlay license POST shape.
/// 3. Once the manifest (and FairPlay cert + license endpoint, when encrypted) are captured,
///    `HotstarFairPlayController` pauses the web view and starts a native `AVPlayer` with
///    `AVContentKeySession` reusing the user's `WKWebsiteDataStore` cookies and captured headers.
/// 4. If `AVPlayer` or the license server rejects the handoff, the controller records the exact
///    diagnostic reason and falls back to the web player.
enum HotstarFairPlayProbe {
    static let messageName = "streamyHotstarFPS"

    static func userScript() -> WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    private static let scriptSource = #"""
    (() => {
      if (window.__streamyHotstarFPSInstalled) return;
      window.__streamyHotstarFPSInstalled = true;

      const post = (payload) => {
        try {
          window.webkit?.messageHandlers?.streamyHotstarFPS?.postMessage(payload);
        } catch (_) {}
      };

      const toBase64 = (buf) => {
        try {
          const bytes = buf instanceof Uint8Array ? buf : new Uint8Array(buf.buffer || buf);
          let binary = '';
          const chunk = 0x8000;
          for (let i = 0; i < bytes.length; i += chunk) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
          }
          return btoa(binary);
        } catch (_) {
          return null;
        }
      };

      const normalizeHeaders = (headers) => {
        const out = {};
        if (!headers) return out;
        try {
          if (headers instanceof Headers) {
            headers.forEach((v, k) => { out[k] = v; });
          } else if (Array.isArray(headers)) {
            for (const [k, v] of headers) out[k] = v;
          } else if (typeof headers === 'object') {
            for (const [k, v] of Object.entries(headers)) out[k] = String(v);
          }
        } catch (_) {}
        return out;
      };

      const inspectBodyShape = (body) => {
        if (!body) return { format: 'binary' };
        if (body instanceof ArrayBuffer || ArrayBuffer.isView(body) || body instanceof Blob) {
          return { format: 'binary' };
        }
        if (typeof body === 'string') {
          const trimmed = body.trim();
          if (trimmed.startsWith('{')) {
            try {
              const parsed = JSON.parse(trimmed);
              const spcKey = Object.keys(parsed).find((k) => /spc|payload|challenge|license/i.test(k)) || 'spc';
              const template = { ...parsed };
              delete template[spcKey];
              return { format: 'json', spcKey, template };
            } catch (_) {}
          }
          if (trimmed.includes('spc=')) {
            return { format: 'form', spcKey: 'spc' };
          }
        }
        return { format: 'binary' };
      };

      const isManifestURL = (url) => {
        if (!url || typeof url !== 'string') return false;
        const lower = url.toLowerCase();
        return lower.includes('.m3u8') && !lower.includes('ad') && !lower.includes('beacon');
      };

      const isLicenseURL = (url) => {
        if (!url || typeof url !== 'string') return false;
        const lower = url.toLowerCase();
        return (lower.includes('license') || lower.includes('fairplay') || lower.includes('/fps') || lower.includes('ckc') || lower.includes('drm'))
          && !lower.includes('widevine');
      };

      const isCertURL = (url) => {
        if (!url || typeof url !== 'string') return false;
        const lower = url.toLowerCase();
        return lower.includes('fairplay') && (lower.includes('cert') || lower.endsWith('.cer') || lower.endsWith('.der'));
      };

      // 1. Hook EME MediaKeys.setServerCertificate (modern Safari FairPlay)
      if (typeof MediaKeys !== 'undefined' && MediaKeys.prototype?.setServerCertificate) {
        const origSetCert = MediaKeys.prototype.setServerCertificate;
        MediaKeys.prototype.setServerCertificate = function(cert) {
          const b64 = toBase64(cert);
          if (b64) post({ kind: 'certificate', base64: b64, source: 'MediaKeys.setServerCertificate' });
          return origSetCert.apply(this, arguments);
        };
      }

      // 2. Hook fetch
      const origFetch = window.fetch;
      if (typeof origFetch === 'function') {
        window.fetch = function(input, init) {
          const url = typeof input === 'string' ? input : (input?.url || '');
          const method = (init?.method || input?.method || 'GET').toUpperCase();
          const headers = { ...normalizeHeaders(input?.headers), ...normalizeHeaders(init?.headers) };

          if (isManifestURL(url)) {
            post({ kind: 'manifest', url, headers });
          }

          const licenseCandidate = method === 'POST' && isLicenseURL(url);
          const bodyShape = licenseCandidate ? inspectBodyShape(init?.body) : null;
          if (licenseCandidate) {
            post({
              kind: 'licenseRequest',
              url,
              headers,
              format: bodyShape.format,
              spcKey: bodyShape.spcKey || '',
              template: bodyShape.template || {},
            });
          }

          const promise = origFetch.apply(this, arguments);
          if (isCertURL(url)) {
            promise.then((res) => res.clone().arrayBuffer()).then((buf) => {
              const b64 = toBase64(buf);
              if (b64) post({ kind: 'certificate', base64: b64, source: 'fetch' });
            }).catch(() => {});
          } else if (licenseCandidate) {
            promise.then((res) => {
              const ct = (res.headers.get('content-type') || '').toLowerCase();
              if (ct.includes('json')) {
                res.clone().json().then((json) => {
                  const ckcKey = Object.keys(json || {}).find((k) => /ckc|license|payload|data/i.test(k)) || 'ckc';
                  post({ kind: 'licenseResponseShape', responseFormat: 'json', ckcKey });
                }).catch(() => {});
              } else {
                post({ kind: 'licenseResponseShape', responseFormat: 'binary', ckcKey: '' });
              }
            }).catch(() => {});
          }
          return promise;
        };
      }

      // 3. Hook XMLHttpRequest (Shaka / Video.js / hls.js often use XHR)
      const origOpen = XMLHttpRequest.prototype.open;
      const origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
      const origSend = XMLHttpRequest.prototype.send;

      XMLHttpRequest.prototype.open = function(method, url) {
        this.__streamyMethod = (method || 'GET').toUpperCase();
        this.__streamyURL = typeof url === 'string' ? url : String(url || '');
        this.__streamyHeaders = {};
        return origOpen.apply(this, arguments);
      };

      XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
        if (this.__streamyHeaders) this.__streamyHeaders[name] = String(value);
        return origSetHeader.apply(this, arguments);
      };

      XMLHttpRequest.prototype.send = function(body) {
        const url = this.__streamyURL || '';
        const method = this.__streamyMethod || 'GET';
        const headers = this.__streamyHeaders || {};

        if (isManifestURL(url)) {
          post({ kind: 'manifest', url, headers });
        }

        if (method === 'POST' && isLicenseURL(url)) {
          const shape = inspectBodyShape(body);
          post({
            kind: 'licenseRequest',
            url,
            headers,
            format: shape.format,
            spcKey: shape.spcKey || '',
            template: shape.template || {},
          });
          this.addEventListener('load', () => {
            try {
              const ct = (this.getResponseHeader('content-type') || '').toLowerCase();
              if (ct.includes('json') && typeof this.responseText === 'string') {
                const json = JSON.parse(this.responseText);
                const ckcKey = Object.keys(json || {}).find((k) => /ckc|license|payload|data/i.test(k)) || 'ckc';
                post({ kind: 'licenseResponseShape', responseFormat: 'json', ckcKey });
              } else {
                post({ kind: 'licenseResponseShape', responseFormat: 'binary', ckcKey: '' });
              }
            } catch (_) {}
          }, { once: true });
        }

        if (isCertURL(url)) {
          this.addEventListener('load', () => {
            try {
              if (this.response instanceof ArrayBuffer) {
                const b64 = toBase64(this.response);
                if (b64) post({ kind: 'certificate', base64: b64, source: 'xhr' });
              }
            } catch (_) {}
          }, { once: true });
        }

        return origSend.apply(this, arguments);
      };
    })();
    """#
}

struct CapturedFairPlayLicense: Sendable {
    enum RequestFormat: String, Sendable { case binary, form, json }
    enum ResponseFormat: String, Sendable { case binary, json }

    let url: URL
    let headers: [String: String]
    let requestFormat: RequestFormat
    let spcKey: String
    let template: [String: String]
    var responseFormat: ResponseFormat = .binary
    var ckcKey: String = "ckc"
}

@MainActor @Observable
final class HotstarFairPlayController {
    enum State: Equatable {
        case observing
        case handoffReady
        case playingNative
        case fallback(String)
    }

    var state: State = .observing
    var nativePlayer: AVPlayer?
    var diagnostic: String?
    var serviceHostSuffixes: [String] = []

    @ObservationIgnored private var manifestURL: URL?
    @ObservationIgnored private var manifestHeaders: [String: String] = [:]
    @ObservationIgnored private var certificateData: Data?
    @ObservationIgnored private var licenseConfig: CapturedFairPlayLicense?
    @ObservationIgnored private var contentKeySession: AVContentKeySession?
    @ObservationIgnored private var keyDelegate: FairPlayKeyDelegate?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var attemptedManifests: Set<URL> = []

    func receive(_ body: [String: Any]) {
        guard case .observing = state else { return }
        guard let kind = body["kind"] as? String else { return }

        switch kind {
        case "manifest":
            guard let raw = body["url"] as? String, let url = URL(string: raw) else { return }
            manifestURL = url
            manifestHeaders = (body["headers"] as? [String: String]) ?? [:]
            diagnostic = "Captured HLS manifest"
            maybeStartHandoff()

        case "certificate":
            guard let b64 = body["base64"] as? String, let data = Data(base64Encoded: b64), !data.isEmpty else { return }
            certificateData = data
            diagnostic = "Captured FairPlay certificate (\(data.count) B)"
            maybeStartHandoff()

        case "licenseRequest":
            guard let raw = body["url"] as? String, let url = URL(string: raw) else { return }
            let headers = (body["headers"] as? [String: String]) ?? [:]
            let fmt = CapturedFairPlayLicense.RequestFormat(rawValue: (body["format"] as? String) ?? "binary") ?? .binary
            let spcKey = (body["spcKey"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "spc"
            var template: [String: String] = [:]
            if let rawTemplate = body["template"] as? [String: Any] {
                for (k, v) in rawTemplate {
                    if let s = v as? String { template[k] = s }
                }
            }
            licenseConfig = CapturedFairPlayLicense(
                url: url,
                headers: headers,
                requestFormat: fmt,
                spcKey: spcKey,
                template: template
            )
            diagnostic = "Captured FairPlay license endpoint"
            maybeStartHandoff()

        case "licenseResponseShape":
            guard var current = licenseConfig else { return }
            if let fmt = body["responseFormat"] as? String,
               let parsed = CapturedFairPlayLicense.ResponseFormat(rawValue: fmt) {
                current.responseFormat = parsed
            }
            if let key = body["ckcKey"] as? String, !key.isEmpty {
                current.ckcKey = key
            }
            licenseConfig = current

        default:
            break
        }
    }

    private func maybeStartHandoff() {
        guard let manifestURL, !attemptedManifests.contains(manifestURL) else { return }
        // Require FairPlay cert + license endpoint before handing off a DRM stream.
        guard let certificateData, let licenseConfig else { return }
        attemptedManifests.insert(manifestURL)
        state = .handoffReady
        Task { await startNativePlayer(manifestURL: manifestURL, cert: certificateData, license: licenseConfig) }
    }

    private func startNativePlayer(manifestURL: URL, cert: Data, license: CapturedFairPlayLicense) async {
        let suffixes = serviceHostSuffixes
        let cookies = await InAppPlayer.dataStore.httpCookieStore.allCookies().filter { cookie in
            let d = cookie.domain.lowercased()
            if suffixes.isEmpty { return true }
            return suffixes.contains { d.contains($0) }
        }
        let cookieHeader = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]

        var assetHeaders = manifestHeaders
        assetHeaders["User-Agent"] = ServiceWebController.userAgent
        if let cookieHeader, assetHeaders["Cookie"] == nil {
            assetHeaders["Cookie"] = cookieHeader
        }

        let asset = AVURLAsset(url: manifestURL, options: ["AVURLAssetHTTPHeaderFieldsKey": assetHeaders])
        let session = AVContentKeySession(keySystem: .fairPlayStreaming)
        let delegate = FairPlayKeyDelegate(
            certificateData: cert,
            license: license,
            cookieHeader: cookieHeader
        ) { [weak self] errorMessage in
            Task { @MainActor in
                self?.failAndFallback(errorMessage)
            }
        }
        session.setDelegate(delegate, queue: DispatchQueue(label: "com.aditya.streamy.fairplay"))
        session.addContentKeyRecipient(asset)

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = true

        contentKeySession = session
        keyDelegate = delegate
        nativePlayer = player
        state = .playingNative
        diagnostic = "Native FairPlay active"

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            if observedItem.status == .readyToPlay {
                Task { @MainActor in DefaultSubtitles.enable(on: observedItem) }
            } else if observedItem.status == .failed {
                let message = observedItem.error?.localizedDescription ?? "AVPlayer failed to decode FairPlay stream."
                Task { @MainActor in
                    self?.failAndFallback(message)
                }
            }
        }

        player.play()
    }

    func returnToWeb(reason: String = "Switched to web player") {
        stopNative()
        state = .fallback(reason)
        diagnostic = reason
    }

    private func failAndFallback(_ reason: String) {
        guard case .playingNative = state else { return }
        stopNative()
        state = .fallback(reason)
        diagnostic = "FairPlay fallback: \(reason)"
    }

    func stopNative() {
        statusObservation?.invalidate()
        statusObservation = nil
        nativePlayer?.pause()
        nativePlayer = nil
        contentKeySession = nil
        keyDelegate = nil
    }
}

/// Bridges `AVContentKeySession` SPC challenges to JioHotstar's captured FairPlay license endpoint.
private final class FairPlayKeyDelegate: NSObject, AVContentKeySessionDelegate, @unchecked Sendable {
    private let certificateData: Data
    private let license: CapturedFairPlayLicense
    private let cookieHeader: String?
    private let onFailure: @Sendable (String) -> Void

    init(
        certificateData: Data,
        license: CapturedFairPlayLicense,
        cookieHeader: String?,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.certificateData = certificateData
        self.license = license
        self.cookieHeader = cookieHeader
        self.onFailure = onFailure
    }

    func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVContentKeyRequest) {
        handle(keyRequest)
    }

    func contentKeySession(_ session: AVContentKeySession, didProvideRenewingContentKeyRequest keyRequest: AVContentKeyRequest) {
        handle(keyRequest)
    }

    private func handle(_ keyRequest: AVContentKeyRequest) {
        Task {
            do {
                guard let identifier = keyRequest.identifier as? String else {
                    throw NSError(domain: "StreamyFairPlay", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing skd:// content identifier."])
                }
                let assetIDString = identifier.replacingOccurrences(of: "skd://", with: "")
                guard let contentIDData = assetIDString.data(using: .utf8) else {
                    throw NSError(domain: "StreamyFairPlay", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid content identifier."])
                }

                let spcData = try await keyRequest.makeStreamingContentKeyRequestData(
                    forApp: certificateData,
                    contentIdentifier: contentIDData
                )
                let ckcData = try await fetchCKC(spcData: spcData, contentID: assetIDString)
                let response = AVContentKeyResponse(fairPlayStreamingKeyResponseData: ckcData)
                keyRequest.processContentKeyResponse(response)
            } catch {
                keyRequest.processContentKeyResponseError(error)
                onFailure(error.localizedDescription)
            }
        }
    }

    private func fetchCKC(spcData: Data, contentID: String) async throws -> Data {
        var request = URLRequest(url: license.url, timeoutInterval: 15)
        request.httpMethod = "POST"
        for (field, value) in license.headers {
            let lower = field.lowercased()
            if lower == "content-length" || lower == "host" { continue }
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.setValue(ServiceWebController.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookieHeader, request.value(forHTTPHeaderField: "Cookie") == nil {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        let spcBase64 = spcData.base64EncodedString()
        switch license.requestFormat {
        case .binary:
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = spcData
        case .form:
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let encoded = spcBase64.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? spcBase64
            request.httpBody = "\(license.spcKey)=\(encoded)".data(using: .utf8)
        case .json:
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body = license.template
            body[license.spcKey] = spcBase64
            if body["assetId"] != nil { body["assetId"] = contentID }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "StreamyFairPlay", code: -3, userInfo: [NSLocalizedDescriptionKey: "No HTTP response from license server."])
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "StreamyFairPlay", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "License server returned HTTP \(http.statusCode)."])
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if license.responseFormat == .json || contentType.contains("json") {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for candidate in [license.ckcKey, "ckc", "license", "payload", "data"] {
                    if let b64 = json[candidate] as? String, let decoded = Data(base64Encoded: b64) {
                        return decoded
                    }
                }
            }
            throw NSError(domain: "StreamyFairPlay", code: -4, userInfo: [NSLocalizedDescriptionKey: "License JSON did not contain a readable CKC."])
        }

        // Some FairPlay servers return base64-encoded CKC as plain text; accept either raw binary or base64 text.
        if let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "<ckc>", with: "")
            .replacingOccurrences(of: "</ckc>", with: ""),
           let decoded = Data(base64Encoded: text), !decoded.isEmpty {
            return decoded
        }

        return data
    }
}
