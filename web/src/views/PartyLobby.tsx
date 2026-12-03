import { useCallback, useEffect, useState } from "react";
import { ArrowUpCircle, CheckCircle2, Clapperboard, Link2, LogIn, PartyPopper, Puzzle, Users } from "lucide-react";
import { Notice, ServiceBadge, Switch } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { api } from "../lib/convex";
import { LATEST_EXTENSION_VERSION, extensionVersion, isExtensionOutdated } from "../lib/extension";
import { useConvexQuery, useDebounced, useTitle } from "../lib/hooks";
import { detectMedia, formatClock, normalizeURL } from "../lib/media";
import { createParty, errorMessage, newPeerId, normalizeCode } from "../lib/party";
import { displayName } from "../lib/prefs";
import { navigate, useLocation } from "../lib/router";
import { useStore } from "../lib/store";
import { ExtensionInstallModal } from "../party/ExtensionInstallModal";

/** Title and thumbnail for a YouTube link (oEmbed allows cross-origin requests). */
async function youtubeInfo(url: string): Promise<{ title?: string; thumbnail?: string }> {
  try {
    const response = await fetch(`https://www.youtube.com/oembed?format=json&url=${encodeURIComponent(url)}`);
    if (!response.ok) return {};
    const body = (await response.json()) as { title?: string; thumbnail_url?: string };
    return { title: body.title, thumbnail: body.thumbnail_url };
  } catch {
    return {};
  }
}

