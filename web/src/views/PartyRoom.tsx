import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ArrowLeft, Check, Copy, Crown, Film, LogIn, LogOut, Pencil, Play, Power, Share2, Smartphone, Unplug } from "lucide-react";
import { Empty, Modal, Notice, Switch } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { DEFAULT_ICE_SERVERS } from "../lib/config";
import { api, client } from "../lib/client";
import { ExtensionBridge, extensionVersion, isExtensionOutdated, type ExtensionBridgeStatus, type OverlayAction } from "../lib/extension";
import { useLiveQuery, useLatest, useTicker, useTitle } from "../lib/hooks";
import { detectMedia, formatClock, normalizeURL } from "../lib/media";
import {
  PlaybackSync,
  ServerClock,
  appLink,
  errorMessage,
  fetchIceServers,
  inviteLink,
  isHost as computeIsHost,
  joinParty,
  partyPeerId,
  playbackOf,
  rememberPeer,
  type ChatMessage,
  type Member,
  type PartyState,
  type PlayerAdapter,
  type Signal,
} from "../lib/party";
import { displayName } from "../lib/prefs";
import { Link, navigate, useParams } from "../lib/router";
import { serviceForURL } from "../lib/services";
import { useStore } from "../lib/store";
import { recordHistory } from "../lib/sync";
import { toast } from "../lib/toast";
import { VoiceMesh, type VoiceSnapshot } from "../lib/voice";
import { ExtensionInstallModal } from "../party/ExtensionInstallModal";
import { Chat, Companion, Participants, VoicePanel } from "../party/panels";
import { VideoPlayer, YouTubePlayer } from "../party/players";

export function PartyRoom() {
  const code = (useParams().code ?? "").toUpperCase();
  const user = useStore(session)?.user;
  const savedName = useStore(displayName);
  const [name, setName] = useState(savedName || user?.name || "");
  const [ready, setReady] = useState(() => partyPeerId(code).joined || !!(savedName || user?.name));

  if (!user) return <SignInGate code={code} />;
  if (!ready) {
    return (
      <NameGate
        code={code}
        name={name}
        setName={setName}
        onContinue={() => {
          displayName.set(name.trim());
          setReady(true);
        }}
      />
    );
  }
  return <Room key={code} code={code} name={(savedName || user?.name || name).trim() || "Guest"} />;
}

function SignInGate({ code }: { code: string }) {
  useTitle(`Join ${code}`);
  const [busy, setBusy] = useState(false);
  return (
    <div className="center-screen">
      <div className="panel" style={{ width: "min(440px, 100%)", textAlign: "left" }}>
        <span className="eyebrow">Watch party · {code}</span>
        <h1 style={{ fontSize: "1.7rem", margin: "8px 0 6px" }}>Sign in to join</h1>
        <p className="muted" style={{ marginBottom: 16 }}>
          Watch parties use your Streamy account so friends know it’s you. It takes one click with Google.
        </p>
        <div className="stack">
          <button
            className="btn accent lg"
            disabled={busy}
            onClick={() => {
              setBusy(true);
              signIn(`/party/${code}`).catch((error) => {
                setBusy(false);
                toast(error.message, "error");
              });
            }}
          >
            {busy ? <span className="spinner" /> : <LogIn />}
            Sign in with Google
          </button>
          <a className="btn ghost" href={appLink(code)}>
            <Smartphone />
            Open in the Streamy app instead
          </a>
        </div>
      </div>
    </div>
  );
}

function NameGate({ code, name, setName, onContinue }: { code: string; name: string; setName: (v: string) => void; onContinue: () => void }) {
  useTitle(`Join ${code}`);
  const preview = useLiveQuery(api.watchParty.preview, { code }, true);
  const party = preview.data as { title?: string; hostName?: string } | null | undefined;
  return (
    <div className="center-screen">
      <form
        className="panel"
        style={{ width: "min(440px, 100%)", textAlign: "left" }}
        onSubmit={(e) => {
          e.preventDefault();
          if (name.trim()) onContinue();
        }}
      >
        <span className="eyebrow">Watch party · {code}</span>
        <h1 style={{ fontSize: "1.7rem", margin: "8px 0 6px" }}>{party?.title ?? "Join the party"}</h1>
        <p className="muted" style={{ marginBottom: 16 }}>
          {party?.hostName ? `${party.hostName} invited you. ` : ""}Pick the name everyone will see.
        </p>
        <div className="stack">
          <input className="input" value={name} onChange={(e) => setName(e.target.value)} placeholder="Your name" maxLength={40} autoFocus required aria-label="Your name" />
          <button className="btn accent lg" disabled={!name.trim()}>
            Join party
          </button>
          <a className="btn ghost" href={appLink(code)}>
            <Smartphone />
            Open in the Streamy app instead
          </a>
        </div>
      </form>
    </div>
  );
}

