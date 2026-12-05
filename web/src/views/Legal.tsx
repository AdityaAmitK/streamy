import { Link } from "../lib/router";
import { useTitle } from "../lib/hooks";

const UPDATED = "December 5, 2026";

export function PrivacyPolicy() {
  useTitle("Privacy Policy");

  return (
    <article style={{ maxWidth: 740, margin: "0 auto", padding: "8px 0 48px", lineHeight: 1.65 }}>
      <div className="page-head">
        <div>
          <h1>Privacy Policy</h1>
          <p className="fine">Last updated: {UPDATED}</p>
        </div>
      </div>

      <section style={{ marginTop: 18 }}>
        <h2>1. Overview</h2>
        <p>
          Streamy is an open-source desktop, mobile, and web companion for organizing your streaming services and hosting Watch Parties.
          This policy explains what data Streamy stores when you use the hosted service at{" "}
          <strong>streamy.adityakinjawadekar.com</strong> and our native apps.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>2. What We Collect</h2>
        <ul>
          <li>
            <strong>Account information:</strong> When you sign in with Google (via Firebase Authentication), we store your unique account ID,
            display name, and email address so your library and Watch Party rooms sync across devices.
          </li>
          <li>
            <strong>Library &amp; preferences:</strong> Your watchlist, playback history, followed series, region/language settings, and custom sources.
          </li>
          <li>
            <strong>Watch Party data:</strong> Room names, invite codes, queued video titles/URLs, playback position state, room chat messages,
            and active device presence while you are in a room.
          </li>
          <li>
            <strong>Device registration:</strong> Device name, platform (macOS, Windows, iOS, Web), and optional push notification tokens used for
            “Play On” handoff.
          </li>
        </ul>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>3. What We Never Collect</h2>
        <ul>
          <li>
            <strong>Streaming service credentials or cookies:</strong> Your sign-ins to Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, FanCode,
            YouTube, or any other streaming site stay strictly local inside your device’s WebKit or WebView2 container. Streamy never sees,
            reads, logs, or transmits those passwords or session cookies.
          </li>
          <li>
            <strong>Voice audio:</strong> Watch Party voice chat uses peer-to-peer WebRTC. Streamy’s server only relays connection signaling
            (and optional TURN traffic if needed); voice audio is never recorded or stored.
          </li>
          <li>
            <strong>Third-party ad tracking:</strong> Streamy does not sell your data or run third-party advertising trackers.
          </li>
        </ul>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>4. Third-Party Services</h2>
        <p>
          Streamy uses Firebase Authentication for Google Sign-In, the TMDB API for title posters and metadata, and streaming availability APIs
          for “Where to Watch” lookups. When you open a streaming service inside Streamy, that service’s own privacy policy applies to your
          activity on their site.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>5. Data Retention &amp; Deletion</h2>
        <p>
          You can remove items from your Watchlist or History, hide or delete persistent Watch Party rooms you created, or sign out at any time.
          To request full deletion of your Streamy account and all synced data, contact{" "}
          <a href="mailto:programmeraditya36@gmail.com">programmeraditya36@gmail.com</a> or open a request via our{" "}
          <a href="https://github.com/AdityaAmitK/streamy" target="_blank" rel="noopener noreferrer">
            GitHub repository
          </a>
          . You can also self-host the entire Go backend using the open-source code.
        </p>
      </section>

      <p style={{ marginTop: 28 }}>
        See also our <Link to="/terms">Terms of Service</Link>.
      </p>
    </article>
  );
}

export function TermsOfService() {
  useTitle("Terms of Service");

  return (
    <article style={{ maxWidth: 740, margin: "0 auto", padding: "8px 0 48px", lineHeight: 1.65 }}>
      <div className="page-head">
        <div>
          <h1>Terms of Service</h1>
          <p className="fine">Last updated: {UPDATED}</p>
        </div>
      </div>

      <section style={{ marginTop: 18 }}>
        <h2>1. Bring Your Own Subscriptions</h2>
        <p>
          Streamy is a client wrapper and Watch Party sync tool. Streamy does <strong>not</strong> host, stream, redistribute, or unlock any
          copyrighted video content, nor does it bypass DRM. You must hold your own valid subscription or account for each streaming service
          you open in Streamy, and you are responsible for complying with each service’s terms of use.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>2. No Affiliation</h2>
        <p>
          Streamy is an independent, open-source project. It is not affiliated with, endorsed by, or sponsored by Netflix, Amazon (Prime Video),
          JioStar (JioHotstar), Sony (SonyLIV), ZEE (ZEE5), Google (YouTube), FanCode, or TMDB. All product names, logos, and trademarks belong
          to their respective owners.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>3. Acceptable Use</h2>
        <p>
          When using hosted Watch Parties, you agree not to abuse the service, spam or harass other users, share unlawful URLs or content in
          rooms or chat, or attempt to disrupt the server or other users’ sessions. We reserve the right to remove abusive rooms or suspend
          accounts that violate these terms.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>4. Open-Source License &amp; Disclaimer</h2>
        <p>
          Streamy’s source code is licensed under the{" "}
          <a href="https://github.com/AdityaAmitK/streamy/blob/main/LICENSE" target="_blank" rel="noopener noreferrer">
            MIT License
          </a>
          . Both the software and the hosted service at streamy.adityakinjawadekar.com are provided “as is”, without warranties of any kind,
          including uptime, continued compatibility with third-party streaming sites, or fitness for a particular purpose.
        </p>
      </section>

      <section style={{ marginTop: 18 }}>
        <h2>5. Contact</h2>
        <p>
          Questions about these terms? Reach out at{" "}
          <a href="mailto:programmeraditya36@gmail.com">programmeraditya36@gmail.com</a>.
        </p>
      </section>

      <p style={{ marginTop: 28 }}>
        See also our <Link to="/privacy">Privacy Policy</Link>.
      </p>
    </article>
  );
}
