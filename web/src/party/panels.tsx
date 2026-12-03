import { useEffect, useRef, useState } from "react";
import {
  CheckCircle2,
  Crown,
  ExternalLink,
  Headphones,
  HeadphoneOff,
  MessageSquare,
  Mic,
  MicOff,
  Pause,
  PhoneOff,
  Play,
  Puzzle,
  Radio,
  Rewind,
  FastForward,
  Send,
  Smartphone,
  Users,
} from "lucide-react";
import { Avatar, PlatformIcon, ServiceBadge, platformLabel } from "../components/ui";
import { openExternal } from "../lib/actions";
import type { ExtensionBridgeStatus } from "../lib/extension";
import { useTicker } from "../lib/hooks";
import { formatClock, parseClock, type MediaKind } from "../lib/media";
import { appLink, memberIsHost, memberSeenAt, playbackOf, targetPosition, type ChatMessage, type Member, type PartyState, type PlaybackSync, type ServerClock } from "../lib/party";
import type { VoiceSnapshot } from "../lib/voice";

export const REACTIONS = ["🔥", "😂", "😱", "👏", "❤️"];

// MARK: Companion (DRM services and other links)

export function Companion({
  state,
  media,
  sync,
  canControl,
  code,
  extensionInstalled,
  extensionOutdated,
  extensionStatus,
  onOpenWithExtension,
  onInstallExtension,
}: {
  state: PartyState;
  media: Extract<MediaKind, { kind: "service" | "link" }>;
  sync: PlaybackSync;
  canControl: boolean;
  code: string;
  extensionInstalled?: boolean;
  extensionOutdated?: boolean;
  extensionStatus?: ExtensionBridgeStatus;
  onOpenWithExtension?: () => void;
  onInstallExtension?: () => void;
}) {
  useTicker(250);
  const [seekText, setSeekText] = useState("");
  const party = state.party;
  const position = sync.target();
  const playing = sync.authority()?.isPlaying ?? party.isPlaying;
  const serviceName = media.kind === "service" ? media.service.name : "the link";

  const seekTo = (seconds: number) => sync.control({ positionSec: Math.max(0, seconds) });
  const submitSeek = (event: React.FormEvent) => {
    event.preventDefault();
    const seconds = parseClock(seekText);
    if (seconds !== null) {
      seekTo(seconds);
      setSeekText("");
    }
  };

  const subtitle = extensionStatus?.hasVideo
    ? `Synced with your ${serviceName} tab — play, pause and seek stay in step automatically.`
    : extensionStatus?.attached
      ? `Extension attached to your ${serviceName} tab — start playing the video to sync.`
      : extensionInstalled
        ? `Click Open & Sync to launch ${serviceName} with automatic playback sync.`
        : media.kind === "service"
          ? `Install the Streamy Sync extension to control playback on ${media.service.name} automatically.`
          : "Open the link and follow this shared clock.";

  return (
    <div className="companion">
      {party.posterUrl && (
        <div className="poster-bg" aria-hidden="true">
          <img src={party.posterUrl} alt="" />
        </div>
      )}
      <div className="head">
        {media.kind === "service" ? <ServiceBadge service={media.service.id} size={36} /> : <Radio />}
        <div style={{ flex: 1, minWidth: 0 }}>
          <b className="row" style={{ gap: 6 }}>
            {extensionStatus?.hasVideo ? (
              <>
                <CheckCircle2 size={15} style={{ color: "var(--green)" }} />
                Synced via Extension
              </>
            ) : (
              "Sync clock"
            )}
          </b>
          <div className="muted" style={{ fontSize: "0.84rem" }}>
            {subtitle}
          </div>
        </div>
      </div>

      <div className="timecode" aria-live="off">
        <span className={`state ${playing ? "" : "paused"}`}>
          <span className={`dot ${playing ? "pulse" : ""}`} />
          {playing ? "Playing" : "Paused"}
          {party.playbackRate && party.playbackRate !== 1 ? ` · ${party.playbackRate}×` : ""}
        </span>
        <span className="clock" role="timer" aria-label={`Shared position ${formatClock(position)}`}>
          {formatClock(position)}
        </span>
      </div>

      <div className="transport">
        <button className="btn icon" disabled={!canControl} onClick={() => seekTo(position - 30)} aria-label="Back 30 seconds" title="Back 30s">
          <Rewind />
        </button>
        <button className="btn sm" disabled={!canControl} onClick={() => seekTo(position - 10)}>
          −10s
        </button>
        <button className="btn play" disabled={!canControl} onClick={() => sync.control({ isPlaying: !playing, positionSec: position })} aria-label={playing ? "Pause for everyone" : "Play for everyone"}>
          {playing ? <Pause /> : <Play />}
        </button>
        <button className="btn sm" disabled={!canControl} onClick={() => seekTo(position + 10)}>
          +10s
        </button>
        <button className="btn icon" disabled={!canControl} onClick={() => seekTo(position + 30)} aria-label="Forward 30 seconds" title="Forward 30s">
          <FastForward />
        </button>
      </div>

      {canControl && (
        <form className="seek-row" onSubmit={submitSeek}>
          <input className="input" value={seekText} onChange={(e) => setSeekText(e.target.value)} placeholder="1:02:30" aria-label="Jump to time" inputMode="numeric" />
          <button className="btn" disabled={parseClock(seekText) === null}>
            Jump everyone
          </button>
        </form>
      )}
      {!canControl && <p className="muted" style={{ textAlign: "center", fontSize: "0.86rem" }}>The host controls playback in this party.</p>}

      <div className="open-row">
        {extensionInstalled && onOpenWithExtension ? (
          <>
            <button className="btn accent" onClick={onOpenWithExtension}>
              <ExternalLink />
              {extensionStatus?.attached ? `Focus ${serviceName} tab` : `Open & Sync on ${serviceName}`}
            </button>
            {extensionOutdated && onInstallExtension && (
              <button className="btn" onClick={onInstallExtension}>
                <Puzzle />
                Update extension
              </button>
            )}
          </>
        ) : (
          <>
            {onInstallExtension && (
              <button className="btn accent" onClick={onInstallExtension}>
                <Puzzle />
                Install Sync Extension
              </button>
            )}
            <button className="btn primary" onClick={() => openExternal(media.url)}>
              <ExternalLink />
              Open on {serviceName}
            </button>
          </>
        )}
        <a className="btn" href={appLink(code)}>
          <Smartphone />
          Open in Mac app
        </a>
      </div>
    </div>
  );
}

