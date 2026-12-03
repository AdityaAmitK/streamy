import { app, BrowserWindow, components, dialog, session, shell } from 'electron';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { AdGuardEngine } from '../../player-host/src/adguard';
import { BUILT_IN_SOURCES, owns } from '../../player-host/src/sources';
import { isAuthURL, PARTY_CODE } from './routes';

export function streamingURL(raw: string): URL | undefined {
  const url = URL.parse(raw);
  if (url?.protocol !== 'https:' || url.username || url.password || url.port || isAuthURL(raw)) return;
  if (BUILT_IN_SOURCES.some((source) => owns(source, url))) return url;
}

function mediaKey(raw: string): string | undefined {
  const url = streamingURL(raw);
  if (!url) return;
  const source = BUILT_IN_SOURCES.find((candidate) => owns(candidate, url))?.id;
  const parts = url.pathname.split('/').filter(Boolean);
  let id: string | undefined;
  if (source === 'youtube') {
    if (url.hostname === 'youtu.be' || url.hostname.endsWith('.youtu.be')) id = parts[0];
    else if (parts[0] === 'watch') id = url.searchParams.get('v') || undefined;
    else if (['shorts', 'live', 'embed'].includes(parts[0])) id = parts[1];
  } else if (source === 'netflix') {
    const route = parts.findIndex((part) => part === 'watch' || part === 'title');
    if (route >= 0 && /^\d+$/.test(parts[route + 1] ?? '')) id = `${parts[route]}/${parts[route + 1]}`;
  } else if (source === 'primevideo') {
    const route = parts.findIndex((part) => part === 'detail' || part === 'dp');
    if (route >= 0) {
      const tracking = parts.findIndex((part, index) => index > route && part.startsWith('ref='));
      const titlePath = parts.slice(route + 1, tracking >= 0 ? tracking : undefined);
      id = (titlePath.at(-1) ?? parts[route - 1])?.toLowerCase();
    }
  } else if (source === 'jiohotstar') {
    id = parts.reverse().find((part) => /^\d{7,}$/.test(part));
  }
  if (id) return `${source}:${id}`;
  return url.origin + url.pathname.replace(/\/+$/, '');
}

function watchKind(url: string, media: string | undefined): string | undefined {
  if (media?.startsWith('netflix:watch/')) return 'netflix';
  if (media?.startsWith('jiohotstar:') && /\/watch\/?$/i.test(URL.parse(url)?.pathname ?? '')) return 'jiohotstar';
}

type PlaybackProgress = { currentTime: number; duration: number; paused: boolean; at: number };

const playbackPermissions = new Set(['fullscreen', 'mediaKeySystem', 'storage-access', 'top-level-storage-access', 'speaker-selection']);

function netflixSeekScript(): string | null {
  const path = app.isPackaged ? 'vendor/netflix-seek.js' : '../extension/netflix-seek.js';
  try {
    return readFileSync(join(app.getAppPath(), path), 'utf8');
  } catch {
    return null;
  }
}

export class Player {
  private window: BrowserWindow | null = null;
  private openedURL: URL | undefined;
  private party: { code: string; media: string; mediaUrl: string; netflixWatch?: string; previousMedia?: string } | undefined;
  private attached = false;
  private lastPlayback: PlaybackProgress | undefined;
  private mismatch: { media: string; url: string; advanced: boolean; reported: boolean; reportedProgress: boolean; lastReportedAt?: number } | undefined;
  private readonly profile = session.fromPartition('persist:streamy-player');
  private readonly adGuard = new AdGuardEngine();
  private widevine: Promise<unknown> | undefined;

  constructor(private readonly owner: BrowserWindow) {
    // Keep the current platform and Chromium version while removing Electron branding.
    this.profile.setUserAgent(this.profile.getUserAgent().replace(/\s(?:Streamy|streamy-windows|Electron)\/[^ ]+/gi, ''));
    this.profile.setPermissionRequestHandler((contents, permission, callback) => {
      callback(contents === this.window?.webContents && playbackPermissions.has(permission));
    });
    this.profile.setPermissionCheckHandler((contents, permission) => {
      return contents === this.window?.webContents && playbackPermissions.has(permission);
    });
    this.profile.setDevicePermissionHandler(() => false);
    this.profile.webRequest.onBeforeRequest({ urls: ['https://*/*', 'http://*/*'] }, (details, callback) => {
      const page = details.webContents?.getURL() || details.referrer;
      callback({ cancel: !!streamingURL(page) && this.adGuard.shouldBlock(details.url, page, details.resourceType) });
    });
  }

