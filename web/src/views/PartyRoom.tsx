import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ArrowLeft, Check, Copy, Crown, Download, Film, LogIn, LogOut, Pencil, Play, Power, Puzzle, RefreshCw, Share2, Smartphone, Unplug } from "lucide-react";
import { Empty, Modal, Notice, Switch } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { DEFAULT_ICE_SERVERS } from "../lib/config";
import { api, client } from "../lib/client";
import {
  EXTENSION_DOWNLOAD_URL,
  ExtensionBridge,
  LATEST_EXTENSION_VERSION,
  checkExtension,
  extensionNative,
  extensionVersion,
  isExtensionOutdated,
  type ExtensionBridgeStatus,
  type OverlayAction,
} from "../lib/extension";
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
import { uuid } from "../lib/storage";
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
/** Reactions older than this (server time) never float: they're history from a fresh load or a reconnect. */
const REACTION_FRESH_MS = 6_000;
const ACK_RETRY_MAX_MS = 10_000;
/** A voice signal that failed transiently is applied again this many times in all, this far apart, before giving up. */
const SIGNAL_MAX_ATTEMPTS = 3;
const SIGNAL_RETRY_MS = 500;
/** The host's streaming tab moved on to another episode/title of the same service: follow it after this long. */
const AUTO_ADVANCE_MS = 2_000;
/** Delays before each retry of an auto-advance whose room update failed (bounded: two retries). */
const AUTO_ADVANCE_RETRY_MS = [2_000, 4_000];
/** How often a joined voice mesh checks for peers whose negotiation is still held back. */
const VOICE_STALL_CHECK_MS = 10_000;
const HEARTBEAT_MS = 5_000;
/** Retries for re-publishing voice presence after an auto-rejoin, before giving up on voice. */
const VOICE_RESTORE_BACKOFF_MS = [1_500, 3_000];

