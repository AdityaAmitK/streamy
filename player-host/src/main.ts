// Streamy Player: a castLabs ECS (Electron for Content Security) host for Streamy sources.
// See docs/playback-engine-plan.md for the architecture, prerequisites, and acceptance criteria.
import { app, BaseWindow, clipboard, components, dialog, ipcMain, Menu, screen, session, shell, type MenuItemConstructorOptions, type Rectangle, type Session } from 'electron';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { ControlChannel, PROTOCOL_VERSION, type ControlCommand } from './control';
import { DisplayPresenter, type PresentationMode } from './presentation';
import { SourceView } from './source-view';
import { BUILT_IN_SOURCES, decideRoute, owns, parseSourceDefinition, safeURL, type SourceDefinition } from './sources';
import { HostState } from './state';

// Separate identity and data from the Swift app (com.aditya.streamy): nothing is shared or migrated implicitly.
app.setName('Streamy Player');
app.setPath('userData', join(app.getPath('appData'), 'Streamy Player'));

interface DrmStatus {
  widevine: { status: string; version: string | null; title: string | null } | null;
  error: string | null;
}

const SOURCE_PARTITION = 'persist:streamy-sources';
const ALLOWED_PERMISSIONS = new Set<string>(['fullscreen', 'mediaKeySystem', 'clipboard-sanitized-write', 'storage-access', 'top-level-storage-access', 'speaker-selection']);

class PlayerHost {
  private sources: SourceDefinition[] = [...BUILT_IN_SOURCES];
  private readonly views = new Map<string, SourceView>();
  private readonly viewsByContents = new Map<number, SourceView>();
  private selected: SourceView | null = null;
  private window!: BaseWindow;
  private presenter!: DisplayPresenter;
  private sourceSession!: Session;
  private drm: DrmStatus = { widevine: null, error: 'not checked' };
  private sonyStub: string | null = null;
  /** Set once the app is quitting, so the window's close is no longer turned into a hide. */
  private quitting = false;
  readonly state = new HostState();
  readonly control = new ControlChannel(process.argv);
  /**
   * Control mode: the sources the parent assigned to this engine. The host never shows any other
   * source, and links to them are handed back to the parent (`route`). Null when standalone.
   */
  private readonly managed: ReadonlySet<string> | null = this.control.enabled
    ? new Set((argument('--streamy-sources=') ?? '').split(',').filter(Boolean))
    : null;

  async start(): Promise<void> {
    this.state.load();
    this.control.emit({ type: 'hello', protocol: PROTOCOL_VERSION, electron: process.versions.electron, chrome: process.versions.chrome, pid: process.pid });
    // ECS: the Widevine CDM is installed by the Component Updater on first launch. Wait for it before
    // any source page exists, so EME never sees a missing key system on first use.
    this.drm = await prepareWidevine();
    this.control.emit({ type: 'drm', ...this.drm });
    this.sonyStub = loadSonyStub();
    this.sourceSession = this.configureSession();
    this.installIPC();
    this.createWindow();
    const requested = argument('--source=') ?? this.state.lastSource ?? 'jiohotstar';
    const fallback = this.sources.find((source) => this.isManaged(source.id))?.id ?? 'jiohotstar';
    const initial = this.isManaged(requested) && this.sourceByID(requested) ? requested : fallback;
    const url = argument('--url=');
    const target = url ? safeURL(url) : null;
    // The first page loads once: the requested URL, or else the source's last page.
    this.select(initial, target);
    this.window.show();
    this.reportWindow();
    // Commands sent while Widevine was installing wait in the pipe until the window exists.
    this.control.listen((command) => this.handle(command), () => app.quit());
    if (this.drm.error && !this.control.enabled) {
      void dialog.showMessageBox(this.window, {
        type: 'warning',
        message: 'Widevine is not available',
        detail: `${this.drm.error}\n\nDRM sources will not play until the Widevine CDM installs. Check the network and relaunch.`,
      });
    }
  }

  // MARK: Session