  private notify(message: object): void {
    if (!this.owner.isDestroyed()) this.owner.webContents.send('streamy:party', message);
  }

  private setAttached(attached: boolean): void {
    if (this.attached === attached) return;
    this.attached = attached;
    this.notify({ type: attached ? 'TAB_ATTACHED' : 'TAB_DETACHED' });
  }

  private matchesPartyMedia(media: string | undefined): boolean {
    return media !== undefined && media === this.party?.media;
  }

  private canStartNetflixWatch(media: string | undefined): media is string {
    const party = this.party;
    return !!party?.media.startsWith('netflix:title/') && !party.netflixWatch &&
      !!media?.startsWith('netflix:watch/') && media !== party.previousMedia &&
      (this.attached || (!!this.openedURL && mediaKey(this.openedURL.href) === party.media));
  }

  private refreshAttachment(): void {
    const contents = this.window?.webContents;
    this.setAttached(!!contents && !contents.isLoadingMainFrame() && this.matchesPartyMedia(mediaKey(contents.getURL())));
  }

  private clearMismatch(): void {
    if (this.mismatch?.reported && !this.attached) this.notify({ type: 'TAB_DETACHED' });
    this.mismatch = undefined;
  }

  private updatePartyMedia(code: string, media: string, mediaUrl: string): void {
    const previous = this.party?.code === code ? this.party : undefined;
    if (previous?.media === media) {
      previous.mediaUrl = mediaUrl;
      this.refreshAttachment();
      return;
    }

    const contents = this.window?.webContents;
    const playerMedia = mediaKey(this.openedURL?.href ?? contents?.getURL() ?? '');
    const shouldFollow = !!previous && playerMedia !== media &&
      (this.matchesPartyMedia(playerMedia) || (playerMedia !== undefined && playerMedia === previous.netflixWatch));
    this.leaveParty();
    this.party = { code, media, mediaUrl, previousMedia: previous?.netflixWatch ?? previous?.media };
    if (shouldFollow) this.open(mediaUrl);
    else this.refreshAttachment();
  }

  leaveParty(): void {
    this.party = undefined;
    this.lastPlayback = undefined;
    this.clearMismatch();
    this.setAttached(false);
  }

  close(): void {
    this.window?.destroy();
  }

  receivePartyMessage(raw: unknown): void {
    if (!raw || typeof raw !== 'object') return;
    const { type, code, mediaUrl, url, action, value, commandId, requestId, mediaKey: cmdMediaKey } = raw as Record<string, unknown>;
    if ((type === 'PARTY_REGISTER' || type === 'PARTY_UPDATE_MEDIA') && typeof code === 'string' && PARTY_CODE.test(code)) {
      const media = typeof mediaUrl === 'string' ? mediaKey(mediaUrl) : undefined;
      const allowed = type === 'PARTY_REGISTER' || code === this.party?.code;
      const ok = allowed && !!media;
      if (ok && typeof mediaUrl === 'string') this.updatePartyMedia(code, media, mediaUrl);
      else if (type === 'PARTY_REGISTER') this.leaveParty();
      if (typeof requestId === 'string') {
        this.notify({ type: 'RESPONSE', requestId, response: { ok, mediaKey: ok ? media : undefined } });
      }
    } else if (type === 'LEAVE_PARTY' && code === this.party?.code) {
      this.leaveParty();
    } else if (type === 'OPEN_MEDIA' && this.party && code === this.party.code && typeof url === 'string') {
      const ok = mediaKey(url) === this.party.media;
      if (ok) this.open(url);
      if (typeof requestId === 'string') {
        this.notify({ type: 'RESPONSE', requestId, response: { ok, mediaKey: ok ? this.party.media : undefined } });
      }
    } else if (type === 'SYNC_COMMAND' && this.attached && this.party) {
      if (typeof cmdMediaKey === 'string' && cmdMediaKey !== this.party.media) {
        if (typeof commandId === 'string' && typeof action === 'string') {
          this.notify({ type: 'SYNC_RESULT', action, commandId, ok: false, reason: 'media_mismatch' });
        }
        return;
      }
      const contents = this.window?.webContents;
      if (!contents || contents.isLoadingMainFrame() || !this.matchesPartyMedia(mediaKey(contents.getURL()))) return;
      const valid = action === 'play' || action === 'pause' ||
        (typeof value === 'number' && Number.isFinite(value) &&
          ((action === 'seek' && value >= 0) || (action === 'rate' && value >= 0.25 && value <= 4)));
      if (valid) contents.send('streamy:control', { action, value, commandId: typeof commandId === 'string' ? commandId : undefined });
    }
  }

