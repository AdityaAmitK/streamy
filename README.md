# Streamy

**Every streaming app. One native home.**

Streamy is a native desktop & mobile companion for your streaming services — bringing **Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, FanCode, and YouTube** into one fast, unified app with **Persistent Watch Parties**, a **shared cross-platform video queue**, **built-in ad blocking**, and **one synced watchlist & history**.

- **Website & Downloads**: [streamy.adityakinjawadekar.com](https://streamy.adityakinjawadekar.com)
- **macOS**: Native SwiftUI + WebKit app (Apple Silicon, notarized, Sparkle auto-updates)
- **Windows**: Native WPF + WebView2 app (x64, Widevine DRM, SHA-256 verified auto-updates)
- **iOS / iPadOS**: Native SwiftUI companion with Watchlist, Search, History, and Play On Mac
- **Web**: React + Vite companion for Watch Party invites, library sync, and native auth bridge
- **Backend**: Single-binary Go server + SQLite (WAL) + WebSockets for real-time sync & WebRTC signaling

---

## Features

- **Persistent Watch Parties**: Create named rooms that stay saved in **Your Rooms** across sessions, pause automatically when everyone leaves, and support live chat, reactions, and WebRTC voice chat.
- **Shared Cross-Platform Queue**: Queue videos from YouTube, Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, FanCode, or any URL — add from Title Detail, right-click menus, current page, or pasted links, reorder/play any item, and auto-advance across platforms.
- **Per-Platform Series Next Episode Sync**: Platform-specific episode identity matching and native player hooks (Netflix Cadmium, YouTube `#movie_player`, plus JioHotstar, Prime Video, SonyLIV, ZEE5, and FanCode) keep episodes, play/pause, and seeks tightly synced across Mac and Windows.
- **Unified Search, Watchlist & History**: Search across all streaming platforms + YouTube in one place (`⌘K` / `Ctrl+K`), see where titles stream in your region, track Continue Watching, and sync across devices.
- **Built-in Ad Blocking**: Consolidated AdGuard rules and scriptlets served from the backend and enforced natively in WebKit (`WKContentRuleList`) and WebView2. On the Mac, each source has its own switch.

---

## Downloads

- **macOS (Apple Silicon, macOS 15+)**: [Download Streamy.dmg](https://streamy.adityakinjawadekar.com/Streamy.dmg)
- **Windows (64-bit, Windows 10/11)**: [Download Streamy-Setup.exe](https://streamy.adityakinjawadekar.com/Streamy-Setup.exe) or see [GitHub Releases](https://github.com/AdityaAmitK/streamy/releases)

---

## Architecture

```text
Sources/Streamy/    Native macOS SwiftUI + WebKit app (Swift Package)
windows/            Native Windows WPF + WebView2 app (.NET / C#) + NSIS installer
ios/                Native iOS / iPadOS SwiftUI app + Share Extension
web/                React + Vite web companion & WebRTC voice bridge
backend/            Go HTTP + WebSocket API server + SQLite store
deploy/             Example nginx & systemd unit files
Resources/          App icons, service icons, and AdGuard filter resources
```

---

## Building from Source

See [CONTRIBUTING.md](CONTRIBUTING.md) for full build instructions across macOS, Windows, Web, and the Go backend, and [backend/.env.example](backend/.env.example) for self-hosting configuration.

### Quick Start

```bash
# macOS (Swift 6 / Xcode)
swift build

# Go backend
cd backend
cp .env.example .env
go run ./cmd/server

# Web companion
cd web
npm ci
npm run dev
```

```powershell
# Windows (requires .NET SDK on Windows)
cd windows
dotnet publish Streamy.csproj -c Release -o publish
```

---

## Third-Party Notices & Disclaimer

- Streamy is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Netflix, Amazon, JioStar, Sony, ZEE, Google, FanCode, or any other streaming service. You need your own subscription to each service.
- Uses the TMDB API for catalog metadata (not endorsed or certified by TMDB).
- Includes AdGuard filter rules/scriptlets under their respective licenses (see `Resources/SonyLIV/LICENSE.adguard` and `Resources/SonyLIV/NOTICE`).
- Uses [Sparkle](https://sparkle-project.org/) on macOS for signed delta updates.

## License

MIT — see [LICENSE](LICENSE).