// MARK: Participants

export function Participants({
  state,
  myPeerId,
  clock,
  voice,
  canManage,
  onMakeHost,
}: {
  state: PartyState;
  myPeerId: string;
  clock: ServerClock;
  voice: VoiceSnapshot;
  canManage: boolean;
  onMakeHost: (member: Member) => void;
}) {
  useTicker(2000);
  const now = Date.now();
  return (
    <section className="panel" aria-labelledby="people-title">
      <div className="panel-title" id="people-title">
        <Users />
        In the room
        <span className="right badge">{state.members.length}</span>
      </div>
      <div>
        {state.members.map((member) => {
          const mine = member.peerId === myPeerId;
          const host = memberIsHost(state, member);
          const speaking = mine ? voice.speaking : voice.peers[member.peerId]?.speaking;
          const connection = voice.peers[member.peerId]?.state;
          // Both sides at the moment of the member's last heartbeat (server time), so no extrapolation is needed.
          const seenAt = memberSeenAt(member) ?? now + clock.offset;
          const delta = member.reportedPositionSec != null ? member.reportedPositionSec - targetPosition(playbackOf(state.party), 0, seenAt) : null;
          return (
            <div className="member" key={member.peerId}>
              <Avatar name={member.displayName} size="sm" speaking={!!speaking} />
              <div className="who">
                <b>
                  {member.displayName}
                  {mine && <span className="muted" style={{ fontWeight: 500 }}>(you)</span>}
                  {host && <Crown size={13} color="var(--amber)" aria-label="Host" />}
                </b>
                <span>
                  <PlatformIcon platform={member.platform} size={12} />
                  {platformLabel(member.platform)}
                  {member.voiceJoined && connection && !mine && connection !== "connected" && <span className="badge warn">{connection === "waiting" ? "connecting" : connection}</span>}
                </span>
              </div>
              {delta !== null && Math.abs(delta) < 6 * 3600 && (
                <span className={`delta ${Math.abs(delta) > 2 ? "bad" : ""}`} title="Difference from the shared clock">
                  {Math.abs(delta) < 0.25 ? "in sync" : `${delta > 0 ? "+" : "−"}${Math.abs(delta).toFixed(1)}s`}
                </span>
              )}
              <span className="icons">
                {member.voiceJoined ? member.voiceMuted ? <MicOff aria-label="Muted" /> : <Mic aria-label="In voice" color="var(--green)" /> : null}
              </span>
              {canManage && !mine && !host && member.subject && (
                <button className="btn ghost icon sm" title={`Make ${member.displayName} the host`} aria-label={`Make ${member.displayName} the host`} onClick={() => onMakeHost(member)}>
                  <Crown />
                </button>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}

// MARK: Voice

export function VoicePanel({
  state,
  myPeerId,
  voice,
  onJoin,
  onLeave,
  onMute,
  onDeafen,
}: {
  state: PartyState;
  myPeerId: string;
  voice: VoiceSnapshot;
  onJoin: () => void;
  onLeave: () => void;
  onMute: (muted: boolean) => void;
  onDeafen: (deafened: boolean) => void;
}) {
  const inVoice = state.members.filter((m) => m.voiceJoined || (m.peerId === myPeerId && voice.joined));
  return (
    <section className="panel" aria-labelledby="voice-title">
      <div className="panel-title" id="voice-title">
        <Headphones />
        Voice
        {inVoice.length > 0 && <span className="right badge ok">{inVoice.length} talking</span>}
      </div>
      {inVoice.length > 0 && (
        <div className="voice-grid">
          {inVoice.map((member) => {
            const mine = member.peerId === myPeerId;
            const peer = voice.peers[member.peerId];
            const speaking = mine ? voice.speaking : peer?.speaking;
            const muted = mine ? voice.muted : member.voiceMuted;
            return (
              <div className="voice-peer" key={member.peerId}>
                <Avatar name={member.displayName} speaking={!!speaking} />
                <b>{mine ? "You" : member.displayName}</b>
                {muted ? (
                  <span className="badge">muted</span>
                ) : !mine && voice.joined ? (
                  <span className={`badge ${peer?.state === "connected" ? "ok" : "warn"}`}>{peer?.state === "connected" ? "live" : peer?.state === "failed" ? "failed" : "connecting"}</span>
                ) : null}
              </div>
            );
          })}
        </div>
      )}
      {voice.error && (
        <p style={{ color: "var(--red)", fontSize: "0.85rem", marginBottom: 10 }} role="alert">
          {voice.error}
        </p>
      )}
      {voice.joined ? (
        <div className="voice-controls">
          <button className={`btn sm ${voice.muted ? "warn" : ""}`} onClick={() => onMute(!voice.muted)} aria-pressed={voice.muted}>
            {voice.muted ? <MicOff /> : <Mic />}
            {voice.muted ? "Unmute" : "Mute"}
          </button>
          <button className={`btn sm ${voice.deafened ? "warn" : ""}`} onClick={() => onDeafen(!voice.deafened)} aria-pressed={voice.deafened}>
            {voice.deafened ? <HeadphoneOff /> : <Headphones />}
            {voice.deafened ? "Undeafen" : "Deafen"}
          </button>
          <button className="btn sm danger" onClick={onLeave}>
            <PhoneOff />
            Leave voice
          </button>
        </div>
      ) : (
        <div className="stack">
          <p className="muted" style={{ fontSize: "0.86rem" }}>
            Talk while you watch. Use headphones so the show doesn’t echo.
          </p>
          <button className="btn primary" onClick={onJoin} disabled={voice.joining}>
            {voice.joining ? <span className="spinner" /> : <Mic />}
            {voice.joining ? "Starting microphone…" : "Join voice"}
          </button>
        </div>
      )}
    </section>
  );
}

// MARK: Chat

export function Chat({
  messages,
  myPeerId: _myPeerId,
  mySubject,
  myName,
  onSend,
  error,
}: {
  messages: ChatMessage[];
  myPeerId: string;
  mySubject?: string;
  myName: string;
  onSend: (body: string, kind?: string) => Promise<void>;
  error?: string;
}) {
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const list = useRef<HTMLDivElement>(null);
  const pinned = useRef(true);

  useEffect(() => {
    const el = list.current;
    if (el && pinned.current) el.scrollTop = el.scrollHeight;
  }, [messages.length]);

  const submit = async (event: React.FormEvent) => {
    event.preventDefault();
    const body = text.trim();
    if (!body || sending) return;
    setSending(true);
    try {
      await onSend(body, "chat");
      setText("");
      pinned.current = true;
    } finally {
      setSending(false);
    }
  };

  const isMine = (m: ChatMessage) => (mySubject ? m.subject === mySubject : false) || (!m.subject && m.displayName === myName);

  return (
    <section className="panel chat" aria-labelledby="chat-title">
      <div className="panel-title" id="chat-title">
        <MessageSquare />
        Chat
      </div>
      <div
        className="messages"
        ref={list}
        onScroll={(e) => {
          const el = e.currentTarget;
          pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
        }}
        aria-live="polite"
      >
        {messages.length === 0 && <p className="muted" style={{ fontSize: "0.86rem", textAlign: "center", marginTop: 20 }}>Say hi. Messages show on every device in the party.</p>}
        {messages.map((m) =>
          m.kind === "system" || m.kind === "join" || m.kind === "leave" ? (
            <div className="msg-system" key={m.id}>
              {m.body}
            </div>
          ) : (
            <div className={`msg ${isMine(m) ? "mine" : ""} ${m.kind === "reaction" ? "reaction" : ""}`} key={m.id}>
              <Avatar name={m.displayName} size="sm" />
              <div style={{ minWidth: 0 }}>
                <div className="head">
                  <b>{m.displayName}</b>
                  <span className="muted" title={platformLabel(m.platform)}>
                    <PlatformIcon platform={m.platform} size={11} />
                  </span>
                  <time dateTime={new Date(m.createdAt).toISOString()}>{new Date(m.createdAt).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })}</time>
                </div>
                <div className="text">{m.body}</div>
              </div>
            </div>
          ),
        )}
      </div>
      <div className="emoji-row" role="group" aria-label="Quick reactions">
        {REACTIONS.map((emoji) => (
          <button key={emoji} onClick={() => void onSend(emoji, "reaction")} aria-label={`React ${emoji}`}>
            {emoji}
          </button>
        ))}
      </div>
      {error && <p style={{ color: "var(--red)", fontSize: "0.8rem" }}>{error}</p>}
      <form className="composer" onSubmit={submit}>
        <input className="input" value={text} onChange={(e) => setText(e.target.value)} placeholder="Message the room" aria-label="Message" maxLength={500} />
        <button className="btn primary icon" disabled={!text.trim() || sending} aria-label="Send">
          <Send />
        </button>
      </form>
    </section>
  );
}