  private playerNavigated(url: string): void {
    const party = this.party;
    const media = mediaKey(url);
    if (!party || (media && this.mismatch?.media === media)) return;
    this.clearMismatch();
    // Remember the first episode reached from the title so the player can follow the room's eventual media update.
    if (this.canStartNetflixWatch(media)) party.netflixWatch = media;
    const kind = watchKind(url, media);
    if (this.matchesPartyMedia(media)) {
      if (!kind) this.lastPlayback = undefined;
      return;
    }

    const before = this.lastPlayback;
    this.lastPlayback = undefined;
    this.setAttached(false);
    if (!media || !kind || kind !== watchKind(party.mediaUrl, party.netflixWatch ?? party.media)) return;

    const startsNetflixWatch = media === party.netflixWatch;
    const advanced = startsNetflixWatch || (media !== party.previousMedia && !!before && !before.paused &&
      Date.now() - before.at <= 30_000 && before.duration > 60 && before.currentTime / before.duration >= 0.85 &&
      before.duration - before.currentTime <= Math.max(180, 0.1 * before.duration));
    const actualUrl = startsNetflixWatch ? `https://www.netflix.com/${media.slice('netflix:'.length)}` : url;
    this.mismatch = { media, url: actualUrl, advanced, reported: false, reportedProgress: false };
  }

  private playerState(contents: BrowserWindow['webContents'], url: string, state: Record<string, unknown>): void {
    const party = this.party;
    if (!party) return;
    const media = mediaKey(url);
    const isPlaybackReport = state.type === 'PLAYER_STATE' || state.type === 'MEDIA_EVENT';
    const progress: PlaybackProgress = {
      currentTime: typeof state.currentTime === 'number' && Number.isFinite(state.currentTime) ? state.currentTime : 0,
      duration: typeof state.duration === 'number' && Number.isFinite(state.duration) ? state.duration : 0,
      paused: state.paused !== false,
      at: Date.now(),
    };
    const ad = state.ad || state.adPlaying;
    const ready = isPlaybackReport && state.ready === true;

    if (this.matchesPartyMedia(media)) {
      if (contents.isLoadingMainFrame()) return;
      if (isPlaybackReport && ad) {
        this.lastPlayback = undefined;
      } else if (ready && watchKind(url, media)) {
        this.lastPlayback = progress;
      }
      if (this.attached) this.notify(isPlaybackReport ? { ...state, mediaKey: this.party?.media } : state);
      return;
    }

    const mismatch = this.mismatch;
    if (!mismatch || mismatch.media !== media || !isPlaybackReport) return;
    const readyContent = ready && !ad;
    const now = Date.now();
    if (!readyContent) {
      if (mismatch.reported && !mismatch.reportedProgress) return;
      mismatch.reported = true;
      mismatch.reportedProgress = false;
      mismatch.lastReportedAt = now;
      this.notify({
        type: 'MEDIA_MISMATCH', expectedUrl: party.mediaUrl, actualUrl: mismatch.url,
        actualTitle: contents.getTitle(), advanced: mismatch.advanced,
      });
      return;
    }
    if (mismatch.reportedProgress && now - (mismatch.lastReportedAt ?? 0) < 1500) return;
    mismatch.reported = true;
    mismatch.reportedProgress = true;
    mismatch.lastReportedAt = now;
    this.notify({
      type: 'MEDIA_MISMATCH', expectedUrl: party.mediaUrl, actualUrl: mismatch.url,
      actualTitle: contents.getTitle(), advanced: mismatch.advanced,
      currentTime: progress.currentTime, paused: progress.paused,
    });
  }