  private configureSession(): Session {
    const ses = session.fromPartition(SOURCE_PARTITION);
    // Electron's default user agent names Electron and this app; providers gate on Chrome.
    // The engine really is Chromium of this version; this does not claim Google Chrome's DRM level.
    const major = process.versions.chrome.split('.')[0];
    const userAgent = `Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${major}.0.0.0 Safari/537.36`;
    app.userAgentFallback = userAgent;
    ses.setUserAgent(userAgent);
    ses.setPermissionRequestHandler((contents, permission, callback) => {
      callback(this.viewsByContents.has(contents.id) && ALLOWED_PERMISSIONS.has(permission));
    });
    ses.setPermissionCheckHandler((contents, permission) => contents !== null && this.viewsByContents.has(contents.id) && ALLOWED_PERMISSIONS.has(permission));
    ses.setDevicePermissionHandler(() => false);
    // Sony LIV ad filtering, as in ServiceWebController: block Google IMA for Sony LIV pages only;
    // preload.ts injects the AdGuard google-ima3 redirect resource in its place.
    ses.webRequest.onBeforeRequest({ urls: ['https://imasdk.googleapis.com/js/sdkloader/ima3.js*'] }, (details, callback) => {
      const owner = details.webContents ? this.viewsByContents.get(details.webContents.id) : undefined;
      callback({ cancel: owner?.source.id === 'sonyliv' && details.resourceType === 'script' && this.sonyStub !== null });
    });
    return ses;
  }

  private installIPC(): void {
    ipcMain.on('streamy:ready', (event) => {
      const view = this.viewsByContents.get(event.sender.id);
      if (view && event.senderFrame) view.frameReady(event.senderFrame);
    });
    ipcMain.on('streamy:video', (event, body: unknown) => {
      const view = this.viewsByContents.get(event.sender.id);
      if (view && event.senderFrame) view.receiveVideo(event.senderFrame, body);
    });
    ipcMain.on('streamy:sony-stub', (event) => {
      const view = this.viewsByContents.get(event.sender.id);
      const frameURL = event.senderFrame ? safeURL(event.senderFrame.url) : null;
      const sonyFrame = frameURL !== null && (frameURL.hostname === 'sonyliv.com' || frameURL.hostname.endsWith('.sonyliv.com'));
      event.returnValue = view?.source.id === 'sonyliv' && sonyFrame ? this.sonyStub : null;
    });
  }

  // MARK: Window

  private createWindow(): void {
    const frame = this.control.enabled ? initialBounds() : null;
    this.window = new BaseWindow({ width: 1280, height: 800, ...frame, minWidth: 480, minHeight: 300, title: 'Streamy Player', backgroundColor: '#000000', show: false });
    this.window.on('resize', () => this.layout());
    this.window.on('close', (event) => {
      // Inside Streamy the player is kept alive between titles: closing hides it (and pauses), it never quits.
      if (!this.control.enabled || this.quitting) return;
      event.preventDefault();
      this.hide();
    });
    // BaseWindow does not reliably emit 'show' for the first show, so visibility is also reported explicitly.
    this.window.on('show', () => this.reportWindow());
    this.window.on('hide', () => this.reportWindow());
    this.window.on('closed', () => app.quit());
    this.presenter = new DisplayPresenter(
      this.window,
      (view) => {
        // Only the selected source returns to the window; one that lost selection while presented stays detached.
        if (this.selected?.view !== view || this.window.isDestroyed()) return;
        this.window.contentView.addChildView(view);
        this.layout();
      },
      (mode, target) => this.presentationChanged(mode, target ? this.sourceForView(target.view) : null),
    );
  }

  private layout(): void {
    if (!this.selected || this.window.isDestroyed() || this.presenter.presenting?.view === this.selected.view) return;
    const [width, height] = this.window.getContentSize();
    this.selected.view.setBounds({ x: 0, y: 0, width, height });
  }

  private presentationChanged(mode: PresentationMode, view: SourceView | null): void {
    this.control.emit({ type: 'presentation', source: view?.source.id ?? null, mode });
    this.buildMenu();
  }

  // MARK: Sources

  private sourceByID(id: string): SourceDefinition | undefined {
    return this.sources.find((source) => source.id === id);
  }

  private sourceForView(view: Electron.WebContentsView): SourceView | null {
    return [...this.views.values()].find((candidate) => candidate.view === view) ?? null;
  }

  private isManaged(id: string): boolean {
    return this.managed === null || this.managed.has(id);
  }

