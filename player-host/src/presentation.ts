import { app, BaseWindow, screen, type Display, type WebContentsView } from 'electron';
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';

/**
 * How a page's fullscreen element is shown.
 *  - inline:  not fullscreen.
 *  - display: Chromium HTML fullscreen inside a borderless window spanning the display's physical
 *             frame (`display.bounds` = `NSScreen.frame`), including the strip beside the camera housing.
 *  - native:  Chromium HTML fullscreen inside the host window's macOS fullscreen Space, which AppKit
 *             confines to `NSScreen.safeAreaInsets` (the user turned "Around Notch" off).
 */
export type PresentationMode = 'inline' | 'display' | 'native';

export interface PresentationTarget {
  readonly view: WebContentsView;
  readonly title: string;
}

/**
 * Presents Chromium's own HTML fullscreen. Every source view is created with
 * `disableHtmlFullscreenWindowResize: true`, so on a page's `requestFullscreen()` Chromium enters real
 * tab fullscreen (document.fullscreenElement, :fullscreen styles, fullscreenchange, Escape handling by
 * its ExclusiveAccessManager) without touching any window, and emits `enter-html-full-screen`.
 * This class only decides which window the WebContentsView lives in and how large that window is;
 * it never edits the page's DOM or CSS.
 *
 * Source: electron v44.9.3 shell/browser/api/electron_api_web_contents.cc — SetHtmlApiFullscreen()
 * skips owner_window_->SetFullScreen() when ShouldDisableHtmlFullscreenWindowResize() is true.
 */
export class DisplayPresenter {
  private modeValue: PresentationMode = 'inline';
  private target: PresentationTarget | null = null;
  private window: BaseWindow | null = null;
  private displayID: number | null = null;
  private probe: ChildProcessWithoutNullStreams | null = null;
  private exitTimer: NodeJS.Timeout | null = null;
  /** Native mode only: the host window was already in a fullscreen Space before the page asked. */
  private hostWasFullScreen = false;
  private readonly onMetrics = (_event: unknown, display: Display): void => this.refit(display);
  private readonly onRemoved = (_event: unknown, display: Display): void => {
    if (display.id === this.displayID) this.requestExit('display removed');
  };
  private readonly onAppActive = (): void => this.applyLevel(true);
  private readonly onAppInactive = (): void => { if (!this.probe) this.applyLevel(false); };

  constructor(
    private readonly host: BaseWindow,
    /** Puts the view back into the host window and lays it out. */
    private readonly restoreInline: (view: WebContentsView) => void,
    private readonly onChange: (mode: PresentationMode, target: PresentationTarget | null) => void,
  ) {
    host.on('leave-full-screen', () => {
      // The user left the macOS fullscreen Space (green button, ⌃⌘F) while the page was fullscreen.
      if (this.modeValue === 'native') this.requestExit('window left fullscreen');
    });
  }

  get mode(): PresentationMode { return this.modeValue; }
  get presenting(): PresentationTarget | null { return this.target; }

  /** Call from the view's `enter-html-full-screen`. */
  enter(target: PresentationTarget, usesEntireDisplay: boolean): void {
    if (this.modeValue !== 'inline') {
      if (this.target?.view === target.view) return;
      // A different source went fullscreen: end the first page's fullscreen and return it first.
      const previous = this.target?.view.webContents;
      if (previous && !previous.isDestroyed()) {
        previous.executeJavaScript('document.fullscreenElement && document.exitFullscreen()', true).catch(() => undefined);
      }
      this.finish();
    }
    this.target = target;
    if (!usesEntireDisplay) {
      this.modeValue = 'native';
      this.hostWasFullScreen = this.host.isFullScreen();
      if (!this.hostWasFullScreen) this.host.setFullScreen(true);
      this.onChange(this.modeValue, target);
      return;
    }
    const display = screen.getDisplayMatching(this.host.getBounds());
    const bounds = display.bounds;
    const window = new BaseWindow({
      ...bounds,
      show: false,
      frame: false,
      // Without a frame, ElectronNSWindow's constrainFrameRect returns the requested frame unchanged,
      // so the window may cover the menu bar strip on either side of the camera housing.
      enableLargerThanScreen: true,
      // fullscreenable:false gives NSWindowCollectionBehaviorFullScreenAuxiliary, so the window can
      // also appear over a host window that is itself in a fullscreen Space.
      fullscreenable: false,
      resizable: false,
      movable: false,
      // Exits go through the page (Escape, provider button) or requestExit(), never a bare window close.
      closable: false,
      minimizable: false,
      maximizable: false,
      hasShadow: false,
      roundedCorners: false,
      backgroundColor: '#000000',
      title: target.title,
    });
    this.window = window;
    this.displayID = display.id;
    this.modeValue = 'display';
    window.setBounds(bounds);
    this.host.contentView.removeChildView(target.view);
    window.contentView.addChildView(target.view);
    target.view.setBounds({ x: 0, y: 0, width: bounds.width, height: bounds.height });
    window.on('closed', () => {
      // Closed by the system or the user (for example ⌘W routed to it): restore, never leave the view orphaned.
      if (this.window === window) { this.window = null; this.requestExit('presentation window closed'); }
    });
    this.applyLevel(true);
    window.show();
    window.focus();
    target.view.webContents.focus();
    screen.on('display-metrics-changed', this.onMetrics);
    screen.on('display-removed', this.onRemoved);
    app.on('did-become-active', this.onAppActive);
    app.on('did-resign-active', this.onAppInactive);
    this.startProbe(display.id);
    this.onChange(this.modeValue, target);
  }

