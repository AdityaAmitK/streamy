/**
 * Full-mesh WebRTC audio over backend signaling, using the Perfect Negotiation pattern.
 * `public/voice-bridge.html` runs the same logic for the Mac and iOS apps, so every platform shares one mesh.
 *
 * Signal kinds (matching `watchParty:sendSignal`): "offer" / "answer" (payload: JSON RTCSessionDescriptionInit),
 * "ice" (payload: JSON RTCIceCandidateInit), "bye" (payload: ""). Payloads are always JSON strings.
 * Signals that arrive before `activate()` (the microphone is starting, or the backend hasn't confirmed voice presence
 * yet) are buffered and applied on activation. `handleSignal` resolves to a `SignalResult` once a signal is applied
 * (or dropped on purpose); the caller acknowledges only `ok` results and retries `retryable` ones.
 * While suspended (voice presence lost for a moment) nothing is sent: negotiations and ICE restarts the connections ask
 * for meanwhile are remembered per peer and run as one ICE restart when activate() resumes.
 */

export type PeerConnectionState = RTCPeerConnectionState | "waiting";

export interface VoicePeer {
  state: PeerConnectionState;
  speaking: boolean;
}

export interface VoiceSnapshot {
  joined: boolean;
  joining: boolean;
  muted: boolean;
  deafened: boolean;
  speaking: boolean;
  peers: Record<string, VoicePeer>;
  error?: string;
  /** The browser blocked playing someone's voice until the page gets a click; `resumeAudio()` retries. */
  audioBlocked?: boolean;
}

export interface IncomingSignal {
  id?: string;
  fromPeerId: string;
  kind: string;
  payload: unknown;
}

export type SendSignal = (toPeerId: string, kind: string, payload: string) => Promise<unknown> | void;

/**
 * `ok`: applied, or intentionally discarded (stale, duplicate, malformed): acknowledge it. Once a remote description
 * was set the signal is `ok` even if the reply failed, since re-applying it would only fail against the new state (the
 * reply is recovered with an ICE restart). `retryable`: a transient failure before the remote description applied.
 */
export interface SignalResult {
  ok: boolean;
  retryable?: boolean;
}

const HANDLED: SignalResult = { ok: true };
const RETRYABLE: SignalResult = { ok: false, retryable: true };

interface Peer {
  id: string;
  polite: boolean;
  pc: RTCPeerConnection;
  makingOffer: boolean;
  ignoreOffer: boolean;
  settingRemoteAnswer: boolean;
  candidates: RTCIceCandidateInit[];
  queue: Promise<void>;
  audio: HTMLAudioElement;
  meter?: Meter;
  speaking: boolean;
  /** DTLS fingerprint of the last remote description; a new one means the remote rebuilt its connection. */
  fingerprint: string | null;
  /** Pending ICE restart after a "disconnected" that didn't recover on its own. */
  disconnectTimer?: ReturnType<typeof setTimeout>;
  /** A negotiation or ICE restart was held back (suspended, or a reply couldn't be sent): restart ICE on activate(). */
  needsRestart: boolean;
  /** Next resend of an offer that couldn't be sent while active (see scheduleOfferRetry). */
  offerRetryTimer?: ReturnType<typeof setTimeout>;
  /** Bumped on every setLocalDescription: a retry only resends while its generation's offer is still pending. */
  offerGen: number;
}

interface PendingSignal {
  signal: IncomingSignal;
  done: (result: SignalResult) => void;
}

interface Meter {
  stop(): void;
  level(): number;
}

const SPEAKING_LEVEL = 0.035;
const SPEAKING_HOLD_MS = 350;
const MAX_QUEUED_CANDIDATES = 64;
const MAX_PENDING_SIGNALS = 256;
/** A "disconnected" peer that hasn't recovered after this long gets an ICE restart. */
const DISCONNECT_RESTART_MS = 3_500;
/**
 * Resends of an offer that couldn't be sent while active; after the last one fails the connection is rebuilt (once per
 * peer until a send to it succeeds), then it waits for `online`, a reconnect or setPeers().
 */
