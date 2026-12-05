# Contributing to Streamy

Contributions, bug reports, and platform improvements are welcome!

## Prerequisites

- **macOS app**: macOS 15+ and Xcode 16+ (Swift 6)
- **Windows app**: Windows 10/11, .NET 8 SDK (builds `net48` WPF via reference assemblies), WebView2 Runtime, and NSIS (optional, for installer packaging)
- **Backend**: Go 1.23+
- **Web companion**: Node.js 20+ and npm

## Building Locally

### macOS
```bash
swift build
# Or build a local .app bundle:
bash scripts/build-app.sh
```

### Go Backend
```bash
cd backend
cp .env.example .env   # fill in your Firebase / TMDB keys for local dev
go build ./...
go vet ./...
go run ./cmd/server
```

### Windows
```powershell
cd windows
dotnet build Streamy.csproj -c Release
dotnet publish Streamy.csproj -c Release -o publish
```

### Web Companion
```bash
cd web
npm ci
npm run dev
```

## Pull Request Guidelines

- Keep PRs focused and describe the user-facing problem and fix clearly.
- Never commit secrets, API keys, SSH keys, personal server IPs, or signing certificates.
- Verify the relevant build (`swift build`, `go build ./...`, `dotnet build`, or `npm run build`) before opening a PR.