  /** A link to another source: switch inside this host only if it manages that source; otherwise the parent decides. */
  private routeTo(from: SourceView, target: SourceDefinition, url: URL): void {
    if (this.isManaged(target.id)) this.open(target.id, url);
    else this.control.emit({ type: 'route', source: from.source.id, url: url.href });
  }

  private viewFor(source: SourceDefinition, initial: URL | null = null): SourceView {
    const existing = this.views.get(source.id);
    if (existing) return existing;
    const view = new SourceView(source, this.sourceSession, {
      page: (owner, url, title) => {
        this.state.recordPage(owner.source, url);
        const history = owner.contents.navigationHistory;
        this.control.emit({
          type: 'page', source: owner.source.id, url: url.href, title,
          canGoBack: history.canGoBack(), canGoForward: history.canGoForward(), loading: owner.contents.isLoading(),
        });
        if (owner === this.selected) this.window.setTitle(title ? `${owner.source.name} — ${title}` : owner.source.name);
      },
      video: (owner, state) => {
        this.control.emit({ type: 'video', source: owner.source.id, state });
        // One source plays at a time, as WebViewStore.handleVideoUpdate enforces.
        if (owner !== this.selected && state.playing && this.selected?.video?.playing) owner.setActive(false);
      },
      enterFullscreen: (owner) => this.presenter.enter({ view: owner.view, title: owner.source.name }, this.state.usesEntireDisplay),
      leaveFullscreen: (owner) => this.presenter.leave(owner.view),
      issue: (owner, text) => this.reportIssue(owner, text),
    }, this.state.fills(source));
    const contents = view.contents;
    this.views.set(source.id, view);
    this.viewsByContents.set(contents.id, view);
    contents.setWindowOpenHandler(({ url }) => {
      const target = safeURL(url);
      if (!target || url === 'about:blank') return { action: 'deny' };
      // Same-source popups load in place and no second window is created (ServiceWebDelegate parity).
      const route = decideRoute(target, view.source, this.sources);
      if (route.kind === 'stay') view.load(target);
      else if (route.kind === 'switch') this.routeTo(view, route.source, target);
      else openExternal(target);
      return { action: 'deny' };
    });
    contents.on('will-navigate', (details) => {
      const target = safeURL(details.url);
      if (!target) return;
      const route = decideRoute(target, view.source, this.sources);
      // Other sources' pages open in their own persistent view. Unknown web hosts stay, so
      // sign-in flows through identity providers keep working; app schemes leave the page.
      if (route.kind === 'switch') { details.preventDefault(); this.routeTo(view, route.source, target); }
      else if (route.kind === 'external' && target.protocol !== 'https:' && target.protocol !== 'http:') { details.preventDefault(); openExternal(target); }
    });
    contents.once('destroyed', () => {
      this.viewsByContents.delete(contents.id);
      this.views.delete(source.id);
    });
    view.load(initial && owns(source, initial) ? initial : this.state.lastPage(source) ?? new URL(source.homeURL));
    return view;
  }

  select(id: string, initial: URL | null = null): void {
    const source = this.sourceByID(id);
    if (!source || !this.isManaged(id)) return;
    const next = this.viewFor(source, initial);
    const previous = this.selected;
    if (previous === next) { this.window.focus(); return; }
    if (this.presenter.presenting && this.presenter.presenting.view !== next.view) this.presenter.requestExit('source switch');
    if (previous) {
      if (this.presenter.presenting?.view !== previous.view) this.window.contentView.removeChildView(previous.view);
      previous.setActive(false);
    }
    this.selected = next;
    this.window.contentView.addChildView(next.view);
    this.layout();
    next.setActive(true);
    next.contents.focus();
    this.state.lastSource = source.id;
    this.window.setTitle(next.contents.getTitle() ? `${source.name} — ${next.contents.getTitle()}` : source.name);
    this.buildMenu();
  }

  open(id: string, url: URL): void {
    const source = this.sourceByID(id);
    if (!source || !owns(source, url) || !this.isManaged(id)) return;
    const created = !this.views.has(id);
    this.select(id, url);
    // A view created by this call already loaded `url`.
    if (!created) this.viewFor(source).load(url);
  }

