import { app, BrowserWindow, dialog, ipcMain, session, shell } from 'electron';
import { join, resolve } from 'node:path';
import { isAuthURL, isStreamyURL, PARTY_CODE, STREAMY_ORIGIN } from './routes';
import { Player, streamingURL } from './player';

let main: BrowserWindow | null = null;
let player: Player;
let pendingLink: URL | undefined;

function deepLink(raw: string): URL | undefined {
  const url = URL.parse(raw);
  if (!url || url.protocol !== 'streamy:' || url.username || url.password || url.port) return;
  if (url.hostname === 'party' && PARTY_CODE.test(url.pathname.slice(1))) {
    return new URL(`/party/${url.pathname.slice(1)}`, STREAMY_ORIGIN);
  }
  if (url.hostname === 'auth' && url.pathname === '/callback') {
    // Native sign-in codes belong to the PKCE client that requested them.
    return new URL('/auth/callback', STREAMY_ORIGIN);
  }
}

function routeArguments(args: string[]): void {
  const target = args.map(deepLink).find((url) => url !== undefined);
  if (target) pendingLink = target;
  if (!app.isReady()) return;
  if (!main) {
    createMainWindow();
    return;
  }
  if (target) {
    pendingLink = undefined;
    void loadMain(main, target.href);
  }
  if (main.isMinimized()) main.restore();
  main.show();
  main.focus();
}

async function loadMain(window: BrowserWindow, url: string): Promise<void> {
  try {
    await window.loadURL(url);
  } catch (error) {
    if (window.isDestroyed() || (error as { code?: string }).code === 'ERR_ABORTED') return;
    const { response } = await dialog.showMessageBox(window, {
      type: 'error',
      message: 'Streamy could not load',
      detail: 'Check your internet connection and try again.',
      buttons: ['Retry', 'Close'],
    });
    if (!window.isDestroyed() && response === 0) void loadMain(window, url);
  }
}

function registerProtocol(): void {
  if (process.defaultApp && process.argv[1]) {
    app.setAsDefaultProtocolClient('streamy', process.execPath, [resolve(process.argv[1])]);
    return;
  }
  app.setAsDefaultProtocolClient('streamy', process.env.PORTABLE_EXECUTABLE_FILE ?? process.execPath);
}

function createMainWindow(): void {
  const profile = session.fromPartition('persist:streamy-web');
  const permissions = new Set(['media', 'fullscreen', 'clipboard-sanitized-write', 'storage-access', 'top-level-storage-access']);
  profile.setPermissionRequestHandler((_contents, permission, callback, details) => {
    callback(isStreamyURL(details.requestingUrl) && permissions.has(permission));
  });
  profile.setPermissionCheckHandler((_contents, permission, requestingOrigin) => {
    return isStreamyURL(requestingOrigin) && permissions.has(permission);
  });
  const window = new BrowserWindow({
    width: 1260,
    height: 820,
    minWidth: 820,
    minHeight: 560,
    title: 'Streamy',
    autoHideMenuBar: true,
    backgroundColor: '#111114',
    titleBarStyle: process.platform === 'win32' ? 'hidden' : 'default',
    titleBarOverlay: { color: '#111114', symbolColor: '#f2f2f4', height: 38 },
    webPreferences: {
      session: profile,
      preload: join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
      backgroundThrottling: false,
    },
  });
  main = window;
  player = new Player(window);

  const route = (url: string) => {
    if (deepLink(url)) routeArguments([url]);
    else if (streamingURL(url)) player.open(url);
    else if (URL.parse(url)?.protocol === 'https:') void shell.openExternal(url).catch(console.error);
  };

  window.webContents.setWindowOpenHandler(({ url }) => {
    if (isAuthURL(url) || isStreamyURL(url) || url === 'about:blank') {
      return {
        action: 'allow',
        overrideBrowserWindowOptions: {
          width: 520,
          height: 720,
          autoHideMenuBar: true,
          webPreferences: { session: profile, sandbox: true, nodeIntegration: false, contextIsolation: true },
        },
      };
    }
    route(url);
    return { action: 'deny' };
  });
  window.webContents.on('did-create-window', (popup) => {
    popup.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
    popup.webContents.on('will-navigate', (event) => {
      if (isAuthURL(event.url) || isStreamyURL(event.url)) return;
      event.preventDefault();
      route(event.url);
    });
    popup.webContents.on('will-redirect', (event) => {
      if (!event.isMainFrame || isAuthURL(event.url) || isStreamyURL(event.url)) return;
      event.preventDefault();
      if (deepLink(event.url)) routeArguments([event.url]);
    });
  });
  window.webContents.on('will-navigate', (event) => {
    if (isStreamyURL(event.url) || isAuthURL(event.url)) return;
    event.preventDefault();
    route(event.url);
  });
  window.webContents.on('will-redirect', (event) => {
    if (!event.isMainFrame || isStreamyURL(event.url) || isAuthURL(event.url)) return;
    event.preventDefault();
    if (deepLink(event.url)) routeArguments([event.url]);
  });
  window.webContents.on('did-start-navigation', (event) => {
    if (event.isMainFrame && !event.isSameDocument) player.leaveParty();
  });
  window.on('closed', () => {
    player.close();
    main = null;
  });
  const destination = pendingLink?.href ?? STREAMY_ORIGIN;
  pendingLink = undefined;
  void loadMain(window, destination);
}

if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on('second-instance', (_event, args) => routeArguments(args));
  app.on('open-url', (event, url) => {
    event.preventDefault();
    routeArguments([url]);
  });
  routeArguments(process.argv);
  app.on('window-all-closed', () => app.quit());
  ipcMain.on('streamy:party', (event, message: unknown) => {
    if (event.sender !== main?.webContents || event.senderFrame !== event.sender.mainFrame) return;
    if (!isStreamyURL(event.senderFrame.url)) return;
    player.receivePartyMessage(message);
  });
  void app.whenReady().then(() => {
    registerProtocol();
    if (!main) createMainWindow();
  });
}
