import { Apple, Code2, Download as DownloadIcon, Monitor, Smartphone } from "lucide-react";
import { useTitle } from "../lib/hooks";

const isWindows = typeof navigator !== "undefined" && /Win/i.test(navigator.platform || navigator.userAgent);

export function Download() {
  useTitle("Get the apps");

  const windowsCard = (
    <section className="download-card" aria-labelledby="win-title" key="windows">
      <span className="icon" style={{ display: "grid", placeItems: "center", background: "var(--surface-2)" }}>
        <Monitor size={34} />
      </span>
      <h2 id="win-title">Streamy for Windows</h2>
      <p>Every streaming service in one window with Widevine playback, built-in ad blocking, persistent Watch Parties, and a shared cross-platform queue.</p>
      <ul>
        <li>Run the installer to add Streamy and register streamy:// links.</li>
        <li>SHA-256 verified updates right from Settings → Check for Updates.</li>
      </ul>
      <div className="row wrap">
        <a className={`btn ${isWindows ? "primary " : ""}lg`} href="/Streamy-Setup.exe">
          <DownloadIcon />
          Install for Windows
        </a>
      </div>
      <p className="fine">Free · Windows 10 or later · 64-bit (x64)</p>
    </section>
  );

  const macCard = (
    <section className="download-card" aria-labelledby="mac-title" key="mac">
      <img className="icon" src="/assets/icon-512.png" alt="" width={72} height={72} />
      <h2 id="mac-title">Streamy for Mac</h2>
      <p>Every streaming service in one window, with ad blocking, picture in picture, history that remembers where you stopped, and watch parties.</p>
      <ul>
        <li>Open the disk image and drag Streamy to Applications.</li>
        <li>New versions install themselves.</li>
      </ul>
      <div className="row wrap">
        <a className={`btn ${isWindows ? "" : "primary "}lg`} href="/Streamy.dmg">
          <DownloadIcon />
          Download for Mac
        </a>
      </div>
      <p className="fine">Free · macOS 15 or later · Apple silicon · Notarized by Apple</p>
    </section>
  );

  const iosCard = (
    <section className="download-card" aria-labelledby="ios-title" key="ios">
      <span className="icon" style={{ display: "grid", placeItems: "center", background: "var(--surface-2)" }}>
        <Smartphone size={34} />
      </span>
      <h2 id="ios-title">iPhone &amp; iPad</h2>
      <p>Shares the same library and opens each title straight in the service’s own app. It’s an invite-only beta on TestFlight for now.</p>
      <ul>
        <li>Ask Aditya for a TestFlight invite.</li>
        <li>Install TestFlight from the App Store, then accept the invite.</li>
        <li>Sign in with the same Google account to sync.</li>
      </ul>
      <div className="row wrap">
        <a className="btn lg" href="https://apps.apple.com/app/testflight/id899247664" target="_blank" rel="noopener noreferrer">
          <Apple />
          Get TestFlight
        </a>
      </div>
      <p className="fine">iOS and iPadOS 18 or later</p>
    </section>
  );

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Download Streamy</h1>
          <p>The native apps play every streaming service in one window, track your progress, and host synced Watch Parties with voice chat.</p>
        </div>
      </div>
      <div className="download-hero">
        {isWindows ? [windowsCard, macCard, iosCard] : [macCard, windowsCard, iosCard]}
      </div>
      <section className="download-card" style={{ marginTop: 20, maxWidth: 680 }} aria-labelledby="oss-title">
        <span className="icon" style={{ display: "grid", placeItems: "center", background: "var(--surface-2)" }}>
          <Code2 size={30} />
        </span>
        <h2 id="oss-title">Open Source</h2>
        <p>Streamy is free and open source under the MIT License — native SwiftUI on macOS/iOS, native WPF on Windows, and a single-binary Go backend.</p>
        <div className="row wrap">
          <a className="btn lg" href="https://github.com/AdityaAmitK/streamy" target="_blank" rel="noopener noreferrer">
            View on GitHub
          </a>
        </div>
      </section>
    </>
  );
}
