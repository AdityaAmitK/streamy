import { useCallback, useEffect, useState } from "react";
import { Activity, Download, Globe, Lock, RefreshCw, ShieldAlert, Tv, Users } from "lucide-react";
import { session, signIn } from "../lib/auth";
import { api, client } from "../lib/client";
import { useTitle } from "../lib/hooks";
import { useStore } from "../lib/store";

interface DayPoint {
  day: string;
  pageviews: number;
  signups: number;
  downloadsMac: number;
  downloadsWindows: number;
}

interface MetricCount {
  key: string;
  count: number;
}

interface AdminUser {
  name: string;
  email: string;
  createdAt: number;
  lastSeenAt: number;
}

interface AdminRoom {
  code: string;
  name: string;
  title: string;
  service: string;
  memberCount: number;
  queueCount: number;
  isPlaying: boolean;
  updatedAt: number;
}

interface AnalyticsPayload {
  generatedAt: number;
  overview: {
    totalUsers: number;
    newUsers24h: number;
    newUsers7d: number;
    activeUsers24h: number;
    activeUsers7d: number;
    pageviewsToday: number;
    pageviewsTotal: number;
    downloadsMac: number;
    downloadsWindows: number;
    activeRooms: number;
    liveMembers: number;
    queuedVideos: number;
    partyMessages: number;
  };
  days: DayPoint[];
  topPages: MetricCount[];
  platforms: MetricCount[];
  relayUsage: MetricCount[];
  recentUsers: AdminUser[];
  rooms: AdminRoom[];
}

function fmtRelative(ms: number): string {
  if (!ms) return "—";
  const diffSec = Math.max(0, Math.floor((Date.now() - ms) / 1000));
  if (diffSec < 60) return "just now";
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)}m ago`;
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)}h ago`;
  return `${Math.floor(diffSec / 86400)}d ago`;
}