function Room({ code, name }: { code: string; name: string }) {
  const user = useStore(session)?.user;
  const initial = useMemo(() => partyPeerId(code), [code]);
  const [peerId, setPeerId] = useState(initial.peerId);
  const [joined, setJoined] = useState(initial.joined);
  const [joinError, setJoinError] = useState<string | null>(null);
  const [ended, setEnded] = useState(false);
  const rejoining = useRef(false);
  /** Failed auto-rejoins in a row; drives the bounded retry (2s → 4s → 8s). */
  const rejoinFailures = useRef(0);
  const rejoinTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const [rejoinTick, setRejoinTick] = useState(0);
  useEffect(() => () => clearTimeout(rejoinTimer.current), []);

  // MARK: Joining
  const join = useCallback(async (): Promise<boolean> => {
    try {
      const result = await joinParty(code, peerId, name);
      if (result.peerId && result.peerId !== peerId) setPeerId(result.peerId);
      setJoined(true);
      setJoinError(null);
      // Live queries the server refused while we weren't a member: ask again now instead of waiting out the backoff.
      client.retryFailedSubscriptions();
      return true;
    } catch (error) {
      const message = errorMessage(error);
      if (ENDED.test(message)) setEnded(true);
      else setJoinError(message);
      return false;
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

  // Membership lost (state null, or we're no longer in the member list) while voice is live: the server no longer
  // has our voice presence and may reject our signals. Keep the microphone and the mesh, but stop following the member
  // list and buffer incoming signals until the rejoin re-publishes presence (restoreVoicePresence).
  const memberLost = state === null || (!!state && !state.members.some((m) => m.peerId === peerId));
  useEffect(() => {
    if (!memberLost || ended) return;
    const current = voiceRef.current;
    if (!current?.state.joined || !voicePresenceConfirmed.current) return;
    voicePresenceConfirmed.current = false;
    voiceSuspended.current = true;
    current.suspend();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [memberLost, ended]);

  // Dropped from the room (e.g. after the computer slept): join again. A party that's gone fails the join and ends.
  useEffect(() => {
    if (state === undefined || ended || rejoining.current) return;
    if (state === null || !state.members.some((m) => m.peerId === peerId)) {
      rejoining.current = true;
      void join().then((ok) => {
        if (ok) {
          rejoinFailures.current = 0;
          // join() resets voice presence on the server; a mesh that is still live must announce itself again.
          restoreVoicePresence();
          // Give the live query time to show us as a member again before another rejoin is considered.
          rejoinTimer.current = setTimeout(() => (rejoining.current = false), 5000);
          return;
        }
        // A transient failure (offline, server restarting): retry a few times with backoff instead of getting stuck.
        // An ended party sets `ended` in join() and stops the loop.
        const failures = ++rejoinFailures.current;
        if (failures > 3) {
          rejoining.current = false;
          return;
        }
        rejoinTimer.current = setTimeout(() => {
          rejoining.current = false;
          setRejoinTick((n) => n + 1);
        }, 1000 * 2 ** failures);
      });
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [state, peerId, ended, join, rejoinTick]);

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
            .callFast(
              api.watchParty.syncPlayback,
              { code, peerId, baseVersion, ...next, clientUpdatedAt: Math.round(Date.now() + clock.offset) },
              { sequenced: true },
            )
            .then((result) => {
              // Someone else changed playback first: drop our optimistic state and follow theirs right away.
              if ((result as { applied?: boolean } | null)?.applied === false) syncRef.current?.rejected();
            })
            .catch((error) => {
              syncRef.current?.rejected();
              toast(errorMessage(error), "error");
            });
        },
        denied: () => toast("Only the host can control playback in this party.", "info"),
      }),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [code, peerId],
  );
  const syncRef = useLatest<PlaybackSync | null>(sync);
  useEffect(() => () => sync.destroy(), [sync]);
  const needsGesture = useStore(sync.needsGesture);

  /** The media URL the sync engine last followed; a different one means the party switched titles. */
  const appliedMediaUrl = useRef<string | null>(null);
  /** URLs auto-advance must not adopt: ones already adopted, and titles the room has left. */
  const autoAdvanced = useRef(new Set<string>());
  useEffect(() => {
    if (!state) return;
    clock.sample(state.serverNow);
    const nextMediaUrl = state.party.mediaUrl ?? "";
    if (appliedMediaUrl.current !== nextMediaUrl) {
      // A new title: detach the old player (updateMedia drops the extension adapter) BEFORE the new state applies, so the
      // old title is never paused or seeked with the new title's state. It re-attaches once the tab reports the new one.
      if (appliedMediaUrl.current !== null && nextMediaUrl) extBridgeRef.current?.updateMedia(nextMediaUrl);
      // Auto-advance never switches the room back to a title it already left (a tab still leaving it).
      if (appliedMediaUrl.current) autoAdvanced.current.add(appliedMediaUrl.current);
      appliedMediaUrl.current = nextMediaUrl;
    }
    // Compare peers, not accounts: the same account on the Mac and here must still follow each other.
    // Only a new stateVersion forces the player; heartbeats and presence changes just refresh the shared state.
    sync.update(playbackOf(state.party), state.party.updatedByPeerId === peerId, state.party.stateVersion);
  }, [state, clock, sync, peerId]);

  const mediaUrl = state?.party.mediaUrl ?? "";
  const media = useMemo(() => (mediaUrl ? detectMedia(mediaUrl) : null), [mediaUrl]);
  const [playerError, setPlayerError] = useState<string | null>(null);
  useEffect(() => setPlayerError(null), [mediaUrl]);

  const extVersion = useStore(extensionVersion);
  const extNative = useStore(extensionNative);
  // The Windows app's built-in bridge versions with the app, never with the Chrome extension: no update prompt for it.
  const extOutdated = !extNative && isExtensionOutdated(extVersion);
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

  /** Sends a heartbeat (throttled to one per 5s); set up by the heartbeat effect below. */
  const lastHeartbeat = useRef(0);
  const heartbeatRef = useRef<() => void>(() => {});
  const onOverlayActionRef = useRef<(action: OverlayAction) => void>(() => {});
  const usesExtensionBridge = !!(extVersion && media && (media.kind === "service" || media.kind === "link"));
  const hasMediaUrl = !!mediaUrl;
  const mediaUrlRef = useLatest(mediaUrl);
  // One bridge per room: a new title re-registers it (updateMedia, below) instead of LEAVE_PARTY + a fresh bridge, so
  // the extension keeps its session and attached tab.
  useEffect(() => {
    if (!usesExtensionBridge || !joined || ended || !hasMediaUrl) {
      extBridgeRef.current?.destroy();
      extBridgeRef.current = null;
      setExtStatus({ attached: false, hasVideo: false });
      return;
    }
    const bridge = new ExtensionBridge(code, mediaUrlRef.current, onLocal, onReady, (a) => onOverlayActionRef.current(a));
    // PLAYER_STATE arrives about every 500ms even in a background tab, where Chrome throttles our own timers.
    bridge.onPlayerState = () => {
      sync.tick();
      heartbeatRef.current();
    };
    extBridgeRef.current = bridge;
    lastOverlay.current = null;
    const unsub = bridge.status.subscribe(() => setExtStatus(bridge.status.get()));
    setExtStatus(bridge.status.get());
    return () => {
      unsub();
      bridge.destroy();
      if (extBridgeRef.current === bridge) extBridgeRef.current = null;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [usesExtensionBridge, joined, ended, code, hasMediaUrl, onLocal, onReady, sync]);

  // MARK: Heartbeat + leaving
  // Chrome throttles a hidden tab's timers to once a minute, so the extension's PLAYER_STATE (every ~500ms, even behind
  // Netflix or Prime) also drives the heartbeat. Either source sends at most one every 5s.
  useEffect(() => {
    if (!joined || ended) {
      heartbeatRef.current = () => {};
      return;
    }
    const beat = () => {
      const now = Date.now();
      if (now - lastHeartbeat.current < HEARTBEAT_MS - 250) return;
      lastHeartbeat.current = now;
      const adapter = adapterRef.current;
      const reportedPositionSec = adapter ? adapter.currentTime() : sync.target();
      const reportedPlaying = adapter ? !adapter.paused() : (sync.authority()?.isPlaying ?? false);
      void client.mutation(api.watchParty.heartbeat, { code, peerId, reportedPositionSec, reportedPlaying }).catch(() => {});
    };
    heartbeatRef.current = beat;
    lastHeartbeat.current = 0;
    beat();
    const id = setInterval(beat, HEARTBEAT_MS);
    return () => {
      clearInterval(id);
      heartbeatRef.current = () => {};
    };
  }, [joined, ended, code, peerId, sync]);

  // Closing or refreshing the tab doesn't leave: the server drops members whose heartbeat stops (about 2 minutes), so a
  // refresh or an iOS tab switch keeps the party and the host role. Only the Leave button leaves on purpose.

  const leave = async () => {
    voiceJoinSeq.current++;
    voiceJoining.current = false;
    voicePresenceConfirmed.current = false;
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
      // One actionId per signal, reused if the socket call falls back to HTTP, so a retry never duplicates an SDP.
      (toPeerId, kind, payload) =>
        client.callFast(api.watchParty.sendSignal, { code, fromPeerId: peerId, toPeerId, kind, payload, actionId: uuid() }),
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

  // The party ended: release the microphone right away. A transient `state === null` (dropped while asleep, rejoin in
  // flight) keeps the live mesh, so the rejoin can restore voice presence instead of tearing it down.
  const partyGone = ended || state?.party.status === "ended";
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
  // Voice negotiations held back while the backend socket was down resume once it re-authenticates, and a slow
  // check retries any that are still stalled (a resend that failed again, a reconnect that came before `online`).
  useEffect(() => {
    if (!voice.joined) return;
    let wasAuthenticated = client.authenticated.get();
    const unsubscribe = client.authenticated.subscribe(() => {
      const now = client.authenticated.get();
      if (now && !wasAuthenticated && voicePresenceConfirmed.current) voiceRef.current?.resumeStalled();
      wasAuthenticated = now;
    });
    const timer = setInterval(() => {
      const current = voiceRef.current;
      if (voicePresenceConfirmed.current && current?.stalled) current.resumeStalled();
    }, VOICE_STALL_CHECK_MS);
    return () => {
      unsubscribe();
      clearInterval(timer);
    };
  }, [voice.joined]);

  // Signals are only taken (and acknowledged) while voice is joined or starting; until then they wait on the server.
  const voiceActive = voice.joined || voice.joining;
  const handled = useRef(new Set<string>());
  // Acknowledged only after the mesh applied a signal; failed acks are retried with backoff.
  const acks = useRef({ ids: new Set<string>(), timer: undefined as ReturnType<typeof setTimeout> | undefined, failures: 0 });
  const flushAcks = useCallback(() => {
    const state_ = acks.current;
    state_.timer = undefined;
    const signalIds = [...state_.ids];
    if (!signalIds.length) return;
    state_.ids.clear();
    client.callFast(api.watchParty.ackSignals, { code, peerId, signalIds }).then(
      () => {
        state_.failures = 0;
      },
      () => {
        for (const id of signalIds) state_.ids.add(id);
        state_.failures++;
        clearTimeout(state_.timer);
        state_.timer = setTimeout(flushAcks, Math.min(ACK_RETRY_MAX_MS, 500 * 2 ** state_.failures));
      },
    );
  }, [code, peerId]);
  const ack = useCallback(
    (id: string) => {
      const state_ = acks.current;
      state_.ids.add(id);
      if (!state_.timer) state_.timer = setTimeout(flushAcks, 50);
    },
    [flushAcks],
  );
  useEffect(() => () => clearTimeout(acks.current.timer), []);
  useEffect(() => {
    const current = voiceRef.current;
    if (!voiceActive || !current?.accepting) return;
    const list = (signalsQuery.data ?? []) as Signal[];
    const fresh = list.filter((s) => !handled.current.has(s.id));
    // Only signals the mesh really handled are acknowledged; transient failures are applied again a few times. One that
    // still fails stays unacknowledged on the server.
    const deliver = (signal: Signal, attempt: number) => {
      void current.handleSignal(signal).then((res) => {
        if (res.ok) {
          ack(signal.id);
          return;
        }
        if (!res.retryable || attempt >= SIGNAL_MAX_ATTEMPTS) return;
        setTimeout(() => {
          if (voiceRef.current === current && current.accepting) deliver(signal, attempt + 1);
        }, SIGNAL_RETRY_MS);
      });
    };
    for (const signal of fresh) {
      handled.current.add(signal.id);
      deliver(signal, 1);
    }
  }, [signalsQuery.data, voiceActive, ack]);

  // Voice presence writes run one at a time, in order. Each carries the voice generation it was made for and is skipped
  // once a newer join or leave took over, so a late mute can never resurrect `voiceJoined: true` after leaving.
  const voiceOps = useRef<Promise<unknown>>(Promise.resolve());
  const voiceGen = useRef(0);
  const queueVoiceState = (seq: number, voiceJoined: boolean, voiceMuted: boolean, muteOnly = false): Promise<boolean> => {
    const run = async () => {
      if (seq !== voiceJoinSeq.current) return false;
      // Joined writes carry the mute state as it is when they go out, not when they were queued.
      const muted = voiceJoined ? (voiceRef.current?.state.muted ?? voiceMuted) : voiceMuted;
      // `voiceGen` rises with every write, so the server can drop one that arrives after a newer one.
      voiceGen.current = Math.max(voiceGen.current + 1, Date.now());
      await client.callFast(
        api.watchParty.setVoiceState,
        { code, peerId, voiceJoined, voiceMuted: muted, voiceGen: voiceGen.current, ...(muteOnly ? { muteOnly: true } : {}) },
      );
      return true;
    };
    const next = voiceOps.current.then(run, run);
    voiceOps.current = next.catch(() => {});
    return next;
  };

  /**
   * After an auto-rejoin: re-publish voice presence for a mesh that was suspended by the membership loss. Peers are
   * only followed again (and buffered signals applied) once that write succeeded; a transient failure retries with
   * bounded backoff, and giving up leaves voice cleanly instead of sitting half-connected.
   */
  const voiceSuspended = useRef(false);
  const voiceRestore = useRef<{ seq: number; timer?: ReturnType<typeof setTimeout> } | null>(null);
  const restoreVoicePresence = (attempt = 0) => {
    const current = voiceRef.current;
    const seq = voiceJoinSeq.current;
    if (!voiceSuspended.current || !current?.state.joined) return;
    // One restore at a time; a new rejoin while one is retrying lets the pending one carry on.
    if (attempt === 0 && voiceRestore.current?.seq === seq) return;
    voiceRestore.current = { seq };
    queueVoiceState(seq, true, current.state.muted).then(
      (written) => {
        if (voiceRestore.current?.seq === seq) voiceRestore.current = null;
        if (!written || seq !== voiceJoinSeq.current || voiceRef.current !== current || !current.state.joined) return;
        voiceSuspended.current = false;
        voicePresenceConfirmed.current = true;
        // Applies the signals buffered while suspended and calls the peers still wanted…
        current.activate();
        current.flushPendingSignals();
        // …then follows the member list again, once there is one to follow (the state query may still be catching up;
        // the voicePeerKey effect picks it up when it lands).
        if (stateRef.current) current.setPeers(voicePeersRef.current);
      },
      (error) => {
        if (seq !== voiceJoinSeq.current || voiceRef.current !== current) {
          if (voiceRestore.current?.seq === seq) voiceRestore.current = null;
          return;
        }
        const delay = VOICE_RESTORE_BACKOFF_MS[attempt];
        if (delay === undefined) {
          voiceRestore.current = null;
          voiceSuspended.current = false;
          leaveVoice();
          toast(`Voice couldn’t reconnect: ${errorMessage(error)}. Join voice again.`, "error");
          return;
        }
        const pending = voiceRestore.current;
        if (pending) pending.timer = setTimeout(() => restoreVoicePresence(attempt + 1), delay);
      },
    );
  };
  useEffect(() => () => clearTimeout(voiceRestore.current?.timer), []);
  // Back in the member list while still suspended (the rejoin happened elsewhere, or the state query was slow):
  // restore now rather than waiting for another rejoin.
  useEffect(() => {
    if (!memberLost && state && voiceSuspended.current) restoreVoicePresence();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [memberLost, state]);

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
        if (!(await queueVoiceState(seq, true, mesh_.state.muted))) return;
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
      // Only now are buffered signals applied and peers called.
      mesh_.activate();
    } catch {
      /* the panel shows the error */
    } finally {
      if (seq === voiceJoinSeq.current) voiceJoining.current = false;
    }
  };
  const leaveVoice = () => {
    const seq = ++voiceJoinSeq.current;
    voiceJoining.current = false;
    voicePresenceConfirmed.current = false;
    voiceSuspended.current = false;
    clearTimeout(voiceRestore.current?.timer);
    voiceRestore.current = null;
    voiceRef.current?.leave();
    void queueVoiceState(seq, false, false).catch((error) => toast(errorMessage(error), "error"));
  };
  const muteVoice = (muted: boolean) => {
    const current = voiceRef.current;
    current?.setMuted(muted);
    // Not in voice at all: the mute is local and goes out with the next join. While a join is still confirming, this
    // queues behind it.
    if (!current || !(current.state.joined || current.state.joining)) return;
    // `muteOnly`: the server only touches voiceMuted, and never re-adds a member who already left voice.
    void queueVoiceState(voiceJoinSeq.current, true, muted, true).catch((error) => toast(errorMessage(error), "error"));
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
      if (m.kind === "reaction" && Date.now() + clock.offset - m.createdAt < REACTION_FRESH_MS) {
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
      await client.callFast(api.watchParty.sendMessage, { code, peerId, body, kind, actionId: uuid() });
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

  const lastOverlay = useRef<string | null>(null);
  const overlayAttached = useRef(false);
  useEffect(() => {
    if (!extBridgeRef.current || !state) return;
    const voiceCount = state.members.filter((m) => m.voiceJoined).length;
    const overlay = {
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
    };
    // Only post when something the overlay shows changed (or the tab just attached), not on every heartbeat.
    const json = JSON.stringify(overlay);
    const attachedNow = extStatus.attached && !overlayAttached.current;
    overlayAttached.current = extStatus.attached;
    if (json === lastOverlay.current && !attachedNow) return;
    lastOverlay.current = json;
    extBridgeRef.current.sendOverlayState(overlay);
  }, [state, messages, voice, canControl, code, sync, extStatus.attached]);

  // MARK: Host controls
  const [changing, setChanging] = useState(false);
  /**
   * Switches the party to a new title for everyone: paused at the start by default (a manual Change Media), or carrying
   * on from `playback` (an episode auto-advance keeps playing where the host's tab is).
   */
  const changeMedia = async (mediaUrl: string, title: string, playback?: { isPlaying?: boolean; positionSec?: number }) => {
    const current = stateRef.current;
    if (!current) throw new Error("Not connected to the party yet.");
    const detected = detectMedia(mediaUrl);
    const service = serviceForURL(mediaUrl)?.id ?? (detected.kind === "youtube" ? "youtube" : undefined);
    const posterUrl = detected.kind === "youtube" ? `https://i.ytimg.com/vi/${detected.videoId}/hqdefault.jpg` : undefined;
    // service and posterUrl always replace the old ones; undefined (a direct video) clears stale metadata.
    // Sequenced like play/seek (clientSeq + actionId), so a delayed playback write can't overwrite the new title.
    const res = (await client.callFast(
      api.watchParty.syncPlayback,
      {
        code,
        peerId,
        baseVersion: current.party.stateVersion,
        isPlaying: playback?.isPlaying ?? false,
        positionSec: Math.max(0, playback?.positionSec ?? 0),
        playbackRate: 1,
        title,
        mediaUrl,
        service,
        posterUrl,
        clientUpdatedAt: Math.round(Date.now() + clock.offset),
      },
      { sequenced: true },
    )) as { applied?: boolean } | null;
    if (res && res.applied === false) {
      throw new Error("Playback changed while saving. Try again.");
    }
  };
  /**
   * Host only: the streaming tab is on another title; make that the party's title instead. The tab's own title names it;
   * without one (Netflix titles its player pages just "Netflix") the room keeps its current title.
   */
  const adoptTabTitle = async (actualUrl: string, actualTitle?: string) => {
    const title = actualTitle?.trim() || stateRef.current?.party.title || serviceForURL(actualUrl)?.name || "Watch party";
    try {
      await changeMedia(actualUrl, title);
      toast("Now playing for everyone: this tab’s title", "success");
    } catch (error) {
      toast(errorMessage(error), "error");
    }
  };
  const changeMediaRef = useLatest(changeMedia);
  const mismatchRef = useLatest(extStatus.mismatch);

  // Episode auto-advance: the host's streaming tab moved on by itself (Netflix/JioHotstar played the next episode), so
  // the room follows it and everyone else's tab follows the room. Debounced, and each URL is adopted at most once. Waits
  // for a real playback report from the new episode (bare navigation isn't enough).
  const mismatchUrl =
    extStatus.mismatch?.advanced && extStatus.mismatch.currentTime !== undefined ? extStatus.mismatch.actualUrl : undefined;
  const mismatchTitle = extStatus.mismatch?.actualTitle;
  const roomMediaUrl = state?.party.mediaUrl ?? "";
  useEffect(() => {
    if (!amHost || ended || !mismatchUrl || autoAdvanced.current.has(mismatchUrl)) return;
    const roomUrl = stateRef.current?.party.mediaUrl ?? "";
    if (!roomUrl || roomUrl === mismatchUrl) return;
    const service = serviceForURL(mismatchUrl)?.id;
    if (!service || service !== serviceForURL(roomUrl)?.id) return;
    // Cancelled (with any pending retry) as soon as the host, the room's title or the tab's title changes.
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const attempt = (retry: number) => {
      const party = stateRef.current?.party;
      if (cancelled || !party || party.mediaUrl === mismatchUrl || autoAdvanced.current.has(mismatchUrl)) return;
      // Carry on from where the host's tab is in the next episode (the latest report), playing unless it is paused. The
      // jump must still be away from the room's current title, with a playable report from the new one.
      const mismatch = mismatchRef.current;
      if (
        !mismatch?.advanced ||
        mismatch.actualUrl !== mismatchUrl ||
        mismatch.currentTime === undefined ||
        mismatch.expectedUrl !== party.mediaUrl
      ) {
        return;
      }
      const isPlaying = mismatch.paused === undefined ? true : !mismatch.paused;
      const positionSec = mismatch.currentTime + (isPlaying ? Math.max(0, Date.now() - mismatch.receivedAt) / 1000 : 0);
      // Marked adopted only once the room took it: a transient failure is retried a bounded number of times.
      changeMediaRef.current(mismatchUrl, mismatchTitle?.trim() || party.title || serviceForURL(mismatchUrl)?.name || "Watch party", {
        isPlaying,
        positionSec,
      }).then(
        () => {
          autoAdvanced.current.add(mismatchUrl);
          toast("Following your tab: now playing for everyone", "success");
        },
        (error) => {
          if (cancelled) return;
          if (retry < AUTO_ADVANCE_RETRY_MS.length) timer = setTimeout(() => attempt(retry + 1), AUTO_ADVANCE_RETRY_MS[retry]);
          else toast(errorMessage(error), "error");
        },
      );
    };
    timer = setTimeout(() => attempt(0), AUTO_ADVANCE_MS);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [amHost, ended, mismatchUrl, mismatchTitle, roomMediaUrl, stateRef, changeMediaRef, mismatchRef]);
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
      voiceJoinSeq.current++;
      voiceJoining.current = false;
      voicePresenceConfirmed.current = false;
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
          {media && (media.kind === "service" || media.kind === "link") && extVersion && extOutdated && (
            <ExtensionUpdateBanner installed={extVersion} />
          )}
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
              {extStatus.detachedReason && (
                <div style={{ marginBottom: 12 }}>
                  <Notice>
                    {extStatus.detachedReason}. This tab no longer drives the player.{" "}
                    <button onClick={() => extBridgeRef.current?.register()}>Control it here</button>
                  </Notice>
                </div>
              )}
              {extStatus.mediaUpdateFailed && !extStatus.detachedReason && (
                <div style={{ marginBottom: 12 }}>
                  <Notice tone="error">
                    {extStatus.mediaUpdateFailed === "not_owner"
                      ? "Another party tab controls the streaming tab, so it isn’t syncing this title. "
                      : "The Watch Party extension didn’t switch to this title, so your streaming tab isn’t syncing. Update the extension if this keeps happening. "}
                    {extStatus.mediaUpdateFailed === "not_owner" ? (
                      <button onClick={() => extBridgeRef.current?.register()}>Control it here</button>
                    ) : (
                      <button onClick={() => extBridgeRef.current?.openMedia(party.mediaUrl)}>Open party title</button>
                    )}
                  </Notice>
                </div>
              )}
              {extStatus.mismatch && (
                <div style={{ marginBottom: 12 }}>
                  <Notice tone="error">
                    Your streaming tab is on a different title, so it isn’t syncing.{" "}
                    <button onClick={() => extBridgeRef.current?.openMedia(party.mediaUrl)}>Open party title</button>
                    {amHost && extStatus.mismatch.actualUrl && (
                      <>
                        {" · "}
                        <button onClick={() => void adoptTabTitle(extStatus.mismatch!.actualUrl!, extStatus.mismatch!.actualTitle)}>Use this tab’s title</button>
                      </>
                    )}
                  </Notice>
                </div>
              )}
              {needsGesture && extStatus.hasVideo && (
                <div style={{ marginBottom: 12 }}>
                  <Notice tone="error">
                    The player tab blocked autoplay. Click play once in that tab and it will stay in sync.{" "}
                    <button onClick={() => extBridgeRef.current?.openMedia(party.mediaUrl)}>Go to the tab</button>
                    {" · "}
                    <button onClick={() => void sync.resume()}>Try again</button>
                  </Notice>
                </div>
              )}
              <Companion
                state={state}
                media={media.kind === "service" || media.kind === "link" ? media : { kind: "link", url: media.kind === "video" ? media.url : party.mediaUrl }}
                sync={sync}
                canControl={canControl}
                code={code}
                extensionInstalled={!!extVersion}
                extensionOutdated={extOutdated}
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
          <VoicePanel
            state={state}
            myPeerId={peerId}
            voice={voice}
            onJoin={joinVoice}
            onLeave={leaveVoice}
            onMute={muteVoice}
            onDeafen={(d) => voiceRef.current?.setDeafened(d)}
            onResumeAudio={() => voiceRef.current?.resumeAudio()}
          />
          <Chat messages={messages} myPeerId={peerId} mySubject={user?.id} myName={name} onSend={sendMessage} error={chatError} />
        </div>
      </div>

      {changing && (
        <ChangeMedia
          current={party.mediaUrl}
          currentTitle={party.title}
          onClose={() => setChanging(false)}
          onSave={async (mediaUrl, title) => {
            await changeMedia(mediaUrl, title);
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
        open={showExtModal && (!extVersion || extOutdated)}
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

/** The installed Watch Party extension is older than this site expects: say so plainly, with a one-click download. */
function ExtensionUpdateBanner({ installed }: { installed: string }) {
  const [checking, setChecking] = useState(false);
  return (
    <div
      role="alert"
      className="panel"
      style={{ display: "grid", gap: 10, padding: 14, boxShadow: "inset 0 0 0 1px var(--amber)", background: "color-mix(in srgb, var(--amber) 10%, var(--surface))" }}
    >
      <div className="row" style={{ gap: 10, alignItems: "flex-start" }}>
        <Puzzle size={20} color="var(--amber)" style={{ flex: "none", marginTop: 2 }} />
        <div style={{ minWidth: 0 }}>
          <b>Update the Streamy Sync extension</b>
          <div className="muted" style={{ fontSize: "0.86rem" }}>
            You have <span className="mono">v{installed}</span>; this party needs <span className="mono">v{LATEST_EXTENSION_VERSION}</span>. Older versions
            can drift, miss play/pause or get stuck on ads.
          </div>
        </div>
      </div>
      <div className="row" style={{ gap: 8, flexWrap: "wrap" }}>
        <a className="btn accent sm" href={EXTENSION_DOWNLOAD_URL} download>
          <Download />
          Download v{LATEST_EXTENSION_VERSION}
        </a>
        <button
          className="btn sm"
          disabled={checking}
          onClick={async () => {
            setChecking(true);
            const ok = await checkExtension();
            setChecking(false);
            const now = extensionVersion.get();
            if (ok && now && !isExtensionOutdated(now)) toast(`Extension v${now} is ready.`, "success");
            else toast("Still on the old version. Reload the extension, then refresh this page.", "info");
          }}
        >
          {checking ? <span className="spinner" /> : <RefreshCw />}
          Check again
        </button>
      </div>
      <p className="muted" style={{ fontSize: "0.8rem", margin: 0 }}>
        Unzip it over the old folder, open <span className="mono">chrome://extensions</span>, click ↻ Reload on Streamy Watch Party Sync, then refresh this
        page.
      </p>
    </div>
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
