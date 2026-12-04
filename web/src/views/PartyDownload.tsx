import { useEffect, useState } from "react";
import { Check, Copy, Download as DownloadIcon, ExternalLink, Monitor, Users } from "lucide-react";
import { useTitle } from "../lib/hooks";
import { useParams } from "../lib/router";

const isWindows = typeof navigator !== "undefined" && /Win/i.test(navigator.platform || navigator.userAgent);

export function PartyDownload() {
  const params = useParams();
  const code = (params.code ?? "").trim().toUpperCase().replace(/[^A-Z0-9]/g, "");
  const [copied, setCopied] = useState(false);

  useTitle(code ? `Watch Party ${code}` : "Watch Party");

  // Automatically hand off invite links to the installed Mac or Windows Streamy app.
  useEffect(() => {
    if (!code) return;
    const timer = window.setTimeout(() => {
      window.location.href = `streamy://party/${code}`;
    }, 120);
    return () => window.clearTimeout(timer);
  }, [code]);

  const copyCode = () => {
    if (!code) return;
    navigator.clipboard?.writeText(code).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1800);
    }).catch(() => {});
  };

  const windowsCard = (
    <section className="download-card" aria-labelledby="party-win-title" key="windows">
      <span className="icon" style={{ display: "grid", placeItems: "center", background: "var(--surface-2)" }}>
        <Monitor size={34} />
      </span>
      <h2 id="party-win-title">Streamy for Windows</h2>
      <p>Native Windows app with built-in DRM playback, synced Watch Parties, and live voice chat — no browser extension needed.</p>
      <div className="row wrap">
        <a className={`btn ${isWindows ? "primary " : ""}lg`} href="/Streamy-Setup.exe">
          <DownloadIcon />
          Install for Windows
        </a>
      </div>
      <p className="fine">Windows 10 or later · 64-bit (x64)</p>
    </section>
  );

  const macCard = (
    <section className="download-card" aria-labelledby="party-mac-title" key="mac">
      <img className="icon" src="/assets/icon-512.png" alt="" width={72} height={72} />
      <h2 id="party-mac-title">Streamy for Mac</h2>
      <p>Native macOS app with synced Watch Parties, voice chat, ad blocking, and every streaming service in one window.</p>
      <div className="row wrap">
        <a className={`btn ${isWindows ? "" : "primary "}lg`} href="/Streamy.dmg">
          <DownloadIcon />
          Download for Mac
        </a>
      </div>
      <p className="fine">macOS 15 or later · Apple silicon · Notarized by Apple</p>
    </section>
  );

  return (
    <>
      <div className="page-head">
        <div>
          <h1>{code ? `Join Watch Party ${code}` : "Watch Parties live in the Streamy app"}</h1>
          <p>
            {code
              ? "Open this invite in Streamy on Mac or Windows to sync playback and voice natively — no browser extension required."
              : "Watch Parties with synchronized playback and voice chat run natively in Streamy for Mac and Windows."}
          </p>
        </div>
      </div>

      {code && (
        <section className="panel" style={{ marginBottom: 20 }}>
          <div className="row wrap" style={{ alignItems: "center", justifyContent: "space-between", gap: 12 }}>
            <div className="row" style={{ alignItems: "center", gap: 10 }}>
              <Users size={20} />
              <div>
                <div style={{ fontSize: "0.82rem", color: "var(--muted)" }}>Room code</div>
                <div style={{ fontSize: "1.35rem", fontWeight: 700, letterSpacing: "0.08em" }}>{code}</div>
              </div>
            </div>
            <div className="row wrap" style={{ gap: 8 }}>
              <a className="btn primary" href={`streamy://party/${code}`}>
                <ExternalLink />
                Open in Streamy App
              </a>
              <button className="btn" onClick={copyCode}>
                {copied ? <Check /> : <Copy />}
                {copied ? "Copied" : "Copy code"}
              </button>
            </div>
          </div>
        </section>
      )}

      <div className="download-hero">
        {isWindows ? [windowsCard, macCard] : [macCard, windowsCard]}
      </div>
    </>
  );
}