function StatCard({ label, value, sub, icon }: { label: string; value: number | string; sub?: string; icon: React.ReactNode }) {
  return (
    <div
      style={{
        background: "var(--surface-1, #14161d)",
        border: "1px solid var(--border, rgba(255,255,255,0.08))",
        borderRadius: 12,
        padding: "14px 16px",
        display: "flex",
        flexDirection: "column",
        gap: 6,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", opacity: 0.7, fontSize: 12 }}>
        <span>{label}</span>
        {icon}
      </div>
      <div style={{ fontSize: 26, fontWeight: 700, letterSpacing: "-0.02em" }}>{value}</div>
      {sub && <div style={{ fontSize: 12, opacity: 0.65 }}>{sub}</div>}
    </div>
  );
}

export function Admin() {
  useTitle("Admin Analytics");
  const auth = useStore(session);
  const user = auth?.user;
  const [data, setData] = useState<AnalyticsPayload | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async () => {
    if (!user) return;
    setLoading(true);
    setError(null);
    try {
      const res = (await client.mutation(api.admin.analytics, {})) as AnalyticsPayload;
      setData(res);
    } catch (err: any) {
      setData(null);
      setError(err?.message || "Could not load analytics.");
    } finally {
      setLoading(false);
    }
  }, [user]);

  useEffect(() => {
    void load();
  }, [load]);

  if (!user) {
    return (
      <div style={{ maxWidth: 460, margin: "80px auto", textAlign: "center" }}>
        <Lock size={34} style={{ opacity: 0.7, marginBottom: 12 }} />
        <h2>Admin Analytics</h2>
        <p style={{ opacity: 0.7, margin: "8px 0 18px" }}>Sign in with an authorized admin account to view traffic and usage.</p>
        <button className="btn primary" onClick={() => void signIn()}>
          Sign In with Google
        </button>
      </div>
    );
  }

  if (error) {
    return (
      <div style={{ maxWidth: 480, margin: "80px auto", textAlign: "center" }}>
        <ShieldAlert size={34} style={{ color: "#f87171", marginBottom: 12 }} />
        <h2>Access Restricted</h2>
        <p style={{ opacity: 0.75, margin: "8px 0 18px" }}>{error}</p>
        <button className="btn" onClick={() => void load()} disabled={loading}>
          Retry
        </button>
      </div>
    );
  }

  if (!data) {
    return (
      <div style={{ maxWidth: 960, margin: "40px auto", opacity: 0.7 }}>
        Loading analytics…
      </div>
    );
  }

  const o = data.overview;
  const maxPv = Math.max(1, ...data.days.map((d) => d.pageviews));
  const maxSignups = Math.max(1, ...data.days.map((d) => d.signups));

  return (
    <div style={{ maxWidth: 1120, margin: "0 auto", paddingBottom: 48 }}>
      <div className="page-head" style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12, flexWrap: "wrap" }}>
        <div>
          <h1>Admin Analytics</h1>
          <p className="fine">Private owner dashboard · updated {fmtRelative(data.generatedAt)}</p>
        </div>
        <button className="btn" onClick={() => void load()} disabled={loading}>
          <RefreshCw size={15} />
          {loading ? "Refreshing…" : "Refresh"}
        </button>
      </div>

      {/* KPI Grid */}
      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(195px, 1fr))", gap: 12, marginTop: 14 }}>
        <StatCard label="Total Users" value={o.totalUsers} sub={`+${o.newUsers24h} today · +${o.newUsers7d} in 7d`} icon={<Users size={15} />} />
        <StatCard label="Active Users" value={o.activeUsers24h} sub={`${o.activeUsers7d} active in last 7d`} icon={<Activity size={15} />} />
        <StatCard label="Web Pageviews" value={o.pageviewsToday} sub={`${o.pageviewsTotal.toLocaleString()} all-time`} icon={<Globe size={15} />} />
        <StatCard
          label="App Downloads"
          value={o.downloadsMac + o.downloadsWindows}
          sub={`Mac ${o.downloadsMac} · Windows ${o.downloadsWindows}`}
          icon={<Download size={15} />}
        />
        <StatCard
          label="Watch Parties"
          value={o.activeRooms}
          sub={`${o.liveMembers} online · ${o.queuedVideos} queued · ${o.partyMessages} msgs`}
          icon={<Tv size={15} />}
        />
      </div>

      {/* 14-Day Traffic & Signups Charts */}
      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(320px, 1fr))", gap: 14, marginTop: 18 }}>
        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 12px", fontSize: 14 }}>Daily Pageviews (14 days)</h3>
          <div style={{ display: "flex", alignItems: "flex-end", gap: 6, height: 120 }}>
            {data.days.map((d) => (
              <div key={d.day} style={{ flex: 1, display: "flex", flexDirection: "column", alignItems: "center", gap: 4 }} title={`${d.day}: ${d.pageviews} views, ${d.downloadsMac} Mac DL, ${d.downloadsWindows} Win DL`}>
                <div
                  style={{
                    width: "100%",
                    height: Math.max(4, Math.round((d.pageviews / maxPv) * 96)),
                    background: "linear-gradient(180deg, #60a5fa, #3b82f6)",
                    borderRadius: 4,
                  }}
                />
                <span style={{ fontSize: 10, opacity: 0.55 }}>{d.day.slice(8)}</span>
              </div>
            ))}
          </div>
        </section>

        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 12px", fontSize: 14 }}>Daily Signups (14 days)</h3>
          <div style={{ display: "flex", alignItems: "flex-end", gap: 6, height: 120 }}>
            {data.days.map((d) => (
              <div key={d.day} style={{ flex: 1, display: "flex", flexDirection: "column", alignItems: "center", gap: 4 }} title={`${d.day}: ${d.signups} signups`}>
                <div
                  style={{
                    width: "100%",
                    height: Math.max(4, Math.round((d.signups / maxSignups) * 96)),
                    background: "linear-gradient(180deg, #34d399, #10b981)",
                    borderRadius: 4,
                  }}
                />
                <span style={{ fontSize: 10, opacity: 0.55 }}>{d.day.slice(8)}</span>
              </div>
            ))}
          </div>
        </section>
      </div>

      {/* Breakdowns: Top Pages, Platforms, Relay Usage */}
      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(260px, 1fr))", gap: 14, marginTop: 18 }}>
        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 10px", fontSize: 14 }}>Top Pages</h3>
          {data.topPages.length === 0 ? (
            <p className="fine">No pageviews recorded yet.</p>
          ) : (
            <div style={{ display: "flex", flexDirection: "column", gap: 6, fontSize: 13 }}>
              {data.topPages.map((p) => (
                <div key={p.key} style={{ display: "flex", justifyContent: "space-between" }}>
                  <code style={{ opacity: 0.85 }}>{p.key}</code>
                  <strong>{p.count}</strong>
                </div>
              ))}
            </div>
          )}
        </section>

        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 10px", fontSize: 14 }}>Registered Devices by Platform</h3>
          {data.platforms.length === 0 ? (
            <p className="fine">No devices registered.</p>
          ) : (
            <div style={{ display: "flex", flexDirection: "column", gap: 6, fontSize: 13 }}>
              {data.platforms.map((p) => (
                <div key={p.key} style={{ display: "flex", justifyContent: "space-between" }}>
                  <span style={{ textTransform: "capitalize" }}>{p.key}</span>
                  <strong>{p.count}</strong>
                </div>
              ))}
            </div>
          )}
        </section>

        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 10px", fontSize: 14 }}>API Relay Usage (This Month)</h3>
          {data.relayUsage.length === 0 ? (
            <p className="fine">No external relay calls this month.</p>
          ) : (
            <div style={{ display: "flex", flexDirection: "column", gap: 6, fontSize: 13 }}>
              {data.relayUsage.map((r) => (
                <div key={r.key} style={{ display: "flex", justifyContent: "space-between" }}>
                  <span style={{ textTransform: "uppercase" }}>{r.key}</span>
                  <strong>{r.count.toLocaleString()}</strong>
                </div>
              ))}
            </div>
          )}
        </section>
      </div>

      {/* Rooms & Recent Users */}
      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(340px, 1fr))", gap: 14, marginTop: 18 }}>
        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 10px", fontSize: 14 }}>Persistent Watch Parties</h3>
          {data.rooms.length === 0 ? (
            <p className="fine">No active rooms.</p>
          ) : (
            <div style={{ display: "flex", flexDirection: "column", gap: 8, fontSize: 13 }}>
              {data.rooms.map((r) => (
                <div key={r.code} style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, paddingBottom: 6, borderBottom: "1px solid rgba(255,255,255,0.06)" }}>
                  <div style={{ minWidth: 0 }}>
                    <div style={{ fontWeight: 600, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                      {r.name || "Watch Party"} <code style={{ opacity: 0.6, fontSize: 11 }}>{r.code}</code>
                    </div>
                    <div style={{ fontSize: 11.5, opacity: 0.65, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                      {r.title || "Empty queue"} {r.service ? `· ${r.service}` : ""}
                    </div>
                  </div>
                  <div style={{ textAlign: "right", flexShrink: 0, fontSize: 11.5 }}>
                    <div style={{ color: r.memberCount > 0 ? "#34d399" : undefined }}>{r.memberCount} online · {r.queueCount} queued</div>
                    <div style={{ opacity: 0.55 }}>{fmtRelative(r.updatedAt)}</div>
                  </div>
                </div>
              ))}
            </div>
          )}
        </section>

        <section style={{ background: "var(--surface-1, #14161d)", border: "1px solid var(--border, rgba(255,255,255,0.08))", borderRadius: 12, padding: 16 }}>
          <h3 style={{ margin: "0 0 10px", fontSize: 14 }}>Recent Users</h3>
          <div style={{ display: "flex", flexDirection: "column", gap: 8, fontSize: 13 }}>
            {data.recentUsers.map((u, i) => (
              <div key={`${u.email}-${i}`} style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, paddingBottom: 6, borderBottom: "1px solid rgba(255,255,255,0.06)" }}>
                <div style={{ minWidth: 0 }}>
                  <div style={{ fontWeight: 600, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>{u.name || "User"}</div>
                  <div style={{ fontSize: 11.5, opacity: 0.65, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>{u.email || "—"}</div>
                </div>
                <div style={{ textAlign: "right", flexShrink: 0, fontSize: 11.5, opacity: 0.65 }}>
                  <div>Seen {fmtRelative(u.lastSeenAt)}</div>
                  <div>Joined {fmtRelative(u.createdAt)}</div>
                </div>
              </div>
            ))}
          </div>
        </section>
      </div>
    </div>
  );
}
