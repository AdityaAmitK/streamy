import { Apple, Download as DownloadIcon, Smartphone } from "lucide-react";
import { useTitle } from "../lib/hooks";

export function Download() {
  useTitle("Get the apps");
  return (
    <>
      <div className="page-head">
        <div>
          <span className="eyebrow">Streamy apps</span>
          <h1>Watch in Streamy everywhere</h1>
          <p>The web app keeps your library and watch parties in the browser. The apps play every service in one window, track your progress and join the same parties.</p>
        </div>
      </div>
      <div className="download-hero">
        <section className="download-card" aria-labelledby="mac-title">
          <img className="icon" src="/assets/icon-512.png" alt="" width={72} height={72} />
          <h2 id="mac-title">Streamy for Mac</h2>
          <p>Every streaming service in one window, with ad blocking, picture in picture, history that remembers where you stopped, and watch parties.</p>
          <ul>
            <li>Open the disk image and drag Streamy to Applications.</li>
            <li>New versions install themselves.</li>
          </ul>
          <div className="row wrap">
            <a className="btn primary lg" href="/Streamy.dmg">
              <DownloadIcon />
              Download for Mac
            </a>
          </div>
          <p className="fine">Free · macOS 15 or later · Apple silicon · Notarized by Apple</p>
        </section>
        <section className="download-card" aria-labelledby="ios-title">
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
      </div>
    </>
  );
}