const ENDED = /not found|no longer active|no (such|live) party|ended|expired/i;

function Room({ code, name }: { code: string; name: string }) {
  const user = useStore(session)?.user;
  const initial = useMemo(() => partyPeerId(code), [code]);
  const [peerId, setPeerId] = useState(initial.peerId);
  const [joined, setJoined] = useState(initial.joined);
  const [joinError, setJoinError] = useState<string | null>(null);
  const [ended, setEnded] = useState(false);
  const rejoining = useRef(false);

  // MARK: Joining
  const join = useCallback(async () => {
    try {
      const result = await joinParty(code, peerId, name);
      if (result.peerId && result.peerId !== peerId) setPeerId(result.peerId);
      setJoined(true);
      setJoinError(null);
    } catch (error) {
      const message = errorMessage(error);
      if (ENDED.test(message)) setEnded(true);
      else setJoinError(message);
    }
  }, [code, peerId, name]);

  useEffect(() => {
    // Always re-run join on mount (including after browser refresh) so stale voice presence is reset while keeping peerId & host role.
    void join();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const stateQuery = useLiveQuery(api.watchParty.state, joined && !ended ? { code, peerId } : null, true);
  const state = stateQuery.data as PartyState | null | undefined;
  const messagesQuery = useLiveQuery(api.watchParty.messages, joined && !ended ? { code, peerId } : null, true);
  const signalsQuery = useLiveQuery(api.watchParty.signals, joined && !ended ? { code, peerId } : null, true);

  useEffect(() => {
    if (stateQuery.error && ENDED.test(stateQuery.error)) setEnded(true);
    if (state?.party && (state.party.endedAt || state.party.ended || state.party.status === "ended")) setEnded(true);
  }, [stateQuery.error, state]);

  // Dropped from the room (e.g. after the computer slept): join again. A party that's gone fails the join and ends.
  useEffect(() => {
    if (state === undefined || ended || rejoining.current) return;
    if (state === null || !state.members.some((m) => m.peerId === peerId)) {
      rejoining.current = true;
      void join().finally(() => setTimeout(() => (rejoining.current = false), 5000));
    }
  }, [state, peerId, ended, join]);

  // MARK: Clock + sync engine
  const clock = useRef(new ServerClock()).current;
  const amHost = computeIsHost(state ?? null, peerId);
  const canControl = amHost || !!state?.party.allowParticipantControl;
  const canControlRef = useLatest(canControl);
  const stateRef = useLatest(state);
  const adapterRef = useRef<PlayerAdapter | null>(null);
  const sync = useMemo(
    () =>
      new PlaybackSync(clock, {
        canControl: () => canControlRef.current,
        send: (next) => {
          const baseVersion = stateRef.current?.party.stateVersion;
          void client
            .callFast(api.watchParty.syncPlayback, {
              code,
              peerId,
              baseVersion,
              ...next,
              clientUpdatedAt: Math.round(Date.now() + clock.offset),
            })
            .catch((error) => toast(errorMessage(error), "error"));
        },
        denied: () => toast("Only the host can control playback in this party.", "info"),
      }),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [code, peerId],
  );
  useEffect(() => () => sync.destroy(), [sync]);
  const needsGesture = useStore(sync.needsGesture);

  useEffect(() => {
    if (!state) return;
    clock.sample(state.serverNow);
    // Compare peers, not accounts: the same account on the Mac and here must still follow each other.
    sync.update(playbackOf(state.party), state.party.updatedByPeerId === peerId);
  }, [state, clock, sync, peerId]);

  const mediaUrl = state?.party.mediaUrl ?? "";
  const media = useMemo(() => (mediaUrl ? detectMedia(mediaUrl) : null), [mediaUrl]);
  const [playerError, setPlayerError] = useState<string | null>(null);
  useEffect(() => setPlayerError(null), [mediaUrl]);

  const extVersion = useStore(extensionVersion);
  const [showExtModal, setShowExtModal] = useState(() => {
    if (extensionVersion.get()) return false;
    try {
      return sessionStorage.getItem("streamy.ext.skipped") !== "1";
    } catch {
      return true;
    }
  });
  const [extStatus, setExtStatus] = useState<ExtensionBridgeStatus>({ attached: false, hasVideo: false });
  const extBridgeRef = useRef<ExtensionBridge | null>(null);

  const onReady = useCallback(
    (adapter: PlayerAdapter | null) => {
      adapterRef.current = adapter;
      sync.attach(adapter);
    },
    [sync],
  );
  const onLocal = useCallback((event: Parameters<PlaybackSync["local"]>[0]) => sync.local(event), [sync]);

  const onOverlayActionRef = useRef<(action: OverlayAction) => void>(() => {});
  const usesExtensionBridge = !!(extVersion && media && (media.kind === "service" || media.kind === "link"));
  useEffect(() => {
    if (!usesExtensionBridge || !joined || ended || !mediaUrl) {
      extBridgeRef.current?.destroy();
      extBridgeRef.current = null;
      setExtStatus({ attached: false, hasVideo: false });
      return;
    }
    const bridge = new ExtensionBridge(code, mediaUrl, onLocal, onReady, (a) => onOverlayActionRef.current(a));
    extBridgeRef.current = bridge;
    const unsub = bridge.status.subscribe(() => setExtStatus(bridge.status.get()));
    setExtStatus(bridge.status.get());
    return () => {
      unsub();
      bridge.destroy();
      if (extBridgeRef.current === bridge) extBridgeRef.current = null;
    };
  }, [usesExtensionBridge, joined, ended, code, mediaUrl, onLocal, onReady]);

  // MARK: Heartbeat + leaving
  useEffect(() => {
    if (!joined || ended) return;
    const beat = () => {
      const adapter = adapterRef.current;
      const reportedPositionSec = adapter ? adapter.currentTime() : sync.target();
      const reportedPlaying = adapter ? !adapter.paused() : (sync.authority()?.isPlaying ?? false);
      void client.mutation(api.watchParty.heartbeat, { code, peerId, reportedPositionSec, reportedPlaying }).catch(() => {});
    };
    beat();
    const id = setInterval(beat, 5000);
    return () => clearInterval(id);
  }, [joined, ended, code, peerId, sync]);

  // Closing or refreshing the tab doesn't leave: the server drops members whose heartbeat stops (about 2 minutes), so a
  // refresh or an iOS tab switch keeps the party and the host role. Only the Leave button leaves on purpose.

  const leave = async () => {
    voiceJoining.current = false;
    voiceRef.current?.leave();
    try {
      await client.mutation(api.watchParty.leave, { code, peerId });
    } catch {
      /* already gone */
    }
    rememberPeer(code, peerId, false);
    navigate("/party");
  };

  // Leaving the page through in-app navigation.
  useEffect(
    () => () => {
      if (location.pathname.toUpperCase() !== `/PARTY/${code}`) {
        void client.mutation(api.watchParty.leave, { code, peerId }).catch(() => {});
        rememberPeer(code, peerId, false);
      }
    },
    [code, peerId],
  );

  // MARK: YouTube history (synced to the apps)
  useEffect(() => {
    if (!user || media?.kind !== "youtube" || !state) return;
    const save = () => {
      const adapter = adapterRef.current;
      if (!adapter || adapter.currentTime() < 30) return;
      recordHistory({
        service: "youtube",
        url: `https://www.youtube.com/watch?v=${media.videoId}`,
        title: state.party.title,
        artwork: `https://i.ytimg.com/vi/${media.videoId}/hqdefault.jpg`,
        position: adapter.currentTime(),
        duration: adapter.duration(),
      });
    };
    const id = setInterval(() => adapterRef.current && !adapterRef.current.paused() && save(), 60_000);
    return () => {
      clearInterval(id);
      save();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user?.id, media?.kind === "youtube" ? media.videoId : null]);

  // MARK: Voice
  const [voice, setVoice] = useState<VoiceSnapshot>({ joined: false, joining: false, muted: false, deafened: false, speaking: false, peers: {} });
  const voiceRef = useRef<VoiceMesh | null>(null);
  const voiceJoining = useRef(false);
  const voiceJoinSeq = useRef(0);
  const mesh = useCallback(() => {
    voiceRef.current ??= new VoiceMesh(
      peerId,
      (toPeerId, kind, payload) => client.mutation(api.watchParty.sendSignal, { code, fromPeerId: peerId, toPeerId, kind, payload }),
      setVoice,
      DEFAULT_ICE_SERVERS,
    );
    return voiceRef.current;
  }, [code, peerId]);

  useEffect(() => {
    return () => {
      voiceJoinSeq.current++;
      voiceJoining.current = false;
      voicePresenceConfirmed.current = false;
      voiceRef.current?.destroy();
    };
  }, []);

  // The party ended or this member was dropped: release the microphone right away.
  const partyGone = ended || state === null || state?.party.status === "ended";
  useEffect(() => {
    if (!partyGone) return;
    voiceJoinSeq.current++;
    voiceJoining.current = false;
    voicePresenceConfirmed.current = false;
    const current = voiceRef.current;
    if (current && (current.state.joined || current.state.joining)) current.leave();
  }, [partyGone]);

  const voicePeers = (state?.members ?? []).filter((m) => m.voiceJoined && m.peerId !== peerId).map((m) => m.peerId);
  const voicePresenceConfirmed = useRef(false);
  const voicePeersRef = useRef<string[]>(voicePeers);
  voicePeersRef.current = voicePeers;
  const voicePeerKey = voicePeers.sort().join(",");
  useEffect(() => {
    if (!voice.joined || !voicePresenceConfirmed.current) return;
    voiceRef.current?.setPeers(voicePeerKey ? voicePeerKey.split(",") : []);
  }, [voicePeerKey, voice.joined]);

  // Signals are only taken (and acknowledged) while voice is joined or starting; until then they wait on the server.
  const voiceActive = voice.joined || voice.joining;
  const handled = useRef(new Set<string>());
  useEffect(() => {
    const current = voiceRef.current;
    if (!voiceActive || !current?.accepting) return;
    const list = (signalsQuery.data ?? []) as Signal[];
    const fresh = list.filter((s) => !handled.current.has(s.id));
    if (!fresh.length) return;
    for (const signal of fresh) {
      handled.current.add(signal.id);
      current.handleSignal(signal);
    }
    void client.mutation(api.watchParty.ackSignals, { code, peerId, signalIds: fresh.map((s) => s.id) }).catch(() => {});
  }, [signalsQuery.data, code, peerId, voiceActive]);

  const setVoiceState = (voiceJoined: boolean, voiceMuted: boolean) =>
    client.mutation(api.watchParty.setVoiceState, { code, peerId, voiceJoined, voiceMuted });

  const joinVoice = async () => {
    if (voiceJoining.current || partyGone) return;
    const seq = ++voiceJoinSeq.current;
    voiceJoining.current = true;
    voicePresenceConfirmed.current = false;
    try {
      const mesh_ = mesh();
      const iceServers = await fetchIceServers();
      // Left, unmounted, or the party ended while the ICE servers loaded.
      if (seq !== voiceJoinSeq.current || !voiceJoining.current) return;
      const joinedVoice = await mesh_.join(iceServers);
      // If superseded by a newer leave/rejoin attempt, do NOT touch the shared mesh or backend presence.
      if (!joinedVoice || seq !== voiceJoinSeq.current) {
        return;
      }
      // Publish and confirm backend voice presence BEFORE starting peer offers so signals are never rejected.
      try {
        await setVoiceState(true, mesh_.state.muted);
      } catch (error) {
        if (seq === voiceJoinSeq.current) {
          mesh_.leave();
          toast(errorMessage(error), "error");
        }
        return;
      }
      if (seq !== voiceJoinSeq.current) {
        // A newer leave or rejoin already owns the mesh and presence; leave it untouched.
        return;
      }
      voicePresenceConfirmed.current = true;
      mesh_.setPeers(voicePeersRef.current);
    } catch {
      /* the panel shows the error */
    } finally {
      if (seq === voiceJoinSeq.current) voiceJoining.current = false;
    }
  };
  const leaveVoice = () => {
    voiceJoinSeq.current++;
    voiceJoining.current = false;
    voicePresenceConfirmed.current = false;
    voiceRef.current?.leave();
    void setVoiceState(false, false).catch((error) => toast(errorMessage(error), "error"));
  };
  const muteVoice = (muted: boolean) => {
    voiceRef.current?.setMuted(muted);
    void setVoiceState(true, muted).catch((error) => toast(errorMessage(error), "error"));
  };

  useEffect(() => {
    const onUnload = () => voiceRef.current?.leave();
    window.addEventListener("beforeunload", onUnload);
    return () => window.removeEventListener("beforeunload", onUnload);
  }, []);

  // MARK: Chat + floating reactions
  const messages = ((messagesQuery.data ?? []) as ChatMessage[]).slice().sort((a, b) => a.createdAt - b.createdAt);
  const [floats, setFloats] = useState<{ id: string; emoji: string; left: number }[]>([]);
  const seenMessages = useRef<Set<string> | null>(null);
  useEffect(() => {
    if (!messagesQuery.data) return;
    if (!seenMessages.current) {
      seenMessages.current = new Set(messages.map((m) => m.id));
      return;
    }
    for (const m of messages) {
      if (seenMessages.current.has(m.id)) continue;
      seenMessages.current.add(m.id);
      if (m.kind === "reaction") {
        const item = { id: m.id, emoji: m.body, left: 10 + Math.random() * 80 };
        setFloats((prev) => [...prev.slice(-12), item]);
        setTimeout(() => setFloats((prev) => prev.filter((f) => f.id !== item.id)), 2700);
      }
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [messagesQuery.data]);
  const [chatError, setChatError] = useState<string | undefined>();
  const sendMessage = async (body: string, kind = "chat") => {
    try {
      await client.mutation(api.watchParty.sendMessage, { code, peerId, body, kind });
      setChatError(undefined);
    } catch (error) {
      setChatError(errorMessage(error));
      throw error;
    }
  };

  onOverlayActionRef.current = (act) => {
    if (act.action === "toggle_play") {
      const playing = sync.authority()?.isPlaying ?? state?.party.isPlaying ?? false;
      sync.control({ isPlaying: !playing, positionSec: sync.target() });
    } else if (act.action === "seek_rel") {
      sync.control({ positionSec: Math.max(0, sync.target() + act.delta) });
    } else if (act.action === "send_chat") {
      const text = act.body.trim();
      if (text) void sendMessage(text, "chat").catch(() => {});
    } else if (act.action === "send_reaction") {
      if (act.emoji) void sendMessage(act.emoji, "reaction").catch(() => {});
    } else if (act.action === "voice_join") {
      void joinVoice();
    } else if (act.action === "voice_leave") {
      leaveVoice();
    } else if (act.action === "voice_mute") {
      muteVoice(act.muted);
    } else if (act.action === "voice_deafen") {
      voiceRef.current?.setDeafened(act.deafened);
    }
  };

  useEffect(() => {
    if (!extBridgeRef.current || !state) return;
    const voiceCount = state.members.filter((m) => m.voiceJoined).length;
    extBridgeRef.current.sendOverlayState({
      code,
      title: state.party.title || "Watch Party",
      isPlaying: sync.authority()?.isPlaying ?? state.party.isPlaying,
      canControl,
      memberCount: state.members.length,
      voiceCount,
      voice: {
        joined: voice.joined,
        joining: voice.joining,
        muted: voice.muted,
        deafened: voice.deafened,
      },
      messages: messages.slice(-40).map((m) => ({
        id: m.id,
        sender: m.displayName,
        body: m.body,
        kind: m.kind,
        createdAt: m.createdAt,
      })),
    });
  }, [state, messages, voice, canControl, code, sync, extStatus.attached]);

  // MARK: Host controls
  const [changing, setChanging] = useState(false);
  const [confirmEnd, setConfirmEnd] = useState(false);
  const setAllowControl = (allow: boolean) =>
    client
      .mutation(api.watchParty.updateSettings, { code, peerId, allowParticipantControl: allow })
      .catch((error) => toast(errorMessage(error), "error"));
  const makeHost = (member: Member) =>
    client
      .mutation(api.watchParty.updateSettings, { code, peerId, newHostPeerId: member.peerId })
      .then(() => toast(`${member.displayName} is now the host.`, "success"))
      .catch((error) => toast(errorMessage(error), "error"));
  const endParty = async () => {
    try {
      voiceJoining.current = false;
      voiceRef.current?.leave();
      await client.mutation(api.watchParty.end, { code, peerId });
      rememberPeer(code, peerId, false);
      toast("Party ended for everyone.");
      navigate("/party");
    } catch (error) {
      toast(errorMessage(error), "error");
    }
  };

  const [copied, setCopied] = useState<"code" | "link" | null>(null);
  const copy = async (what: "code" | "link") => {
    const text = what === "code" ? code : inviteLink(code);
    try {
      if (what === "link" && navigator.share && /Mobi|iPhone|Android/.test(navigator.userAgent)) {
        await navigator.share({ title: state?.party.title ?? "Watch party", text: "Watch with me on Streamy", url: text });
        return;
      }
      await navigator.clipboard.writeText(text);
      setCopied(what);
      setTimeout(() => setCopied(null), 1600);
    } catch {
      toast(text);
    }
  };

  useTitle(state?.party.title ? `${state.party.title} · Party` : `Party ${code}`);

  // MARK: Render
  if (ended) {
    return (
      <div className="center-screen">
        <Empty
          icon={<Unplug />}
          title="This party has ended"
          action={
            <Link to="/party" className="btn primary">
              Start a new party
            </Link>
          }
        >
          The host ended it, or the code {code} isn’t live anymore.
        </Empty>
      </div>
    );
  }
  if (joinError) {
    return (
      <div className="center-screen">
        <Empty
          icon={<Unplug />}
          title="Couldn’t join this party"
          action={
            <div className="row">
              <button className="btn primary" onClick={() => void join()}>
                Try again
              </button>
              <Link to="/party" className="btn ghost">
                Back to lobby
              </Link>
            </div>
          }
        >
          {joinError}
        </Empty>
      </div>
    );
  }
  if (!state) {
    return (
      <div className="center-screen">
        <div className="stack" style={{ justifyItems: "center" }}>
          <span className="spinner" />
          <p className="muted">Joining party {code}…</p>
          {stateQuery.error && <Notice tone="error">{stateQuery.error}</Notice>}
        </div>
      </div>
    );
  }

  const party = state.party;
  const drift = sync.drift();

  return (
    <>
      <div className="party-top">
        <Link to="/party" className="btn ghost icon" aria-label="Back to Watch Party">
          <ArrowLeft />
        </Link>
        <h1 title={party.title}>{party.title || "Watch party"}</h1>
        <div className="slate" aria-label={`Room code ${code}`}>
          <span className="k">ROOM</span>
          <span className="v">{code}</span>
          <button onClick={() => copy("code")} aria-label="Copy room code" title="Copy code">
            {copied === "code" ? <Check /> : <Copy />}
          </button>
        </div>
        <button className="btn" onClick={() => copy("link")}>
          {copied === "link" ? <Check /> : <Share2 />}
          {copied === "link" ? "Copied" : "Invite"}
        </button>
        {canControl && (
          <button className="btn icon" onClick={() => setChanging(true)} aria-label="Change what’s playing" title="Change what’s playing">
            <Pencil />
          </button>
        )}
        {amHost ? (
          <button className="btn danger" onClick={() => setConfirmEnd(true)}>
            <Power />
            End
          </button>
        ) : (
          <button className="btn" onClick={leave}>
            <LogOut />
            Leave
          </button>
        )}
      </div>

      <div className="party-layout">
        <div className="stack" style={{ gap: 16 }}>
          {media && (media.kind === "youtube" || media.kind === "video") && !playerError ? (
            <div className="stage">
              {media.kind === "youtube" ? (
                <YouTubePlayer key={media.videoId} videoId={media.videoId} onReady={onReady} onLocal={onLocal} onError={setPlayerError} />
              ) : (
                <VideoPlayer key={media.url} url={media.url} hls={media.hls} onReady={onReady} onLocal={onLocal} onError={setPlayerError} />
              )}
              {needsGesture && (
                <div className="gesture">
                  <button className="btn primary lg" onClick={() => void sync.resume()}>
                    <Play />
                    Join playback
                  </button>
                  <p>The party is playing. Your browser needs a click before it plays with sound.</p>
                </div>
              )}
              <div className="reactions-layer" aria-hidden="true">
                {floats.map((f) => (
                  <span key={f.id} className="floating" style={{ left: `${f.left}%` }}>
                    {f.emoji}
                  </span>
                ))}
              </div>
            </div>
          ) : media ? (
            <div style={{ position: "relative" }}>
              {playerError && (
                <div style={{ marginBottom: 12 }}>
                  <Notice tone="error">{playerError} Everyone can still follow the shared clock below.</Notice>
                </div>
              )}
              <Companion
                state={state}
                media={media.kind === "service" || media.kind === "link" ? media : { kind: "link", url: media.kind === "video" ? media.url : party.mediaUrl }}
                sync={sync}
                canControl={canControl}
                code={code}
                extensionInstalled={!!extVersion}
                extensionOutdated={isExtensionOutdated(extVersion)}
                extensionStatus={extStatus}
                onOpenWithExtension={() => extBridgeRef.current?.openMedia(party.mediaUrl)}
                onInstallExtension={() => setShowExtModal(true)}
              />
              <div className="reactions-layer" aria-hidden="true">
                {floats.map((f) => (
                  <span key={f.id} className="floating" style={{ left: `${f.left}%` }}>
                    {f.emoji}
                  </span>
                ))}
              </div>
            </div>
          ) : null}

          <SyncBar
            amHost={amHost}
            canControl={canControl}
            drift={drift}
            allowControl={!!party.allowParticipantControl}
            onAllowControl={setAllowControl}
            sync={sync}
          />

          <Participants state={state} myPeerId={peerId} clock={clock} voice={voice} canManage={amHost} onMakeHost={makeHost} />
        </div>

        <div className="side">
          <VoicePanel state={state} myPeerId={peerId} voice={voice} onJoin={joinVoice} onLeave={leaveVoice} onMute={muteVoice} onDeafen={(d) => voiceRef.current?.setDeafened(d)} />
          <Chat messages={messages} myPeerId={peerId} mySubject={user?.id} myName={name} onSend={sendMessage} error={chatError} />
        </div>
      </div>

      {changing && (
        <ChangeMedia
          current={party.mediaUrl}
          currentTitle={party.title}
          onClose={() => setChanging(false)}
          onSave={async (mediaUrl, title) => {
            const detected = detectMedia(mediaUrl);
            const service = serviceForURL(mediaUrl)?.id ?? (detected.kind === "youtube" ? "youtube" : undefined);
            const posterUrl = detected.kind === "youtube" ? `https://i.ytimg.com/vi/${detected.videoId}/hqdefault.jpg` : undefined;
            // service and posterUrl always replace the old ones; undefined (a direct video) clears stale metadata.
            const res = (await client.mutation(api.watchParty.syncPlayback, {
              code,
              peerId,
              baseVersion: party.stateVersion,
              isPlaying: false,
              positionSec: 0,
              playbackRate: 1,
              title,
              mediaUrl,
              service,
              posterUrl,
            })) as { applied?: boolean } | null;
            if (res && res.applied === false) {
              throw new Error("Playback changed while saving. Try again.");
            }
            setChanging(false);
            toast("Now playing for everyone: " + title, "success");
          }}
        />
      )}
      {confirmEnd && (
        <Modal title="End the party for everyone?" onClose={() => setConfirmEnd(false)}>
          <p className="muted">Everyone in the room is disconnected, and the code stops working.</p>
          <div className="modal-actions">
            <button className="btn ghost" onClick={() => setConfirmEnd(false)}>
              Keep watching
            </button>
            <button className="btn" onClick={leave}>
              <LogOut />
              Just leave
            </button>
            <button className="btn warn" onClick={endParty}>
              <Power />
              End party
            </button>
          </div>
        </Modal>
      )}
      <ExtensionInstallModal
        open={showExtModal && (!extVersion || isExtensionOutdated(extVersion))}
        actionLabel="Continue"
        onClose={() => {
          setShowExtModal(false);
          try {
            sessionStorage.setItem("streamy.ext.skipped", "1");
          } catch {
            /* ignore */
          }
        }}
        onContinue={() => {
          setShowExtModal(false);
          try {
            sessionStorage.setItem("streamy.ext.skipped", "1");
          } catch {
            /* ignore */
          }
        }}
      />
    </>
  );
}

function SyncBar({
  amHost,
  canControl,
  drift,
  allowControl,
  onAllowControl,
  sync,
}: {
  amHost: boolean;
  canControl: boolean;
  drift: number | null;
  allowControl: boolean;
  onAllowControl: (allow: boolean) => void;
  sync: PlaybackSync;
}) {
  useTicker(1000);
  const playing = sync.authority()?.isPlaying;
  return (
    <div className="sync-bar">
      <span className={`badge ${playing ? "ok" : "warn"}`}>
        <span className={`dot ${playing ? "pulse" : ""}`} />
        {playing ? "Playing" : "Paused"}
      </span>
      <span className="mono">{formatClock(sync.target())}</span>
      {drift !== null && (
        <span className="muted mono" title="How far this player is from the shared clock">
          {Math.abs(drift) < 0.3 ? "in sync" : `${drift > 0 ? "+" : "−"}${Math.abs(drift).toFixed(1)}s`}
        </span>
      )}
      <span className="muted" style={{ display: "inline-flex", alignItems: "center", gap: 6 }}>
        {amHost ? (
          <>
            <Crown size={14} color="var(--amber)" /> You’re the host
          </>
        ) : canControl ? (
          "Everyone can control playback"
        ) : (
          "The host controls playback"
        )}
      </span>
      {amHost && (
        <label className="row" style={{ marginLeft: "auto", gap: 8, fontSize: "0.84rem" }}>
          Let everyone control
          <Switch checked={allowControl} onChange={onAllowControl} label="Let everyone control playback" />
        </label>
      )}
    </div>
  );
}

function ChangeMedia({ current, currentTitle, onClose, onSave }: { current: string; currentTitle: string; onClose: () => void; onSave: (url: string, title: string) => Promise<void> }) {
  const [url, setUrl] = useState(current);
  const [title, setTitle] = useState(currentTitle);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const clean = normalizeURL(url);
  return (
    <Modal title="Change what’s playing" onClose={onClose}>
      <form
        className="stack"
        onSubmit={async (e) => {
          e.preventDefault();
          if (!clean) return;
          setSaving(true);
          try {
            await onSave(clean, title.trim() || "Watch party");
          } catch (err) {
            setError(errorMessage(err));
            setSaving(false);
          }
        }}
      >
        <label className="field">
          <span>Link</span>
          <input className="input" value={url} onChange={(e) => setUrl(e.target.value)} placeholder="https://…" autoFocus spellCheck={false} />
        </label>
        <label className="field">
          <span>Title</span>
          <input className="input" value={title} onChange={(e) => setTitle(e.target.value)} maxLength={140} />
        </label>
        <p className="muted" style={{ fontSize: "0.84rem" }}>
          <Film size={13} style={{ verticalAlign: -2 }} /> Playback restarts from the beginning, paused, for everyone.
        </p>
        {error && <Notice tone="error">{error}</Notice>}
        <div className="modal-actions">
          <button type="button" className="btn ghost" onClick={onClose}>
            Cancel
          </button>
          <button className="btn primary" disabled={!clean || saving}>
            {saving ? <span className="spinner" /> : null}
            Play for everyone
          </button>
        </div>
      </form>
    </Modal>
  );
}