  open(raw: string): void {
    const url = streamingURL(raw);
    if (!url) return;
    const window = this.window ?? this.createWindow();
    if (window.isMinimized()) window.restore();
    window.show();
    window.focus();
    const media = mediaKey(url.href);
    if (mediaKey(window.webContents.getURL()) === media && !window.webContents.isLoadingMainFrame()) {
      this.openedURL = undefined;
      this.refreshAttachment();
      return;
    }
    if (this.openedURL && mediaKey(this.openedURL.href) === media) return;
    this.openedURL = url;
    this.setAttached(false);
    void this.load(window, url);
  }

  private async load(window: BrowserWindow, url: URL): Promise<void> {
    // ECS downloads and registers the CDM on first use. Leave clear playback available on failure.
    this.widevine ??= components.whenReady([components.WIDEVINE_CDM_ID]).catch((error) => {
      this.widevine = undefined;
      console.warn('Widevine initialization failed', error);
      if (!window.isDestroyed()) {
        void dialog.showMessageBox(window, {
          type: 'warning',
          message: 'Widevine could not initialize',
          detail: 'Protected videos may be unavailable. Check your connection and reopen the video to retry.',
        });
      }
    });
    await this.widevine;
    if (window.isDestroyed() || this.openedURL !== url) return;
    try {
      await window.loadURL(url.href);
    } catch (error) {
      if (window.isDestroyed() || this.openedURL !== url || (error as { code?: string }).code === 'ERR_ABORTED') return;
      void dialog.showMessageBox(window, { type: 'error', message: 'The streaming page could not load' });
    } finally {
      if (!window.isDestroyed() && this.openedURL === url) {
        this.openedURL = undefined;
        this.refreshAttachment();
      }
    }
  }

  private createWindow(): BrowserWindow {
    const window = new BrowserWindow({
      title: 'Streamy Player',
      width: 1200,
      height: 780,
      backgroundColor: '#111114',
      autoHideMenuBar: true,
      show: false,
      webPreferences: {
        session: this.profile,
        preload: join(__dirname, 'player-preload.js'),
        contextIsolation: true,
        nodeIntegration: false,
        sandbox: true,
        backgroundThrottling: false,
        autoplayPolicy: 'no-user-gesture-required',
      },
    });
    this.window = window;
    const contents = window.webContents;
    const allowNavigation = (url: string) => streamingURL(url) || isAuthURL(url);
    const openExternal = (url: string) => {
      if (URL.parse(url)?.protocol === 'https:') void shell.openExternal(url).catch(console.error);
    };
    contents.setWindowOpenHandler(({ url }) => {
      if (allowNavigation(url)) void contents.loadURL(url).catch(() => {});
      else openExternal(url);
      return { action: 'deny' };
    });
    contents.on('will-navigate', (event) => {
      if (allowNavigation(event.url)) return;
      event.preventDefault();
      openExternal(event.url);
    });
    contents.on('will-redirect', (event) => {
      if (event.isMainFrame && !allowNavigation(event.url)) event.preventDefault();
    });
    contents.on('did-start-navigation', (event) => {
      if (!event.isMainFrame) return;
      const media = mediaKey(event.url);
      const matches = this.matchesPartyMedia(media);
      const netflixTransition = this.canStartNetflixWatch(media) ||
        (matches && !!this.party?.media.startsWith('netflix:title/'));
      if (!netflixTransition && (!event.isSameDocument || !matches)) {
        this.setAttached(false);
      }
    });
    contents.on('did-navigate', (_event, url) => {
      this.playerNavigated(url);
    });
    contents.on('did-navigate-in-page', (_event, url, mainFrame) => {
      if (!mainFrame) return;
      this.playerNavigated(url);
      this.refreshAttachment();
    });
    contents.on('did-stop-loading', () => this.refreshAttachment());
    contents.ipc.on('streamy:adguard', (event) => {
      const url = event.senderFrame === contents.mainFrame && streamingURL(event.senderFrame.url);
      event.returnValue = url ? {
        ...this.adGuard.payloadForHost(url.hostname),
        netflixSeek: /(^|\.)netflix\.com$/.test(url.hostname) ? netflixSeekScript() : null,
      } : null;
    });
    contents.ipc.on('streamy:state', (event, state: unknown) => {
      if (event.senderFrame !== contents.mainFrame || !state || typeof state !== 'object') return;
      this.playerState(contents, event.senderFrame.url, state as Record<string, unknown>);
    });
    window.on('closed', () => {
      this.window = null;
      this.openedURL = undefined;
      this.lastPlayback = undefined;
      this.clearMismatch();
      this.setAttached(false);
    });
    return window;
  }
}