  focus(): void {
    if (this.window && !this.window.isDestroyed()) { this.window.show(); this.window.focus(); this.reportWindow(); }
  }

  private reportWindow(): void {
    if (!this.window.isDestroyed()) this.control.emit({ type: 'window', visible: this.window.isVisible() });
  }

  /** Control mode: the window goes away but the pages, sign-in, and process stay for the next title. */
  private hide(): void {
    if (this.window.isDestroyed()) return;
    if (this.presenter.mode !== 'inline') this.presenter.requestExit('window hidden');
    const view = this.selected;
    if (view?.video?.playing && view.video.pictureInPicture !== true) void view.command('pause');
    this.window.hide();
    this.reportWindow();
  }

  markQuitting(): void {
    if (this.quitting) return;
    this.quitting = true;
    this.state.flush();
    this.control.emit({ type: 'quitting' });
  }

  private reportIssue(view: SourceView, text: string): void {
    this.control.emit({ type: 'issue', source: view.source.id, text });
    if (this.control.enabled || this.window.isDestroyed()) return;
    void dialog.showMessageBox(this.window, { type: 'warning', message: view.source.name, detail: text, buttons: ['Retry', 'Dismiss'], defaultId: 0, cancelId: 1 })
      .then(({ response }) => { if (response === 0 && !view.contents.isDestroyed()) view.contents.reload(); });
  }

  private async command(action: string, value = 0, target: SourceView | null = this.selected): Promise<void> {
    const view = target;
    if (!view) return;
    if (action === 'fullscreen' || action === 'exitFullscreen') {
      if (this.presenter.mode !== 'inline') { this.presenter.requestExit('menu'); return; }
      if (action === 'exitFullscreen') return;
      // Fullscreen is shown from the host window, so the source must be the one on screen.
      if (view !== this.selected) this.select(view.source.id);
      this.focus();
    }
    const message = await view.command(action, value);
    if (message) this.control.emit({ type: 'message', source: view.source.id, text: message });
  }

  // MARK: Control channel

  private handle(command: ControlCommand): void {
    switch (command.type) {
      case 'configureSources': {
        if (!Array.isArray(command.sources)) return;
        const custom = command.sources.map(parseSourceDefinition)
          .filter((source): source is SourceDefinition => source !== null && !BUILT_IN_SOURCES.some((builtIn) => builtIn.id === source.id));
        this.sources = [...BUILT_IN_SOURCES, ...custom];
        this.buildMenu();
        return;
      }
      case 'open': {
        const url = typeof command.url === 'string' ? safeURL(command.url) : null;
        if (typeof command.source === 'string' && url) this.open(command.source, url);
        return;
      }
      case 'select':
        if (typeof command.source === 'string') this.select(command.source);
        return;
      case 'command': {
        if (typeof command.action !== 'string') return;
        // An explicit source that has no page yet has nothing to act on.
        const target = typeof command.source === 'string' ? this.views.get(command.source) ?? null : this.selected;
        void this.command(command.action, typeof command.value === 'number' ? command.value : 0, target);
        return;
      }
      case 'navigate': {
        const view = typeof command.source === 'string' ? this.views.get(command.source) : undefined;
        if (view && typeof command.action === 'string') view.navigate(command.action);
        return;
      }
      case 'setFill': {
        const source = typeof command.source === 'string' ? this.sourceByID(command.source) : undefined;
        if (source && typeof command.enabled === 'boolean') this.setFill(source, command.enabled);
        return;
      }
      case 'setUsesEntireDisplay':
        if (typeof command.enabled === 'boolean') this.setUsesEntireDisplay(command.enabled);
        return;
      case 'show':
        this.focus();
        return;
      case 'hide':
        this.hide();
        return;
      case 'quit':
        app.quit();
        return;
      default:
        this.control.emit({ type: 'error', text: `unknown command ${command.type}` });
    }
  }

  private setFill(source: SourceDefinition, enabled: boolean): void {
    this.state.setFills(source, enabled);
    this.views.get(source.id)?.setFill(enabled);
    // The parent's preference is authoritative; a change from this host's menu is reported back to it.
    this.control.emit({ type: 'preference', source: source.id, fill: enabled });
    this.buildMenu();
  }

