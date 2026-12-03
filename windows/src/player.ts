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
  private openedURL: string | undefined;
  private party: { code: string; url: string } | undefined;
  private attached = false;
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

  leaveParty(): void {
    this.party = undefined;
    this.setAttached(false);
  }

  close(): void {
    this.window?.destroy();
  }

  receivePartyMessage(raw: unknown): void {
    if (!raw || typeof raw !== 'object') return;
    const { type, code, mediaUrl, url, action, value } = raw as Record<string, unknown>;
    if (type === 'PARTY_REGISTER' && typeof code === 'string' && PARTY_CODE.test(code)) {
      const media = typeof mediaUrl === 'string' && streamingURL(mediaUrl);
      if (!media) {
        this.leaveParty();
        return;
      }
      // Re-registering also happens after the room recreates its bridge.
      this.leaveParty();
      this.party = { code, url: media.href };
      const contents = this.window?.webContents;
      this.setAttached(this.openedURL === media.href && !!contents?.getURL() && !contents.isLoadingMainFrame());
    } else if (type === 'LEAVE_PARTY' && code === this.party?.code) {
      this.leaveParty();
    } else if (type === 'OPEN_MEDIA' && this.party && code === this.party.code && typeof url === 'string') {
      if (streamingURL(url)?.href === this.party.url) this.open(url);
    } else if (type === 'SYNC_COMMAND' && this.attached) {
      const valid = action === 'play' || action === 'pause' ||
        (typeof value === 'number' && Number.isFinite(value) &&
          ((action === 'seek' && value >= 0) || (action === 'rate' && value >= 0.25 && value <= 4)));
      if (valid) this.window?.webContents.send('streamy:control', { action, value });
    }
  }

  open(raw: string): void {
    const url = streamingURL(raw);
    if (!url) return;
    const window = this.window ?? this.createWindow();
    this.openedURL = url.href;
    if (window.isMinimized()) window.restore();
    window.show();
    window.focus();
    if (window.webContents.getURL() === url.href && !window.webContents.isLoadingMainFrame()) {
      this.setAttached(this.party?.url === url.href);
    } else {
      this.setAttached(false);
      void this.load(window, url);
    }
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
    if (window.isDestroyed() || this.openedURL !== url.href) return;
    try {
      await window.loadURL(url.href);
      if (this.openedURL === url.href) this.setAttached(this.party?.url === url.href);
    } catch (error) {
      if (window.isDestroyed() || (error as { code?: string }).code === 'ERR_ABORTED') return;
      this.openedURL = undefined;
      this.setAttached(false);
      void dialog.showMessageBox(window, { type: 'error', message: 'The streaming page could not load' });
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
      if (event.isMainFrame && !event.isSameDocument && this.attached) {
        this.notify({ type: 'PLAYER_STATE', hasVideo: false });
      }
    });
    contents.ipc.on('streamy:adguard', (event) => {
      const url = event.senderFrame === contents.mainFrame && streamingURL(event.senderFrame.url);
      event.returnValue = url ? {
        ...this.adGuard.payloadForHost(url.hostname),
        netflixSeek: /(^|\.)netflix\.com$/.test(url.hostname) ? netflixSeekScript() : null,
      } : null;
    });
    contents.ipc.on('streamy:state', (event, state: unknown) => {
      if (!this.attached || event.senderFrame !== contents.mainFrame || !streamingURL(event.senderFrame.url)) return;
      if (state && typeof state === 'object') this.notify(state);
    });
    window.on('closed', () => {
      this.window = null;
      this.openedURL = undefined;
      this.setAttached(false);
    });
    return window;
  }
}