const OFFER_RETRY_DELAYS_MS = [500, 1_500, 3_000];

function fingerprintOf(sdp: string | undefined): string | null {
  const match = sdp?.match(/^a=fingerprint:(.+)$/m);
  return match ? match[1].trim().toLowerCase() : null;
}

export class VoiceMesh {
  private peers = new Map<string, Peer>();
  private wanted = new Set<string>();
  private stream: MediaStream | null = null;
  private context: AudioContext | null = null;
  private localMeter: Meter | null = null;
  private meterTimer: ReturnType<typeof setInterval> | undefined;
  private lastLoud = new Map<string, number>();
  private snapshot: VoiceSnapshot = { joined: false, joining: false, muted: false, deafened: false, speaking: false, peers: {} };
  /** Bumped by every join and leave, so a microphone that arrives after leave() is released at once. */
  private joinGeneration = 0;
  private pendingSignals: PendingSignal[] = [];
  /** True once the backend confirmed our voice presence: only then are peers called and buffered signals applied. */
  private active = false;
  private iceServers: RTCIceServer[];
  /** Peers whose connection was already rebuilt because their offer couldn't be sent; cleared by a send that succeeds. */
  private rebuiltOnce = new Set<string>();
  private readonly onOnline = () => this.resumeStalled();

  constructor(
    private readonly myPeerId: string,
    private readonly send: SendSignal,
    private readonly onChange: (snapshot: VoiceSnapshot) => void,
    iceServers: RTCIceServer[],
  ) {
    this.iceServers = iceServers;
    window.addEventListener("online", this.onOnline);
  }

  get state(): VoiceSnapshot {
    return this.snapshot;
  }

  private destroyed = false;