  private setUsesEntireDisplay(enabled: boolean): void {
    this.state.usesEntireDisplay = enabled;
    this.control.emit({ type: 'preference', usesEntireDisplay: enabled });
    // As in WebViewStore.setUsesEntireDisplay: turning it off ends a full-display presentation.
    if (!enabled && this.presenter.mode === 'display') this.presenter.requestExit('around-notch turned off');
    this.buildMenu();
  }

  // MARK: Menu

  buildMenu(): void {
    const view = this.selected;
    const presenting = this.presenter?.mode !== 'inline';
    const template: MenuItemConstructorOptions[] = [
      {
        label: app.name,
        submenu: [
          { role: 'about' },
          { label: 'Playback Engine Status…', click: () => this.showStatus() },
          { type: 'separator' },
          { role: 'services' },
          { type: 'separator' },
          { role: 'hide' }, { role: 'hideOthers' }, { role: 'unhide' },
          { type: 'separator' },
          { role: 'quit' },
        ],
      },
      {
        label: 'File',
        submenu: [{
          label: this.control.enabled ? 'Close Player Window' : 'Close', accelerator: 'Cmd+W',
          click: () => { if (this.presenter.mode !== 'inline') this.presenter.requestExit('close'); else this.window.close(); },
        }],
      },
      { role: 'editMenu' },
      {
        label: 'Sources',
        submenu: this.sources.filter((source) => this.isManaged(source.id)).map((source, index) => ({
          label: source.name, type: 'radio' as const, checked: view?.source.id === source.id,
          accelerator: index < 9 ? `Cmd+${index + 1}` : undefined,
          click: () => this.select(source.id),
        })),
      },
      {
        label: 'Navigate',
        submenu: [
          { label: 'Back', accelerator: 'Cmd+[', click: () => { if (view?.contents.navigationHistory.canGoBack()) view.contents.navigationHistory.goBack(); } },
          { label: 'Forward', accelerator: 'Cmd+]', click: () => { if (view?.contents.navigationHistory.canGoForward()) view.contents.navigationHistory.goForward(); } },
          { label: 'Reload', accelerator: 'Cmd+R', click: () => view?.contents.reload() },
          { label: 'Source Home', accelerator: 'Shift+Cmd+H', click: () => { if (view) view.load(new URL(view.source.homeURL)); } },
          { type: 'separator' },
          { label: 'Copy Link', accelerator: 'Shift+Cmd+C', click: () => { const url = view?.currentURL(); if (url) clipboard.writeText(url.href); } },
          { label: 'Open in Browser', click: () => { const url = view?.currentURL(); if (url) openExternal(url); } },
        ],
      },
      {
        label: 'Video',
        submenu: [
          { label: presenting ? 'Exit Full Screen Video' : 'Full Screen Video', accelerator: 'Alt+Cmd+F', click: () => void this.command('fullscreen') },
          { label: 'Full Screen Video Around Notch', type: 'checkbox', checked: this.state.usesEntireDisplay, click: (item) => this.setUsesEntireDisplay(item.checked) },
          { type: 'separator' },
          { label: 'Play / Pause', accelerator: 'Alt+Cmd+P', click: () => void this.command('toggle') },
          { label: 'Back 10 Seconds', accelerator: 'Alt+Cmd+Left', click: () => void this.command('seek', -10) },
          { label: 'Forward 10 Seconds', accelerator: 'Alt+Cmd+Right', click: () => void this.command('seek', 10) },
          { label: 'Go Live', accelerator: 'Alt+Cmd+L', click: () => void this.command('live') },
          { label: 'Picture in Picture', click: () => void this.command('pip') },
          { label: 'Retry Playback', click: () => view?.contents.reload() },
          { type: 'separator' },
          {
            label: 'Zoom to Fill', type: 'checkbox', accelerator: 'Ctrl+Cmd+Z', enabled: view !== null,
            checked: view ? this.state.fills(view.source) : false,
            click: (item) => { if (view) this.setFill(view.source, item.checked); },
          },
        ],
      },
      { role: 'windowMenu' },
    ];
    Menu.setApplicationMenu(Menu.buildFromTemplate(template));
  }

