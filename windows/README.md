# Streamy for Windows

Native Windows desktop app built with .NET Framework 4.8 and Microsoft Edge WebView2 (~3 MB installer).

- Loads the hosted web app at <https://streamy.adityakinjawadekar.com>, so web UI updates apply automatically without reinstalling.
- Uses Microsoft Edge WebView2's built-in PlayReady + Widevine DRM, so Prime Video, Netflix, and other protected streams play natively without castLabs EVS signing.
- Uses separate persistent profiles (`%LOCALAPPDATA%\Streamy\web-profile` and `player-profile`) so web and provider logins persist across restarts.
- Registers `streamy://` for Watch Party deep links, runs AdGuard network + cosmetic blocking in the player window, and relays Watch Party playback sync directly without needing the Chrome extension.

## Build on Windows

```powershell
cd windows
dotnet publish Streamy.csproj -c Release -o publish
New-Item -ItemType Directory -Force release | Out-Null
makensis installer\streamy.nsi
```

Output: `windows/release/Streamy-Setup-0.2.0.exe`.
