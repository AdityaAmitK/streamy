/**
 * Full-mesh WebRTC audio over Convex signaling, using the Perfect Negotiation pattern.
 * `public/voice-bridge.html` runs the same logic for the Mac and iOS apps, so every platform shares one mesh.
 *
 * Signal kinds (matching `watchParty:sendSignal`): "offer" / "answer" (payload: JSON RTCSessionDescriptionInit),
 * "ice" (payload: JSON RTCIceCandidateInit), "bye" (payload: ""). Payloads are always JSON strings.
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
}

export interface IncomingSignal {
  id?: string;
  fromPeerId: string;
  kind: string;
  payload: unknown;
}

export type SendSignal = (toPeerId: string, kind: string, payload: string) => Promise<unknown> | void;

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
}

interface Meter {
  stop(): void;
  level(): number;
}

const SPEAKING_LEVEL = 0.035;
const SPEAKING_HOLD_MS = 350;

export class VoiceMesh {
  private peers = new Map<string, Peer>();
  private wanted = new Set<string>();
  private stream: MediaStream | null = null;
  private context: AudioContext | null = null;
  private localMeter: Meter | null = null;
  private meterTimer: ReturnType<typeof setInterval> | undefined;
  private lastLoud = new Map<string, number>();
  private snapshot: VoiceSnapshot = { joined: false, joining: false, muted: false, deafened: false, speaking: false, peers: {} };

  constructor(
    private readonly myPeerId: string,
    private readonly send: SendSignal,
    private readonly onChange: (snapshot: VoiceSnapshot) => void,
    private readonly iceServers: RTCIceServer[],
  ) {}

  get state(): VoiceSnapshot {
    return this.snapshot;
  }

  async join(): Promise<void> {
    if (this.snapshot.joined || this.snapshot.joining) return;
    this.update({ joining: true, error: undefined });
    try {
      if (!navigator.mediaDevices?.getUserMedia) throw new Error("This browser can’t use a microphone here. Open Streamy over HTTPS.");
      this.stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
        video: false,
      });
      for (const track of this.stream.getAudioTracks()) track.enabled = !this.snapshot.muted;
      this.context = new AudioContext();
      void this.context.resume();
      this.localMeter = this.meter(this.stream) ?? null;
      this.meterTimer = setInterval(() => this.measure(), 120);
      this.update({ joined: true, joining: false });
      for (const id of this.wanted) this.connect(id);
    } catch (error) {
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

  leave(): void {
    for (const peer of this.peers.values()) void this.safeSend(peer.id, "bye", "");
    this.teardown();
    this.update({ joined: false, joining: false, speaking: false, peers: {} });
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
    if (!this.snapshot.joined) return;
    for (const id of this.wanted) this.connect(id);
    for (const id of [...this.peers.keys()]) if (!this.wanted.has(id)) this.drop(id);
    this.publishPeers();
  }

  handleSignal(signal: IncomingSignal): void {
    if (!this.snapshot.joined || signal.fromPeerId === this.myPeerId) return;
    if (signal.kind === "bye") {
      this.drop(signal.fromPeerId);
      this.publishPeers();
      return;
    }
    const peer = this.connect(signal.fromPeerId);
    let payload: unknown = signal.payload;
    if (typeof payload === "string") {
      try {
        payload = payload ? JSON.parse(payload) : null;
      } catch {
        return;
      }
    }
    // Signals for one peer apply strictly in order.
    peer.queue = peer.queue.then(() => this.apply(peer, signal.kind, payload)).catch((error) => console.warn("[voice] signal failed", error));
  }

  destroy(): void {
    this.leave();
  }

  // MARK: Connections

  private connect(id: string): Peer {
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
      candidates: [],
      queue: Promise.resolve(),
      audio,
      speaking: false,
    };
    this.peers.set(id, peer);
    for (const track of this.stream?.getTracks() ?? []) pc.addTrack(track, this.stream!);

    pc.onnegotiationneeded = async () => {
      try {
        peer.makingOffer = true;
        await pc.setLocalDescription();
        if (pc.localDescription) await this.safeSend(id, pc.localDescription.type, JSON.stringify(pc.localDescription));
      } catch (error) {
        console.warn("[voice] offer failed", error);
      } finally {
        peer.makingOffer = false;
      }
    };
    pc.onicecandidate = ({ candidate }) => {
      if (candidate) void this.safeSend(id, "ice", JSON.stringify(candidate.toJSON()));
    };
    pc.ontrack = ({ track, streams }) => {
      const stream = streams[0] ?? new MediaStream([track]);
      audio.srcObject = stream;
      void audio.play().catch(() => {});
      peer.meter?.stop();
      peer.meter = this.meter(stream);
    };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === "failed") pc.restartIce();
      this.publishPeers();
    };
    this.publishPeers();
    return peer;
  }

  private async apply(peer: Peer, kind: string, payload: unknown) {
    const { pc } = peer;
    if (pc.signalingState === "closed") return;
    if (kind === "offer" || kind === "answer" || kind === "description") {
      const description = payload as RTCSessionDescriptionInit;
      if (!description?.type) return;
      const readyForOffer = !peer.makingOffer && (pc.signalingState === "stable" || peer.settingRemoteAnswer);
      const collision = description.type === "offer" && !readyForOffer;
      peer.ignoreOffer = !peer.polite && collision;
      if (peer.ignoreOffer) return;
      peer.settingRemoteAnswer = description.type === "answer";
      await pc.setRemoteDescription(description);
      peer.settingRemoteAnswer = false;
      for (const candidate of peer.candidates.splice(0)) await pc.addIceCandidate(candidate).catch(() => {});
      if (description.type === "offer") {
        await pc.setLocalDescription();
        if (pc.localDescription) await this.safeSend(peer.id, pc.localDescription.type, JSON.stringify(pc.localDescription));
      }
    } else if (kind === "ice" || kind === "candidate") {
      const candidate = payload as RTCIceCandidateInit;
      if (!candidate) return;
      // Candidates that arrive before the offer/answer wait until there is a remote description.
      if (!pc.remoteDescription) {
        peer.candidates.push(candidate);
        return;
      }
      try {
        await pc.addIceCandidate(candidate);
      } catch (error) {
        if (!peer.ignoreOffer) throw error;
      }
    }
  }

  private drop(id: string) {
    const peer = this.peers.get(id);
    if (!peer) return;
    peer.meter?.stop();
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

  private async safeSend(to: string, kind: string, payload: string) {
    try {
      await this.send(to, kind, payload);
    } catch (error) {
      console.warn("[voice] couldn’t send signal", error);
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