  private showStatus(): void {
    const widevine = this.drm.widevine;
    const build = readBuildInfo();
    const lines = [
      `Electron ${process.versions.electron} (castLabs ECS), Chromium ${process.versions.chrome}`,
      `Widevine CDM: ${widevine ? `${widevine.status}${widevine.version ? ` ${widevine.version}` : ''}` : 'unavailable'}${this.drm.error ? ` — ${this.drm.error}` : ''}`,
      `VMP signing of this build: ${build?.vmp ?? 'unknown (not built by scripts/build-app.sh)'}`,
      `Code signing: ${build?.codesign ?? 'unknown'}`,
      `Presentation: ${this.presenter.mode}; around notch ${this.state.usesEntireDisplay ? 'on' : 'off'}`,
      '',
      'A development VMP signature is accepted only by license servers that accept development clients. Production services generally require EVS production signing; see docs/playback-engine-plan.md.',
    ];
    void dialog.showMessageBox(this.window, { type: 'info', message: 'Playback engine', detail: lines.join('\n') });
  }
}

async function prepareWidevine(): Promise<DrmStatus> {
  const id = components.WIDEVINE_CDM_ID;
  try {
    const results = await components.whenReady([id]);
    const result = results.find((entry) => entry.id === id);
    return { widevine: result ? { status: result.status, version: result.version, title: result.title } : null, error: result ? null : 'Widevine was not reported by the component updater.' };
  } catch (error) {
    const status = components.status()[id];
    const details = (error as Electron.ComponentsError).errors?.map((entry) => entry.message).join('; ');
    return {
      widevine: status ? { status: status.status, version: status.version, title: status.title } : null,
      error: details || (error instanceof Error ? error.message : String(error)),
    };
  }
}

function loadSonyStub(): string | null {
  const candidates = [
    join(app.getAppPath(), 'vendor', 'SonyLIV', 'google-ima3.js'), // packaged by scripts/build-app.sh
    join(app.getAppPath(), '..', 'Resources', 'SonyLIV', 'google-ima3.js'), // development checkout
  ];
  for (const candidate of candidates) {
    try { return readFileSync(candidate, 'utf8'); } catch { /* try the next location */ }
  }
  console.warn('[sonyliv] google-ima3 redirect resource not found; IMA is not blocked');
  return null;
}

function readBuildInfo(): { vmp?: string; codesign?: string } | null {
  try { return JSON.parse(readFileSync(join(app.getAppPath(), 'build-info.json'), 'utf8')) as { vmp?: string; codesign?: string }; } catch { return null; }
}

function openExternal(url: URL): void {
  if (url.protocol === 'https:' || url.protocol === 'http:' || url.protocol === 'mailto:') void shell.openExternal(url.href);
}

function argument(prefix: string): string | undefined {
  return process.argv.find((value) => value.startsWith(prefix))?.slice(prefix.length);
}

/** `--bounds=x,y,w,h` from the parent (its window's frame), used only if it lies on a current display. */
function initialBounds(): Rectangle | null {
  const values = (argument('--bounds=') ?? '').split(',').map(Number);
  if (values.length !== 4 || !values.every(Number.isFinite)) return null;
  const [x, y, width, height] = values.map(Math.round) as [number, number, number, number];
  if (width < 480 || height < 300) return null;
  const area = screen.getDisplayMatching({ x, y, width, height }).workArea;
  const visible = Math.min(x + width, area.x + area.width) - Math.max(x, area.x) >= 100 &&
    Math.min(y + height, area.y + area.height) - Math.max(y, area.y) >= 100;
  return visible ? { x, y, width: Math.min(width, area.width), height: Math.min(height, area.height) } : null;
}

const host = new PlayerHost();

if (!app.requestSingleInstanceLock()) {
  // Another Streamy Player (standalone, or another Streamy) owns this profile. Chromium cannot share
  // a profile between processes, so say so to the parent and leave; the other copy keeps running.
  host.control.emit({ type: 'busy' }, () => app.quit());
} else {
  app.on('second-instance', () => host.focus());
  app.on('activate', () => host.focus());
  app.on('before-quit', () => host.markQuitting());
  app.whenReady().then(() => host.start()).catch((error: unknown) => {
    console.error('[startup]', error);
    app.exit(1);
  });
}
