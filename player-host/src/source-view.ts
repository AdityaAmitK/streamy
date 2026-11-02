import { WebContentsView, type Session, type WebFrameMain } from 'electron';
import { join } from 'node:path';
import { owns, safeURL, type SourceDefinition } from './sources';

/** The primary video as reported by preload.ts (same fields as the Swift `VideoState`). */
export interface VideoState {
  frameID: string;
  area: number;
  hasVideo: boolean;
  playing: boolean;
  [key: string]: unknown;
}

export interface SourceViewEvents {
  page(view: SourceView, url: URL, title: string): void;
  video(view: SourceView, state: VideoState): void;
  enterFullscreen(view: SourceView): void;
  leaveFullscreen(view: SourceView): void;
  issue(view: SourceView, message: string): void;
}

/**
 * One source's persistent Chromium page, the counterpart of `ServiceWebController`. The view is
 * created once and kept alive across source switches and presentation changes, so a source never
 * reloads or loses its session when the user moves between sources or in and out of fullscreen.
 */
export class SourceView {
  readonly view: WebContentsView;
  private frames = new Map<string, { frame: WebFrameMain; state: VideoState }>();
  private activeFrameKey: string | null = null;
  private videoState: VideoState | null = null;

  constructor(
    readonly source: SourceDefinition,
    session: Session,
    private readonly events: SourceViewEvents,
    private fill: boolean,
  ) {
    this.view = new WebContentsView({
      webPreferences: {
        session,
        preload: join(__dirname, 'preload.js'),
        sandbox: true,
        contextIsolation: true,
        nodeIntegration: false,
        // Load the observational preload in every frame: several providers play inside iframes.
        nodeIntegrationInSubFrames: true,
        webSecurity: true,
        // The core of the design: Chromium owns HTML fullscreen; the window is presented by DisplayPresenter.
        disableHtmlFullscreenWindowResize: true,
        // WKWebView parity: mediaTypesRequiringUserActionForPlayback = [].
        autoplayPolicy: 'no-user-gesture-required',
        spellcheck: false,
        backgroundThrottling: true,
      },
    });
    this.view.setBackgroundColor('#000000');
    const contents = this.view.webContents;
    contents.on('enter-html-full-screen', () => this.events.enterFullscreen(this));
    contents.on('leave-html-full-screen', () => this.events.leaveFullscreen(this));
    contents.on('page-title-updated', () => this.reportPage());
    contents.on('did-navigate', () => this.reportPage());
    contents.on('did-navigate-in-page', (_event, _url, isMainFrame) => { if (isMainFrame) this.reportPage(); });
    contents.on('did-start-loading', () => this.reportPage());
    contents.on('did-stop-loading', () => this.reportPage());
    contents.on('did-start-navigation', (details) => {
      if (details.isMainFrame && !details.isSameDocument) {
        const hadVideo = this.videoState?.hasVideo === true;
        this.frames.clear(); this.activeFrameKey = null; this.videoState = null;
        // The parent must not keep showing the previous document's video (ServiceWebDelegate.onNavigation parity).
        if (hadVideo) this.events.video(this, emptyState());
      }
    });
    contents.on('did-fail-load', (_event, code, description, url, isMainFrame) => {
      // -3 is ERR_ABORTED: a navigation replaced by another, not a failure.
      if (!isMainFrame || code === -3) return;
      const offline = [-21, -100, -101, -102, -104, -105, -106, -109, -118, -130, -137].includes(code);
      this.events.issue(this, offline
        ? 'The connection was interrupted. Reconnect, then retry this title.'
        : `This page could not load (${description || code}). Retry, or open it in a browser.`);
      console.warn(`[${this.source.id}] load failed ${code} ${description} ${url}`);
    });
    contents.on('render-process-gone', (_event, details) => {
      this.frames.clear(); this.activeFrameKey = null; this.videoState = null;
      this.events.video(this, emptyState());
      if (details.reason !== 'clean-exit') this.events.issue(this, `The player stopped unexpectedly (${details.reason}). Retry to reopen this title.`);
    });
  }