export function PartyLobby() {
  useTitle("Watch Party");
  const { search } = useLocation();
  const user = useStore(session)?.user;
  const savedName = useStore(displayName);
  const [name, setName] = useState(savedName || user?.name || "");
  const [url, setUrl] = useState(search.get("url") ?? "");
  const [title, setTitle] = useState(search.get("title") ?? "");
  const [poster, setPoster] = useState(search.get("poster") ?? "");
  const [allowControl, setAllowControl] = useState(true);
  const [creating, setCreating] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [code, setCode] = useState("");
  const [pendingAction, setPendingAction] = useState<"create" | "join" | "manual" | null>(null);
  const extVersion = useStore(extensionVersion);
  const startAt = Number(search.get("t") ?? 0) || 0;

  const mediaUrl = normalizeURL(url);
  const media = mediaUrl ? detectMedia(mediaUrl) : null;
  const debouncedUrl = useDebounced(mediaUrl, 400);
  const cleanCode = normalizeCode(code);
  const debouncedCode = useDebounced(cleanCode, 350);
  const preview = useConvexQuery(api.watchParty.preview, debouncedCode.length === 6 ? { code: debouncedCode } : null, true);

  useEffect(() => {
    if (!name && user?.name) setName(user.name);
  }, [user?.name, name]);

  // Fill in a YouTube video's title and thumbnail.
  useEffect(() => {
    if (!debouncedUrl || detectMedia(debouncedUrl).kind !== "youtube") return;
    let alive = true;
    void youtubeInfo(debouncedUrl).then((info) => {
      if (!alive) return;
      if (info.title) setTitle((t) => t || info.title!);
      if (info.thumbnail) setPoster((p) => p || info.thumbnail!);
    });
    return () => {
      alive = false;
    };
  }, [debouncedUrl]);

  const runCreate = useCallback(async () => {
    if (!mediaUrl || !name.trim()) return;
    setCreating(true);
    setError(null);
    displayName.set(name.trim());
    try {
      const service = media?.kind === "service" ? media.service.id : media?.kind === "youtube" ? "youtube" : undefined;
      const result = await createParty({
        peerId: newPeerId(),
        displayName: name.trim(),
        title: title.trim() || (media?.kind === "service" ? media.service.name : "Watch party"),
        mediaUrl,
        service,
        posterUrl: poster || undefined,
        positionSec: startAt,
        isPlaying: false,
        allowParticipantControl: allowControl,
      });
      navigate(`/party/${result.code}`);
    } catch (e) {
      setError(errorMessage(e));
      setCreating(false);
    }
  }, [mediaUrl, name, media, title, poster, startAt, allowControl]);

  const runJoin = useCallback(() => {
    if (!cleanCode) return;
    if (name.trim()) displayName.set(name.trim());
    navigate(`/party/${cleanCode}`);
  }, [cleanCode, name]);

  const create = async (event: React.FormEvent) => {
    event.preventDefault();
    if (!mediaUrl || !name.trim()) return;
    if (!extVersion) {
      setPendingAction("create");
      return;
    }
    await runCreate();
  };

  const joinSubmit = (event: React.FormEvent) => {
    event.preventDefault();
    if (!cleanCode) return;
    if (!extVersion) {
      setPendingAction("join");
      return;
    }
    runJoin();
  };

  const continuePending = useCallback(() => {
    const action = pendingAction;
    setPendingAction(null);
    if (!extVersion) {
      try {
        sessionStorage.setItem("streamy.ext.skipped", "1");
      } catch {
        /* ignore */
      }
    }
    if (action === "create") void runCreate();
    else if (action === "join") runJoin();
  }, [pendingAction, extVersion, runCreate, runJoin]);

  const mediaHint =
    media?.kind === "youtube"
      ? "YouTube — plays here in sync for everyone."
      : media?.kind === "video"
        ? "Video file — plays here in sync for everyone."
        : media?.kind === "service"
          ? `${media.service.name} — syncs automatically on Mac and in browsers with the Streamy Sync extension.`
          : media?.kind === "link"
            ? "Any other page — everyone opens it and follows a shared clock."
            : null;

  const previewParty = preview.data as { title?: string; hostName?: string; memberCount?: number; service?: string; status?: string } | null | undefined;

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Watch Party</h1>
          <p>Paste a YouTube link, a video file or a streaming title, then share the code. Play, pause and seek stay in step across web and Mac.</p>
        </div>
        {extVersion && isExtensionOutdated(extVersion) ? (
          <button type="button" className="btn accent sm" onClick={() => setPendingAction("manual")}>
            <ArrowUpCircle />
            Update extension (v{extVersion} → v{LATEST_EXTENSION_VERSION})
          </button>
        ) : extVersion ? (
          <span className="btn sm" style={{ pointerEvents: "none", color: "var(--green)" }}>
            <CheckCircle2 />
            Sync extension v{extVersion}
          </span>
        ) : (
          <button type="button" className="btn sm" onClick={() => setPendingAction("manual")}>
            <Puzzle />
            Install sync extension
          </button>
        )}
      </div>

      <div className="lobby">
        <form className="panel" onSubmit={create} aria-labelledby="create-title">
          <div className="panel-title" id="create-title">
            <Clapperboard />
            Start a party
          </div>
          <div className="stack">
            <label className="field">
              <span>What are you watching?</span>
              <div className="input-wrap">
                <Link2 />
                <input className="input" value={url} onChange={(e) => setUrl(e.target.value)} placeholder="https://youtu.be/… or a Netflix, Prime Video, .mp4 link" required autoFocus={!url} spellCheck={false} />
              </div>
              {mediaHint && (
                <small className="row" style={{ gap: 8 }}>
                  {media?.kind === "service" && <ServiceBadge service={media.service.id} size={16} />}
                  {media?.kind === "youtube" && <ServiceBadge service="youtube" size={16} />}
                  {mediaHint}
                </small>
              )}
              {url && !mediaUrl && <small style={{ color: "var(--red)" }}>Enter a full link starting with https://</small>}
            </label>
            <label className="field">
              <span>Title</span>
              <input className="input" value={title} onChange={(e) => setTitle(e.target.value)} placeholder="Shown to everyone in the party" maxLength={140} />
            </label>
            <label className="field">
              <span>Your name</span>
              <input className="input" value={name} onChange={(e) => setName(e.target.value)} placeholder="How friends see you" maxLength={40} required />
            </label>
            <div className="setting" style={{ borderTop: 0, padding: "4px 0" }}>
              <div className="label">
                <b>Everyone can control playback</b>
                <span>Turn off so only you can play, pause and seek.</span>
              </div>
              <Switch checked={allowControl} onChange={setAllowControl} label="Everyone can control playback" />
            </div>
            {startAt > 0 && <small className="muted">Starts at {formatClock(startAt)}, where you left off.</small>}
            {error && <Notice tone="error">{error}</Notice>}
            {user ? (
              <button className="btn accent lg" disabled={!mediaUrl || !name.trim() || creating}>
                {creating ? <span className="spinner" /> : <PartyPopper />}
                {creating ? "Starting…" : "Start party"}
              </button>
            ) : (
              <>
                <button type="button" className="btn accent lg" onClick={() => signIn(location.pathname + location.search)}>
                  <LogIn />
                  Sign in with Google to start
                </button>
                <p className="muted" style={{ fontSize: "0.8rem" }}>
                  Watch parties use your Streamy account, so friends see who’s who. Your link and title stay filled in.
                </p>
              </>
            )}
          </div>
        </form>

        <div className="stack" style={{ gap: 18 }}>
          <form
            className="panel"
            aria-labelledby="join-title"
            onSubmit={joinSubmit}
          >
            <div className="panel-title" id="join-title">
              <Users />
              Join a party
            </div>
            <div className="stack">
              <div className="join-row">
                <input className="input" value={code} onChange={(e) => setCode(e.target.value)} placeholder="ROOM CODE" aria-label="Room code or invite link" autoComplete="off" spellCheck={false} />
                <button className="btn primary" disabled={!cleanCode}>
                  Join
                </button>
              </div>
              {debouncedCode.length === 6 && preview.data !== undefined && (
                previewParty && previewParty.status !== "ended" ? (
                  <Notice>
                    <b>{previewParty.title ?? "Watch party"}</b>
                    {previewParty.hostName ? ` · hosted by ${previewParty.hostName}` : ""}
                    {previewParty.memberCount ? ` · ${previewParty.memberCount} watching` : ""}
                  </Notice>
                ) : (
                  <Notice tone="error">No live party with code {debouncedCode}.</Notice>
                )
              )}
              {preview.error && <Notice tone="error">{preview.error}</Notice>}
            </div>
          </form>

          <section className="panel" aria-labelledby="how-title">
            <div className="panel-title" id="how-title">
              How it works
            </div>
            <div className="how">
              <ol>
                <li>
                  <div>
                    <b>YouTube and video files play right here</b>
                    <span>Streamy runs the player and keeps everyone within a second of each other.</span>
                  </div>
                </li>
                <li style={{ marginTop: 14 }}>
                  <div>
                    <b>Netflix, Prime Video and other services</b>
                    <span>Each person plays on their own account. The Mac app syncs natively; on the web, install the Streamy Sync extension to control playback automatically.</span>
                  </div>
                </li>
                <li style={{ marginTop: 14 }}>
                  <div>
                    <b>Talk and react</b>
                    <span>Chat, quick reactions and voice work across web and Mac.</span>
                  </div>
                </li>
              </ol>
            </div>
          </section>
        </div>
      </div>

      <ExtensionInstallModal
        open={pendingAction !== null}
        actionLabel={pendingAction === "create" ? "Start party" : pendingAction === "join" ? "Join party" : "Continue"}
        onClose={() => setPendingAction(null)}
        onContinue={continuePending}
      />
    </>
  );
}
