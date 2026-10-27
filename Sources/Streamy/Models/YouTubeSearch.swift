import Observation
import WebKit

struct YouTubeResult: Identifiable {
    let id: String
    let title: String
    let channel: String
    let url: URL
    let artwork: URL?
}

@MainActor @Observable
final class YouTubeSearch: NSObject, WKNavigationDelegate {
    private(set) var results: [YouTubeResult] = []
    private(set) var loading = false
    private(set) var error: String?
    private var query = ""
    private var navigation: WKNavigation?
    private var extraction: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    @ObservationIgnored private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        view.customUserAgent = ServiceWebController.userAgent
        view.navigationDelegate = self
        return view
    }()

    func search(_ term: String) {
        extraction?.cancel()
        timeout?.cancel()
        webView.stopLoading()
        query = term
        results = []
        error = nil
        guard term.count >= 2 else { loading = false; return }
        loading = true
        navigation = webView.load(URLRequest(url: StreamingService.youtube.searchURL(for: term)))
        let requested = term
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            guard let self, !Task.isCancelled, self.query == requested else { return }
            self.extraction?.cancel()
            self.webView.stopLoading()
            self.loading = false
            self.error = "YouTube results took too long. Open YouTube search to try there."
        }
        extraction = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<12 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled, self.query == requested else { return }
                do {
                    let value = try await self.webView.evaluateJavaScript(#"""
                    Array.from(document.querySelectorAll('ytd-video-renderer')).slice(0, 12).map(row => {
                      const link = row.querySelector('a#video-title');
                      const url = link?.href;
                      const id = url ? new URL(url).searchParams.get('v') : null;
                      return { id, title: link?.textContent?.trim(), channel: row.querySelector('#channel-name a')?.textContent?.trim() || '' };
                    }).filter(item => item.id && item.title)
                    """#)
                    guard !Task.isCancelled, self.query == requested else { return }
                    let rows = value as? [[String: String]] ?? []
                    let found = rows.compactMap { row -> YouTubeResult? in
                        guard let id = row["id"], id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil,
                              let title = row["title"], let url = URL(string: "https://www.youtube.com/watch?v=\(id)") else { return nil }
                        return YouTubeResult(id: id, title: title, channel: row["channel"] ?? "", url: url,
                                             artwork: URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"))
                    }
                    if !found.isEmpty { self.timeout?.cancel(); self.results = found; self.loading = false; return }
                } catch { continue }
            }
            guard !Task.isCancelled, self.query == requested else { return }
            self.timeout?.cancel()
            self.loading = false
            self.error = "YouTube results are unavailable. Open YouTube search to try there."
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(navigation) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(navigation) }
    private func failed(_ navigation: WKNavigation?) {
        guard navigation === self.navigation else { return }
        extraction?.cancel()
        timeout?.cancel()
        loading = false
        error = "Couldn’t load YouTube results. Open YouTube search to try there."
    }
}
