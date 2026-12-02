import { useState } from "react";
import { ExternalLink, MonitorSmartphone, Send } from "lucide-react";
import { openExternal } from "../lib/actions";
import { session, signIn } from "../lib/auth";
import { api, convex, deviceId, errorMessage, type Device } from "../lib/convex";
import { useConvexQuery } from "../lib/hooks";
import { relativeTime } from "../lib/media";
import { useStore } from "../lib/store";
import { toast } from "../lib/toast";
import { Modal, Notice, PlatformIcon, platformLabel } from "./ui";

/** Sends a title to another signed-in device ("Play On"). */
export function PlayOnDeviceModal({ title, url, onClose }: { title: string; url: string; onClose: () => void }) {
  const user = useStore(session)?.user;
  const devices = useConvexQuery(api.devices.list, user ? {} : null, true);
  const [sending, setSending] = useState<string | null>(null);
  const others = (devices.data ?? []).filter((d: Device) => d.deviceId !== deviceId());

  const send = async (device: Device) => {
    setSending(device.deviceId);
    try {
      await convex.mutation(api.play.send, { targetDeviceId: device.deviceId, fromDeviceId: deviceId(), title, url });
      toast(`Sent to ${device.name}.`, "success");
      onClose();
    } catch (error) {
      toast(errorMessage(error), "error");
    } finally {
      setSending(null);
    }
  };

  return (
    <Modal title="Play on another device" onClose={onClose}>
      {!user ? (
        <div className="stack">
          <p className="muted">Sign in to send titles to Streamy on your Mac, iPhone or iPad.</p>
          <div className="modal-actions">
            <button className="btn primary" onClick={() => signIn()}>
              Sign in with Google
            </button>
          </div>
        </div>
      ) : devices.error ? (
        <Notice tone="error">{devices.error}</Notice>
      ) : !devices.data ? (
        <div className="row">
          <span className="spinner" /> Loading your devices…
        </div>
      ) : others.length === 0 ? (
        <div className="stack">
          <p className="muted">No other devices are signed in yet. Sign in to Streamy on your Mac, iPhone or iPad with the same Google account.</p>
        </div>
      ) : (
        <div>
          {others.map((device) => (
            <div className="device" key={device.deviceId}>
              <span className="ico">
                <PlatformIcon platform={device.platform} size={19} />
              </span>
              <span className="info">
                <b>{device.name}</b>
                <span>
                  {platformLabel(device.platform)} · seen {relativeTime(device.lastSeen)}
                </span>
              </span>
              <button className="btn sm primary" disabled={!!sending} onClick={() => send(device)}>
                {sending === device.deviceId ? <span className="spinner" /> : <Send />}
                Play
              </button>
            </div>
          ))}
        </div>
      )}
      <div className="modal-actions">
        <button className="btn ghost" onClick={() => openExternal(url)}>
          <ExternalLink />
          Open here instead
        </button>
      </div>
    </Modal>
  );
}

export function PlayOnButton({ title, url, compact }: { title: string; url: string; compact?: boolean }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button className={`btn ${compact ? "sm icon" : ""}`} onClick={() => setOpen(true)} aria-label="Play on another device" title="Play on another device">
        <MonitorSmartphone />
        {!compact && "Play on…"}
      </button>
      {open && <PlayOnDeviceModal title={title} url={url} onClose={() => setOpen(false)} />}
    </>
  );
}
