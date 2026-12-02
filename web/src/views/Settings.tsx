import { useState } from "react";
import { LogIn, LogOut, Moon, Sun, Trash2, UserRound } from "lucide-react";
import { Avatar, Notice, PlatformIcon, Switch, platformLabel } from "../components/ui";
import { session, signIn, signOut } from "../lib/auth";
import { api, convex, deviceId, errorMessage, type Device } from "../lib/convex";
import { useConvexQuery, useTitle } from "../lib/hooks";
import { relativeTime } from "../lib/media";
import { COUNTRIES, country, countryName, displayName, theme } from "../lib/prefs";
import { useStore } from "../lib/store";
import { library } from "../lib/sync";
import { toast } from "../lib/toast";

export function Settings() {
  useTitle("Settings");
  const user = useStore(session)?.user;
  const lib = useStore(library);
  const region = useStore(country);
  const mode = useStore(theme);
  const name = useStore(displayName);
  const devices = useConvexQuery(api.devices.list, user ? {} : null, true);
  const [busy, setBusy] = useState(false);

  const removeDevice = async (device: Device) => {
    try {
      await convex.mutation(api.devices.remove, { deviceId: device.deviceId });
      toast(`Signed out ${device.name}.`, "success");
    } catch (error) {
      toast(errorMessage(error), "error");
    }
  };

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Settings</h1>
          <p>Your account, region and how Streamy looks in this browser.</p>
        </div>
      </div>
      <div className="settings">
        <section className="panel" aria-labelledby="account-title">
          <div className="panel-title" id="account-title">
            <UserRound />
            Account
          </div>
          {user ? (
            <div className="row wrap between">
              <div className="row">
                <Avatar name={user.name || user.email} size="lg" />
                <div>
                  <b style={{ display: "block" }}>{user.name || "Signed in"}</b>
                  <span className="muted" style={{ fontSize: "0.88rem" }}>
                    {user.email}
                  </span>
                  <div className="muted" style={{ fontSize: "0.78rem", marginTop: 2 }}>
                    {lib.status === "synced" ? `Synced · ${lib.watchlist.length} saved · ${lib.history.length} in history` : lib.status === "loading" ? "Syncing your library…" : lib.message ?? "Sync paused"}
                  </div>
                </div>
              </div>
              <button className="btn" onClick={signOut}>
                <LogOut />
                Sign out
              </button>
            </div>
          ) : (
            <div className="row wrap between">
              <p className="muted" style={{ maxWidth: "52ch" }}>
                Sign in with the Google account you use in Streamy on Mac or iPhone to sync your watchlist and history, and send titles between devices.
              </p>
              <button
                className="btn primary"
                disabled={busy}
                onClick={() => {
                  setBusy(true);
                  signIn().catch((error) => {
                    setBusy(false);
                    toast(error.message, "error");
                  });
                }}
              >
                <LogIn />
                Sign in with Google
              </button>
            </div>
          )}
        </section>

        <section className="panel" aria-labelledby="prefs-title">
          <div className="panel-title" id="prefs-title">
            Preferences
          </div>
          <div className="setting">
            <div className="label">
              <b>Country</b>
              <span>Where-to-watch and popular titles follow this region.</span>
            </div>
            <select className="select" style={{ width: 220 }} value={region} onChange={(e) => country.set(e.target.value)} aria-label="Country">
              {[...new Set([region, ...COUNTRIES])].map((code) => (
                <option key={code} value={code}>
                  {countryName(code)} ({code})
                </option>
              ))}
            </select>
          </div>
          <div className="setting">
            <div className="label">
              <b>Watch party name</b>
              <span>What friends see in parties and chat.</span>
            </div>
            <input className="input" style={{ width: 220 }} value={name} placeholder={user?.name ?? "Your name"} maxLength={40} onChange={(e) => displayName.set(e.target.value)} aria-label="Watch party name" />
          </div>
          <div className="setting">
            <div className="label">
              <b>Dark mode</b>
              <span>The cinema look. Turn off for light mode.</span>
            </div>
            <div className="row">
              {mode === "dark" ? <Moon size={16} className="muted" /> : <Sun size={16} className="muted" />}
              <Switch checked={mode === "dark"} onChange={(dark) => theme.set(dark ? "dark" : "light")} label="Dark mode" />
            </div>
          </div>
        </section>

        <section className="panel" aria-labelledby="devices-title">
          <div className="panel-title" id="devices-title">
            Linked devices
          </div>
          {!user ? (
            <p className="muted">Sign in to see the devices on your account.</p>
          ) : devices.error ? (
            <Notice tone="error">{devices.error}</Notice>
          ) : !devices.data ? (
            <div className="row">
              <span className="spinner" /> Loading…
            </div>
          ) : (
            <div>
              {devices.data.map((device: Device) => {
                const self = device.deviceId === deviceId();
                return (
                  <div className="device" key={device.deviceId}>
                    <span className="ico">
                      <PlatformIcon platform={device.platform} size={19} />
                    </span>
                    <span className="info">
                      <b>
                        {device.name}
                        {self && <span className="badge ok" style={{ marginLeft: 8 }}>This browser</span>}
                      </b>
                      <span>
                        {platformLabel(device.platform)} · last seen {relativeTime(device.lastSeen)}
                      </span>
                    </span>
                    {!self && (
                      <button className="btn sm icon danger" title={`Remove ${device.name}`} aria-label={`Remove ${device.name}`} onClick={() => removeDevice(device)}>
                        <Trash2 />
                      </button>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </section>
      </div>
    </>
  );
}