  /**
   * Starts the microphone and calls everyone in voice. Resolves true once joined, false when leave() or destroy()
   * cancelled it while the microphone was still starting. Throws a readable error when the microphone fails.
   */
  async join(iceServers?: RTCIceServer[]): Promise<boolean> {
    if (this.destroyed) return false;
    if (this.snapshot.joined) return true;
    if (this.snapshot.joining) return false;
    if (iceServers?.length) this.iceServers = iceServers;
    const generation = ++this.joinGeneration;
    this.update({ joining: true, error: undefined });
    try {
      if (!navigator.mediaDevices?.getUserMedia) throw new Error("This browser can’t use a microphone here. Open Streamy over HTTPS.");
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
        video: false,
      });
      if (generation !== this.joinGeneration) {
        // Left (or torn down) while the microphone prompt was open: release it right away.
        for (const track of stream.getTracks()) track.stop();
        return false;
      }
      this.stream = stream;
      for (const track of stream.getAudioTracks()) track.enabled = !this.snapshot.muted;
      this.context = new AudioContext();
      void this.context.resume();
      this.localMeter = this.meter(stream) ?? null;
      this.meterTimer = setInterval(() => this.measure(), 120);
      // Peers are called (and buffered signals applied) by activate(), once the backend has our voice presence.
      this.update({ joined: true, joining: false });
      return true;
    } catch (error) {
      if (generation !== this.joinGeneration) return false;
      this.dropPendingSignals();
      this.teardown();
      const name = (error as DOMException)?.name;
      const message =
        name === "NotAllowedError"
          ? "Microphone access is blocked. Allow it in the browser’s site settings, then join again."
          : name === "NotFoundError"
            ? "No microphone found. Connect one, then join again."
            : error instanceof Error
              ? error.message
              : "Couldn’t start voice.";
      this.update({ joined: false, joining: false, error: message });
      throw new Error(message);
    }
  }

  /**
   * The backend confirmed `voiceJoined`: apply the signals buffered since join() started, then call everyone wanted.
   * Calling it again (e.g. after a rejoin re-published presence) is harmless.
   */
  activate(): void {
    if (!this.snapshot.joined || this.active) return;
    this.active = true;
    this.flushPendingSignals();
    for (const id of this.wanted) this.connect(id);
    // Negotiations held back while suspended run now, as one ICE restart per peer (it renegotiates from scratch).
    this.resumeStalled();
    this.publishPeers();
  }

  /**
   * Runs negotiations held back (suspended, offline, or a reply that couldn't be sent): an offer still waiting to go
   * out is resent (an ICE restart can't run until it is answered), anything else gets an ICE restart. Also called by the
   * room when the backend socket re-authenticates, and periodically while any peer is stalled.
   */
  resumeStalled(): void {
    if (!this.active) return;
    for (const peer of this.peers.values()) {
      if (!peer.needsRestart) continue;
      if (this.isPendingOffer(peer, peer.offerGen)) {
        if (peer.offerRetryTimer !== undefined) continue;
        peer.needsRestart = false;
        this.scheduleOfferRetry(peer, peer.offerGen);
      } else {
        this.restartHeld(peer);
      }
    }
  }

  /** Some peer's negotiation is held back, waiting for resumeStalled(). */
  get stalled(): boolean {
    for (const peer of this.peers.values()) if (peer.needsRestart) return true;
    return false;
  }

  private restartHeld(peer: Peer) {
    if (!peer.needsRestart || !this.active || this.peers.get(peer.id) !== peer || peer.pc.signalingState === "closed") return;
    peer.needsRestart = false;
    peer.pc.restartIce();
  }

  /** ICE restart now, or once activate() runs while suspended. */
  private restartIce(peer: Peer) {
    peer.needsRestart = true;
    this.restartHeld(peer);
  }

  /**
   * Our membership (and so our voice presence) was lost for a moment: stop calling peers and buffer incoming signals,
   * keeping the microphone and the live connections. activate() resumes once presence is published again.
   */
  suspend(): void {
    this.active = false;
    // Offers being resent can't go out now: activate() renegotiates them with an ICE restart instead.
    for (const peer of this.peers.values()) {
      if (peer.offerRetryTimer === undefined) continue;
      this.clearOfferRetry(peer);
      peer.needsRestart = true;
    }
  }

  flushPendingSignals(): void {
    for (const { signal, done } of this.pendingSignals.splice(0)) void this.process(signal).then(done, () => done(RETRYABLE));
  }

  private dropPendingSignals() {
    for (const { done } of this.pendingSignals.splice(0)) done(HANDLED);
  }

  /** Retries every remote audio element the browser refused to play (call from a click). */
  resumeAudio(): void {
    void this.context?.resume().catch(() => {});
    for (const peer of this.peers.values()) if (peer.audio.srcObject) this.playAudio(peer);
    this.update({ audioBlocked: false });
  }

  private playAudio(peer: Peer) {
    void peer.audio.play().then(
      () => {
        if (this.snapshot.audioBlocked && [...this.peers.values()].every((p) => !p.audio.paused || !p.audio.srcObject)) this.update({ audioBlocked: false });
      },
      (error: unknown) => {
        if ((error as DOMException)?.name === "AbortError" || this.peers.get(peer.id) !== peer) return;
        console.warn("[voice] couldn’t play remote audio", error);
        this.update({ audioBlocked: true });
      },
    );
  }

  leave(): void {
    this.joinGeneration++;
    this.active = false;
    this.wanted.clear();
    this.rebuiltOnce.clear();
    this.dropPendingSignals();
    for (const peer of this.peers.values()) void this.safeSend(peer.id, "bye", "");
    this.teardown();
    this.update({ joined: false, joining: false, speaking: false, peers: {}, audioBlocked: false });
  }

  setMuted(muted: boolean): void {
    for (const track of this.stream?.getAudioTracks() ?? []) track.enabled = !muted;
    this.update({ muted, speaking: muted ? false : this.snapshot.speaking });
  }

  setDeafened(deafened: boolean): void {
    for (const peer of this.peers.values()) peer.audio.muted = deafened;
    this.update({ deafened });
  }

  /** Remote peers currently in voice. New ones are called; ones who left are hung up. */
  setPeers(peerIds: string[]): void {
    this.wanted = new Set(peerIds.filter((id) => id && id !== this.myPeerId));
    if (!this.snapshot.joined || !this.active) return;
    for (const id of this.wanted) this.connect(id);
    for (const id of [...this.peers.keys()]) if (!this.wanted.has(id)) this.drop(id);
    for (const id of [...this.rebuiltOnce]) if (!this.wanted.has(id)) this.rebuiltOnce.delete(id);
    this.resumeStalled();
    this.publishPeers();
  }

  /** True while signals should be delivered (joined, or waiting for the microphone). */
  get accepting(): boolean {
    return this.snapshot.joined || this.snapshot.joining;
  }

  /** Resolves once the signal was applied, dropped as no longer relevant, or failed transiently. Never rejects. */
  handleSignal(signal: IncomingSignal): Promise<SignalResult> {
    if (signal.fromPeerId === this.myPeerId) return Promise.resolve(HANDLED);
    if ((this.snapshot.joining || this.snapshot.joined) && !this.active) {
      return new Promise<SignalResult>((done) => {
        this.pendingSignals.push({ signal, done });
        if (this.pendingSignals.length > MAX_PENDING_SIGNALS) {
          // Oldest first, discarded on purpose (a backlog this deep is long stale): acknowledged, never retried.
          for (const dropped of this.pendingSignals.splice(0, this.pendingSignals.length - MAX_PENDING_SIGNALS)) dropped.done(HANDLED);
        }
      });
    }
    if (!this.snapshot.joined) return Promise.resolve(HANDLED);
    return this.process(signal);
  }

  private process(signal: IncomingSignal): Promise<SignalResult> {
    if (signal.kind === "bye") {
      // In the peer's queue, so a bye never overtakes (or is overtaken by) that peer's offer/answer/ICE.
      const peer = this.peers.get(signal.fromPeerId);
      if (!peer) return Promise.resolve(HANDLED);
      peer.queue = peer.queue.then(() => {
        if (this.peers.get(signal.fromPeerId) !== peer) return;
        this.drop(signal.fromPeerId);
        this.publishPeers();
      });
      return peer.queue.then(() => HANDLED);
    }
    let payload: unknown = signal.payload;
    if (typeof payload === "string") {
      try {
        payload = payload ? JSON.parse(payload) : null;
      } catch {
        return Promise.resolve(HANDLED);
      }
    }
    const existing = this.peers.get(signal.fromPeerId);
    const offer = payload as RTCSessionDescriptionInit | null;
    if (existing && signal.kind === "offer" && offer?.type === "offer") {
      // The remote side left and came back (new DTLS identity), or this connection is dead: start over cleanly.
      const incoming = fingerprintOf(offer.sdp);
      const dead = ["failed", "closed", "disconnected"].includes(existing.pc.connectionState);
      const replaced = !!incoming && !!existing.fingerprint && incoming !== existing.fingerprint;
      if (dead || replaced) {
        const carried = existing.candidates.slice();
        this.drop(signal.fromPeerId);
        this.connect(signal.fromPeerId, carried);
      }
    }
    const peer = this.connect(signal.fromPeerId);
    // Signals for one peer apply strictly in order; a failed one never blocks the ones after it.
    const result = peer.queue
      .then(() => this.apply(peer, signal.kind, payload))
      .catch((error: unknown): SignalResult => {
        // The peer was dropped or replaced meanwhile: the signal is stale, not worth delivering again.
        if (this.peers.get(signal.fromPeerId) !== peer || !this.snapshot.joined) return HANDLED;
        console.warn("[voice] signal failed", error);
        return RETRYABLE;
      });
    peer.queue = result.then(() => undefined);
    return result;
  }

  destroy(): void {
    this.destroyed = true;
    window.removeEventListener("online", this.onOnline);
    this.leave();
  }

  // MARK: Connections

  private connect(id: string, carriedCandidates: RTCIceCandidateInit[] = []): Peer {
    const existing = this.peers.get(id);
    if (existing) return existing;
    const pc = new RTCPeerConnection({ iceServers: this.iceServers });
    const audio = new Audio();
    audio.autoplay = true;
    audio.muted = this.snapshot.deafened;
    audio.setAttribute("playsinline", "");
    const peer: Peer = {
      id,
      polite: this.myPeerId < id,
      pc,
      makingOffer: false,
      ignoreOffer: false,
      settingRemoteAnswer: false,
      candidates: carriedCandidates.slice(-MAX_QUEUED_CANDIDATES),
      queue: Promise.resolve(),
      audio,
      speaking: false,
      fingerprint: null,
      needsRestart: false,
      offerGen: 0,
    };
    this.peers.set(id, peer);
    for (const track of this.stream?.getTracks() ?? []) pc.addTrack(track, this.stream!);

    pc.onnegotiationneeded = async () => {
      // Suspended: the backend would reject (or drop) what we send. Renegotiate with an ICE restart on activate().
      if (!this.active) {
        peer.needsRestart = true;
        return;
      }
      try {
        peer.makingOffer = true;
        const gen = ++peer.offerGen;
        await pc.setLocalDescription();
        const offer = pc.localDescription;
        if (offer && !(await this.safeSend(id, offer.type, JSON.stringify(offer)))) {
          // Still active: resend it shortly (only activate() drains needsRestart, which may never run again).
          if (this.active && offer.type === "offer") this.scheduleOfferRetry(peer, gen);
          else peer.needsRestart = true;
        }
      } catch (error) {
        console.warn("[voice] offer failed", error);
      } finally {
        peer.makingOffer = false;
      }
    };
    pc.onicecandidate = ({ candidate }) => {
      if (!candidate) return;
      // Candidates gathered while suspended are lost to the remote side: gather fresh ones with an ICE restart later.
      if (!this.active) {
        peer.needsRestart = true;
        return;
      }
      void this.safeSend(id, "ice", JSON.stringify(candidate.toJSON()));
    };
    pc.ontrack = ({ track, streams }) => {
      const stream = streams[0] ?? new MediaStream([track]);
      audio.srcObject = stream;
      this.playAudio(peer);
      peer.meter?.stop();
      peer.meter = this.meter(stream);
    };
    pc.onconnectionstatechange = () => {
      const state = pc.connectionState;
      if (state !== "disconnected") {
        clearTimeout(peer.disconnectTimer);
        peer.disconnectTimer = undefined;
      }
      if (state === "failed") this.restartIce(peer);
      else if (state === "disconnected" && !peer.disconnectTimer) {
        // Often a brief network blip that recovers by itself; if not, restart ICE before it decays to "failed".
        peer.disconnectTimer = setTimeout(() => {
          peer.disconnectTimer = undefined;
          if (this.peers.get(id) === peer && pc.connectionState === "disconnected") this.restartIce(peer);
        }, DISCONNECT_RESTART_MS);
      }
      this.publishPeers();
    };
    this.publishPeers();
    return peer;
  }

  private async apply(peer: Peer, kind: string, payload: unknown): Promise<SignalResult> {
    const { pc } = peer;
    if (pc.signalingState === "closed") return HANDLED;
    if (kind === "offer" || kind === "answer" || kind === "description") {
      const description = payload as RTCSessionDescriptionInit;
      if (!description?.type) return HANDLED;
      // An answer with no offer of ours outstanding is a duplicate or stale one: applying it can never succeed.
      if (description.type === "answer" && pc.signalingState === "stable") return HANDLED;
      const readyForOffer = !peer.makingOffer && (pc.signalingState === "stable" || peer.settingRemoteAnswer);
      const collision = description.type === "offer" && !readyForOffer;
      peer.ignoreOffer = !peer.polite && collision;
      if (peer.ignoreOffer) return HANDLED;
      peer.settingRemoteAnswer = description.type === "answer";
      try {
        await pc.setRemoteDescription(description);
      } finally {
        peer.settingRemoteAnswer = false;
      }
      peer.fingerprint = fingerprintOf(description.sdp) ?? peer.fingerprint;
      // Candidates held back (before the first description, or from an ICE restart) are tried now; ones that still
      // don't fit this description are dropped.
      for (const candidate of peer.candidates.splice(0)) await pc.addIceCandidate(candidate).catch(() => {});
      if (description.type === "offer") {
        // The remote offer is applied, so this signal is handled whatever happens to our answer; a failed answer is
        // recovered with an ICE restart instead of re-delivering an offer that no longer applies.
        try {
          peer.offerGen++;
          await pc.setLocalDescription();
          if (pc.localDescription && !(await this.safeSend(peer.id, pc.localDescription.type, JSON.stringify(pc.localDescription)))) {
            this.restartIce(peer);
          }
        } catch (error) {
          console.warn("[voice] answer failed after applying the offer", error);
          this.restartIce(peer);
        }
      }
      return HANDLED;
    }
    if (kind === "ice" || kind === "candidate") {
      const candidate = payload as RTCIceCandidateInit;
      if (!candidate) return HANDLED;
      // Candidates that arrive before the offer/answer wait until there is a remote description.
      if (!pc.remoteDescription) {
        this.queueCandidate(peer, candidate);
        return HANDLED;
      }
      try {
        await pc.addIceCandidate(candidate);
      } catch (error) {
        if (peer.ignoreOffer) return HANDLED;
        // Most often a candidate from an ICE restart that beat its offer here: keep it for the next description.
        this.queueCandidate(peer, candidate);
        console.warn("[voice] candidate held for the next description", error);
      }
    }
    return HANDLED;
  }

  /**
   * Resends our unanswered offer (500ms, 1.5s, then 3s later) while the mesh is active and no newer negotiation
   * replaced it (tracked by `offerGen`, since ICE gathering rewrites the SDP of the same offer); each resend carries the
   * latest local description. Once all three fail, the connection is rebuilt and renegotiated from scratch, but only once
   * until a send to that peer succeeds: after that it waits (needsRestart) for `online`, a reconnect or setPeers()
   * instead of rebuilding every few seconds while offline.
   */
  private scheduleOfferRetry(peer: Peer, gen: number, attempt = 0) {
    this.clearOfferRetry(peer);
    if (!this.isPendingOffer(peer, gen)) return;
    if (attempt >= OFFER_RETRY_DELAYS_MS.length) {
      if (this.rebuiltOnce.has(peer.id)) {
        peer.needsRestart = true;
        return;
      }
      this.rebuiltOnce.add(peer.id);
      this.rebuild(peer);
      return;
    }
    peer.offerRetryTimer = setTimeout(async () => {
      peer.offerRetryTimer = undefined;
      if (!this.active || !this.isPendingOffer(peer, gen)) return;
      const offer = peer.pc.localDescription!;
      if (await this.safeSend(peer.id, offer.type, JSON.stringify(offer))) return;
      if (!this.isPendingOffer(peer, gen)) return;
      if (!this.active) {
        peer.needsRestart = true;
        return;
      }
      this.scheduleOfferRetry(peer, gen, attempt + 1);
    }, OFFER_RETRY_DELAYS_MS[attempt]);
  }

  /** `peer` is still live and the offer from negotiation `gen` is still its pending, unanswered local description. */
  private isPendingOffer(peer: Peer, gen: number): boolean {
    const { pc } = peer;
    return (
      this.peers.get(peer.id) === peer &&
      peer.offerGen === gen &&
      pc.signalingState === "have-local-offer" &&
      pc.localDescription?.type === "offer"
    );
  }

  private clearOfferRetry(peer: Peer) {
    clearTimeout(peer.offerRetryTimer);
    peer.offerRetryTimer = undefined;
  }

  /** Replaces the peer's connection with a fresh one (its new offer goes out via onnegotiationneeded). */
  private rebuild(peer: Peer) {
    const id = peer.id;
    this.drop(id);
    if (this.active && this.snapshot.joined && this.wanted.has(id)) this.connect(id);
    this.publishPeers();
  }

  private queueCandidate(peer: Peer, candidate: RTCIceCandidateInit) {
    peer.candidates.push(candidate);
    if (peer.candidates.length > MAX_QUEUED_CANDIDATES) peer.candidates.splice(0, peer.candidates.length - MAX_QUEUED_CANDIDATES);
  }

  private drop(id: string) {
    const peer = this.peers.get(id);
    if (!peer) return;
    peer.meter?.stop();
    clearTimeout(peer.disconnectTimer);
    this.clearOfferRetry(peer);
    peer.pc.onnegotiationneeded = peer.pc.onicecandidate = peer.pc.ontrack = peer.pc.onconnectionstatechange = null;
    peer.pc.close();
    peer.audio.srcObject = null;
    this.peers.delete(id);
    this.lastLoud.delete(id);
  }

  private teardown() {
    for (const id of [...this.peers.keys()]) this.drop(id);
    clearInterval(this.meterTimer);
    this.localMeter?.stop();
    this.localMeter = null;
    for (const track of this.stream?.getTracks() ?? []) track.stop();
    this.stream = null;
    void this.context?.close().catch(() => {});
    this.context = null;
  }

  /** True once sent; a failure is logged, never thrown. */
  private async safeSend(to: string, kind: string, payload: string): Promise<boolean> {
    try {
      await this.send(to, kind, payload);
      // Signaling reaches this peer again: a later failed offer may rebuild its connection once more.
      this.rebuiltOnce.delete(to);
      return true;
    } catch (error) {
      console.warn("[voice] couldn’t send signal", error);
      return false;
    }
  }

  // MARK: Speaking indicator

  private meter(stream: MediaStream): Meter | undefined {
    const context = this.context;
    if (!context) return undefined;
    try {
      const source = context.createMediaStreamSource(stream);
      const analyser = context.createAnalyser();
      analyser.fftSize = 512;
      analyser.smoothingTimeConstant = 0.4;
      source.connect(analyser);
      const data = new Uint8Array(analyser.fftSize);
      return {
        stop: () => source.disconnect(),
        level: () => {
          analyser.getByteTimeDomainData(data);
          let sum = 0;
          for (const value of data) {
            const sample = (value - 128) / 128;
            sum += sample * sample;
          }
          return Math.sqrt(sum / data.length);
        },
      };
    } catch {
      return undefined;
    }
  }

  private measure() {
    const now = Date.now();
    const loud = (key: string, level: number) => {
      if (level > SPEAKING_LEVEL) this.lastLoud.set(key, now);
      return now - (this.lastLoud.get(key) ?? 0) < SPEAKING_HOLD_MS;
    };
    let changed = false;
    const speaking = !this.snapshot.muted && !!this.localMeter && loud("__self", this.localMeter.level());
    if (speaking !== this.snapshot.speaking) changed = true;
    for (const peer of this.peers.values()) {
      const next = !!peer.meter && loud(peer.id, peer.meter.level());
      if (next !== peer.speaking) {
        peer.speaking = next;
        changed = true;
      }
    }
    if (changed) {
      this.snapshot = { ...this.snapshot, speaking };
      this.publishPeers();
    }
  }

  private publishPeers() {
    const peers: Record<string, VoicePeer> = {};
    for (const peer of this.peers.values()) peers[peer.id] = { state: peer.pc.connectionState, speaking: peer.speaking };
    if (this.snapshot.joined) for (const id of this.wanted) peers[id] ??= { state: "waiting", speaking: false };
    this.update({ peers });
  }

  private update(patch: Partial<VoiceSnapshot>) {
    this.snapshot = { ...this.snapshot, ...patch };
    this.onChange(this.snapshot);
  }
}
