import AppKit

/// Optional macOS default web handler. Keep unrelated clicks out of Streamy's
/// window lifecycle and explicitly address the browser to avoid routing loops.
@MainActor
final class LinkRouter: NSObject, NSApplicationDelegate {
    private struct PublishedSites: Decodable { let hosts: [String] }

    private func publishedHosts() -> [String] {
        let file = URL.applicationSupportDirectory
            .appending(path: "com.aditya.streamy/search-links.json")
        guard let data = try? Data(contentsOf: file),
              let sites = try? JSONDecoder().decode(PublishedSites.self, from: data) else { return [] }
        return sites.hosts
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let sites = publishedHosts()
        let workspace = NSWorkspace.shared
        let streamy = URL(fileURLWithPath: "/Applications/Streamy.app")
        for url in urls {
            if url.isFileURL, ["htm", "html"].contains(url.pathExtension.lowercased()) {
                openBrowser(url)
                continue
            }
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = url.host?.lowercased() else { continue }
            let supported = sites.contains { host == $0 || host.hasSuffix("." + $0) }
            if supported && Bundle(url: streamy)?.bundleIdentifier == "com.aditya.streamy" {
                workspace.open([url], withApplicationAt: streamy, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if error != nil { Task { @MainActor in self.openBrowser(url) } }
                }
            } else {
                openBrowser(url)
            }
        }
    }

    private func openBrowser(_ url: URL) {
        let workspace = NSWorkspace.shared
        guard let browser = workspace.urlForApplication(withBundleIdentifier: "com.pauldavis.crest")
                ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return }
        workspace.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
    }
}

let router = LinkRouter()
let app = NSApplication.shared
app.delegate = router
app.run()