  /** Call from the view's `leave-html-full-screen`. */
  leave(view: WebContentsView): void {
    if (this.target?.view !== view) return;
    this.finish();
  }

  /**
   * Asks the page to leave fullscreen through the standard API, so the provider's player sees the
   * normal exit sequence. If Chromium does not report the exit, presentation is torn down anyway.
   */
  requestExit(reason: string): void {
    const target = this.target;
    if (!target) return;
    const contents = target.view.webContents;
    if (!contents.isDestroyed()) {
      contents.executeJavaScript('document.fullscreenElement ? document.exitFullscreen().then(() => true, () => false) : false', true)
        .catch(() => false);
    }
    if (this.exitTimer) clearTimeout(this.exitTimer);
    this.exitTimer = setTimeout(() => {
      this.exitTimer = null;
      if (this.target === target) {
        console.warn(`[presentation] page did not leave fullscreen after ${reason}; restoring the view`);
        this.finish();
      }
    }, 1500);
  }

  private finish(): void {
    if (this.exitTimer) { clearTimeout(this.exitTimer); this.exitTimer = null; }
    const target = this.target;
    const mode = this.modeValue;
    this.target = null;
    this.modeValue = 'inline';
    if (mode === 'native') {
      if (!this.hostWasFullScreen && !this.host.isDestroyed() && this.host.isFullScreen()) this.host.setFullScreen(false);
      this.hostWasFullScreen = false;
    } else if (mode === 'display') {
      screen.off('display-metrics-changed', this.onMetrics);
      screen.off('display-removed', this.onRemoved);
      app.off('did-become-active', this.onAppActive);
      app.off('did-resign-active', this.onAppInactive);
      this.stopProbe();
      const window = this.window;
      this.window = null;
      this.displayID = null;
      if (target && window && !window.isDestroyed()) window.contentView.removeChildView(target.view);
      if (target && !target.view.webContents.isDestroyed()) this.restoreInline(target.view);
      if (window && !window.isDestroyed()) window.destroy();
      if (!this.host.isDestroyed()) {
        this.host.focus();
        if (target && !target.view.webContents.isDestroyed()) target.view.webContents.focus();
      }
    }
    this.onChange('inline', null);
  }

  /** Display configuration changes re-apply the original display's frame; playback never moves displays. */
  private refit(display: Display): void {
    if (display.id !== this.displayID || !this.window || !this.target) return;
    this.window.setBounds(display.bounds);
    this.target.view.setBounds({ x: 0, y: 0, width: display.bounds.width, height: display.bounds.height });
  }

  /** Above menu titles and status items (NSStatusWindowLevel + 1, as in EdgeToEdgeVideoWindow). */
  private applyLevel(cover: boolean): void {
    if (!this.window || this.window.isDestroyed()) return;
    if (cover) this.window.setAlwaysOnTop(true, 'status', 1);
    else this.window.setAlwaysOnTop(false);
  }

  private startProbe(displayID: number): void {
    const helper = probePath();
    if (!helper) {
      console.warn('[presentation] streamy-display-cover not found; the video window steps back whenever the app is inactive');
      return;
    }
    const probe = spawn(helper, [String(displayID), String(process.pid)], { stdio: ['pipe', 'pipe', 'pipe'] });
    this.probe = probe;
    createInterface({ input: probe.stdout }).on('line', (line) => {
      if (this.probe !== probe) return;
      if (line === 'cover') this.applyLevel(true);
      else if (line === 'normal') this.applyLevel(false);
    });
    probe.stderr.on('data', (chunk: Buffer) => console.warn('[display-cover]', chunk.toString().trim()));
    probe.on('exit', () => { if (this.probe === probe) this.probe = null; });
    probe.on('error', (error) => { console.warn('[display-cover] failed:', error.message); if (this.probe === probe) this.probe = null; });
  }

  private stopProbe(): void {
    const probe = this.probe;
    this.probe = null;
    if (probe) { probe.stdin.end(); probe.kill(); }
  }
}

function probePath(): string | null {
  const candidates = [
    // Packaged: Streamy Player.app/Contents/MacOS/streamy-display-cover
    join(process.resourcesPath, '..', 'MacOS', 'streamy-display-cover'),
    // Development (`npm start` after scripts/build-native.sh)
    join(app.getAppPath(), 'build', 'native', 'streamy-display-cover'),
  ];
  return candidates.find((candidate) => existsSync(candidate)) ?? null;
}