  get contents(): Electron.WebContents { return this.view.webContents; }
  get video(): VideoState | null { return this.videoState; }

  currentURL(): URL | null {
    return safeURL(this.contents.getURL());
  }

  load(url: URL): void {
    if (!owns(this.source, url)) return;
    void this.contents.loadURL(url.href).catch((error: Error) => console.warn(`[${this.source.id}] loadURL:`, error.message));
  }

  navigate(action: string): void {
    const history = this.contents.navigationHistory;
    switch (action) {
      case 'back': if (history.canGoBack()) history.goBack(); break;
      case 'forward': if (history.canGoForward()) history.goForward(); break;
      case 'reload': this.contents.reload(); break;
      case 'stop': this.contents.stop(); break;
    }
  }

  setFill(fill: boolean): void {
    this.fill = fill;
    this.configureFrames();
  }

  /** Inactive sources pause their media, as `WebViewStore` suspends sources that are not shown. */
  setActive(active: boolean): void {
    // Picture in Picture keeps playing while another source is shown (WebViewStore.selectInternally).
    if (!active && this.videoState?.playing && this.videoState.pictureInPicture !== true) void this.command('pause');
    this.configureFrames(active);
  }

  /** From preload `streamy:ready`. */
  frameReady(frame: WebFrameMain): void {
    frame.send('streamy:configure', { fill: this.fill });
  }

  /** From preload `streamy:video`. Picks the active frame the same way `ServiceWebController.receiveVideo` does. */
  receiveVideo(frame: WebFrameMain, body: unknown): void {
    const state = parseState(body);
    if (!state) return;
    const key = `${frame.processId}:${frame.routingId}`;
    if (this.frames.size >= 32 && !this.frames.has(key)) {
      const stale = [...this.frames.keys()].find((candidate) => candidate !== this.activeFrameKey);
      if (stale) this.frames.delete(stale);
    }
    this.frames.set(key, { frame, state });
    const current = this.videoState;
    if (state.hasVideo) {
      if (current?.hasVideo && this.activeFrameKey !== key) {
        if (current.playing && !state.playing) return;
        if (current.playing === state.playing && current.area > state.area) return;
      }
      this.activeFrameKey = key;
    } else if (current?.hasVideo && this.activeFrameKey !== key) {
      return;
    }
    if (frame.parent) state.pageURL = this.contents.getURL();
    this.videoState = state;
    this.events.video(this, state);
  }

  /**
   * Playback commands run in the frame that owns the primary video, with a user gesture so Chromium
   * allows Picture in Picture and fullscreen requests. Returns a user-facing message, or null.
   */
  async command(action: string, value = 0): Promise<string | null> {
    const frame = this.activeFrame() ?? this.contents.mainFrame;
    if (!frame || frame.isDestroyed()) return 'No accessible video was found. Use the service’s player controls.';
    const script = `(${pageCommand.toString()})(${JSON.stringify(action)}, ${JSON.stringify(Number.isFinite(value) ? value : 0)}, ${this.videoState?.isLive === true})`;
    try {
      const result: unknown = await frame.executeJavaScript(script, true);
      return typeof result === 'string' ? result : null;
    } catch {
      return 'The player did not respond. Use the service’s controls.';
    }
  }

  private activeFrame(): WebFrameMain | null {
    const entry = this.activeFrameKey ? this.frames.get(this.activeFrameKey) : undefined;
    return entry && !entry.frame.isDestroyed() ? entry.frame : null;
  }

  private configureFrames(active?: boolean): void {
    if (this.contents.isDestroyed()) return;
    const config: Record<string, boolean> = { fill: this.fill };
    if (active !== undefined) config.active = active;
    for (const frame of this.contents.mainFrame.framesInSubtree) {
      if (!frame.isDestroyed()) frame.send('streamy:configure', config);
    }
  }

  private reportPage(): void {
    const url = this.currentURL();
    if (url) this.events.page(this, url, this.contents.getTitle());
  }
}

