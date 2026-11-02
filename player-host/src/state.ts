import { app } from 'electron';
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { canPersist, safeURL, type SourceDefinition } from './sources';

/**
 * The host's own preferences and last pages. Stored only in the host's userData directory;
 * the Swift app's files, defaults, and WebKit website data are never read or written here.
 */
interface StoredState {
  version: 1;
  /** Mirrors the Swift `videoUsesEntireDisplay` preference: cover the physical display, not the safe area. */
  usesEntireDisplay: boolean;
  /** Zoom to Fill per source (`videoFill.<id>` in the Swift app). Defaults to true, as there. */
  fill: Record<string, boolean>;
  lastSource: string | null;
  lastPages: Record<string, string>;
}

const DEFAULT_STATE: StoredState = { version: 1, usesEntireDisplay: true, fill: {}, lastSource: null, lastPages: {} };

export class HostState {
  private state: StoredState = structuredClone(DEFAULT_STATE);
  private readonly file = join(app.getPath('userData'), 'player-state-v1.json');
  private saveTimer: NodeJS.Timeout | null = null;
  /** False when an existing file could not be read; it is then never overwritten. */
  private writable = true;

  load(): void {
    let text: string;
    try {
      text = readFileSync(this.file, 'utf8');
    } catch {
      return; // First launch.
    }
    try {
      const parsed = JSON.parse(text) as Partial<StoredState>;
      if (parsed.version !== 1) throw new Error('unknown version');
      this.state = {
        version: 1,
        usesEntireDisplay: typeof parsed.usesEntireDisplay === 'boolean' ? parsed.usesEntireDisplay : true,
        fill: isBooleanRecord(parsed.fill) ? parsed.fill : {},
        lastSource: typeof parsed.lastSource === 'string' ? parsed.lastSource : null,
        lastPages: isStringRecord(parsed.lastPages) ? parsed.lastPages : {},
      };
    } catch (error) {
      this.writable = false;
      console.error(`[state] ${this.file} could not be read and will be kept unchanged:`, error);
    }
  }

  get usesEntireDisplay(): boolean { return this.state.usesEntireDisplay; }
  set usesEntireDisplay(value: boolean) { this.state.usesEntireDisplay = value; this.scheduleSave(); }

  fills(source: SourceDefinition): boolean { return this.state.fill[source.id] ?? true; }
  setFills(source: SourceDefinition, value: boolean): void { this.state.fill[source.id] = value; this.scheduleSave(); }

  get lastSource(): string | null { return this.state.lastSource; }
  set lastSource(id: string | null) { this.state.lastSource = id; this.scheduleSave(); }

  lastPage(source: SourceDefinition): URL | null {
    const stored = this.state.lastPages[source.id];
    const url = stored ? safeURL(stored) : null;
    return url && canPersist(url, source) ? url : null;
  }

  recordPage(source: SourceDefinition, url: URL): void {
    if (!canPersist(url, source) || this.state.lastPages[source.id] === url.href) return;
    this.state.lastPages[source.id] = url.href;
    this.scheduleSave();
  }

  flush(): void {
    if (this.saveTimer) { clearTimeout(this.saveTimer); this.saveTimer = null; }
    if (!this.writable) return;
    try {
      mkdirSync(dirname(this.file), { recursive: true });
      const temporary = `${this.file}.tmp`;
      writeFileSync(temporary, JSON.stringify(this.state, null, 2), { mode: 0o600 });
      renameSync(temporary, this.file);
    } catch (error) {
      console.error('[state] save failed:', error);
    }
  }

  private scheduleSave(): void {
    if (this.saveTimer) return;
    this.saveTimer = setTimeout(() => { this.saveTimer = null; this.flush(); }, 2000);
  }
}

function isBooleanRecord(value: unknown): value is Record<string, boolean> {
  return typeof value === 'object' && value !== null && Object.values(value).every((entry) => typeof entry === 'boolean');
}

function isStringRecord(value: unknown): value is Record<string, string> {
  return typeof value === 'object' && value !== null && Object.values(value).every((entry) => typeof entry === 'string');
}