function emptyState(): VideoState {
  return { kind: 'state', frameID: '', area: 0, hasVideo: false, playing: false };
}

function parseState(body: unknown): VideoState | null {
  if (typeof body !== 'object' || body === null) return null;
  const record = body as Record<string, unknown>;
  if (record.kind !== 'state' || typeof record.frameID !== 'string') return null;
  const area = typeof record.area === 'number' && Number.isFinite(record.area) ? Math.max(0, record.area) : 0;
  return { ...record, frameID: record.frameID, area, hasVideo: record.hasVideo === true, playing: record.playing === true };
}

/**
 * Serialized into the page by `SourceView.command`; it must not reference anything outside itself.
 * It acts on the video preload.ts marked as primary. Fullscreen uses the standard API on the
 * provider's player box, so Chromium — not Streamy — performs the fullscreen.
 */
async function pageCommand(action: string, value: number, isLive: boolean): Promise<string | null> {
  const video = document.querySelector<HTMLVideoElement>('video[data-streamy-primary]');
  if (action === 'exitFullscreen') {
    if (document.fullscreenElement) await document.exitFullscreen();
    return null;
  }
  if (!video) return 'No accessible video was found. Use the service’s player controls.';
  try {
    switch (action) {
      case 'toggle': if (video.paused) await video.play(); else video.pause(); break;
      case 'play': await video.play(); break;
      case 'pause': video.pause(); break;
      case 'seek':
      case 'position': {
        if (!video.seekable.length) return 'This video cannot be seeked yet.';
        const target = action === 'seek' ? video.currentTime + value : value;
        const end = video.seekable.end(video.seekable.length - 1);
        video.currentTime = Math.min(end, Math.max(video.seekable.start(0), target));
        break;
      }
      case 'live': {
        if (!(isLive || video.duration === Infinity) || !video.seekable.length) return 'This player does not expose a live seek range.';
        const last = video.seekable.length - 1;
        if (video.seekable.end(last) > video.currentTime + 86400) return 'This player does not expose a live seek range. Use the service’s LIVE control.';
        video.currentTime = Math.max(video.seekable.start(last), video.seekable.end(last) - 1);
        await video.play();
        break;
      }
      case 'volume': video.volume = Math.min(1, Math.max(0, value)); video.muted = false; break;
      case 'mute': video.muted = !video.muted; break;
      case 'captions': {
        const tracks = Array.from(video.textTracks).filter((track) => track.kind === 'captions' || track.kind === 'subtitles');
        if (!tracks.length) return 'Captions are controlled by this service’s player.';
        const showing = tracks.some((track) => track.mode === 'showing');
        tracks.forEach((track, index) => { track.mode = !showing && index === 0 ? 'showing' : 'disabled'; });
        break;
      }
      case 'pip':
        if (document.pictureInPictureElement) await document.exitPictureInPicture();
        else if (document.pictureInPictureEnabled) await video.requestPictureInPicture();
        else return 'This player does not offer Picture in Picture.';
        break;
      case 'fullscreen': {
        if (document.fullscreenElement) { await document.exitFullscreen(); break; }
        // The provider's player box: the highest ancestor that still closely wraps the video, so the
        // provider's own controls are inside the fullscreen element. Provider buttons remain the
        // preferred entry; this only picks a target for the app's menu command.
        const rect = video.getBoundingClientRect();
        let target: Element = video.parentElement ?? video;
        for (let element = video.parentElement; element && element !== document.body && element !== document.documentElement; element = element.parentElement) {
          const box = element.getBoundingClientRect();
          if (box.left > rect.left + 2 || box.top > rect.top + 2 || box.right < rect.right - 2 || box.bottom < rect.bottom - 2) continue;
          if (box.width * box.height > rect.width * rect.height * 1.5) break;
          target = element;
        }
        await target.requestFullscreen();
        break;
      }
      default: return 'Unsupported playback action.';
    }
    return null;
  } catch {
    if (action === 'pip') return 'This service blocks Picture in Picture.';
    return 'The service did not allow this action. Use its player controls.';
  }
}
