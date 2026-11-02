import { createInterface } from 'node:readline';

/**
 * Line-delimited JSON over the host's stdin/stdout, for the Swift app to drive this host as a
 * child process (`Process` with pipes). Only the parent that launched the host holds these pipes,
 * so no socket, port, or token is exposed. stdout carries protocol messages only; logs go to stderr.
 *
 * Protocol version 2 (Streamy.app's `PlayerHost.swift` requires exactly this version).
 * Launch arguments (control mode):
 *   --streamy-control=stdio            enable this channel; the host quits when stdin closes
 *   --streamy-sources=<id>[,<id>…]     the only sources this host may show (engine assignment is Swift's)
 *   --source=<id> --url=<https url>    first page; the URL must be owned by that source
 *   --bounds=<x>,<y>,<w>,<h>           first window frame in screen DIPs (top-left origin)
 * Commands (parent → host):
 *   {"type":"configureSources","sources":[{id,name,homeURL,domains}]}   custom sources (validated)
 *   {"type":"open","source":"jiohotstar","url":"https://…"}               url must be owned by the source
 *   {"type":"select","source":"jiohotstar"}
 *   {"type":"command","source"?:"…","action":"toggle|play|pause|seek|position|live|volume|mute|captions|pip|fullscreen|exitFullscreen","value":0}
 *   {"type":"navigate","source":"…","action":"back|forward|reload|stop"}
 *   {"type":"setFill","source":"jiohotstar","enabled":true}
 *   {"type":"setUsesEntireDisplay","enabled":true}
 *   {"type":"show"} | {"type":"hide"} | {"type":"quit"}
 * Events (host → parent):
 *   {"type":"hello","protocol":2,"electron":"…","chrome":"…","pid":123}
 *   {"type":"busy"}                       another Streamy Player holds this profile; the host exits
 *   {"type":"drm","widevine":{"status":"…","version":"…"}|null,"error":string|null}
 *   {"type":"page","source":"…","url":"…","title":"…","canGoBack":bool,"canGoForward":bool,"loading":bool}
 *   {"type":"video","source":"…","state":{…VideoState…}}
 *   {"type":"presentation","source":"…"|null,"mode":"inline|display|native"}
 *   {"type":"window","visible":bool}
 *   {"type":"route","source":"…","url":"…"}   a link to a source this host does not manage
 *   {"type":"preference","usesEntireDisplay":bool} | {"type":"preference","source":"…","fill":bool}
 *   {"type":"message","source":"…","text":"…"} | {"type":"issue","source":"…","text":"…"}
 *   {"type":"quitting"}                   the host is exiting on purpose (Quit, or the parent asked)
 */
export const PROTOCOL_VERSION = 2;

export type ControlCommand = Record<string, unknown> & { type: string };

export class ControlChannel {
  readonly enabled: boolean;

  constructor(argv: readonly string[]) {
    this.enabled = argv.includes('--streamy-control=stdio');
  }

  listen(handler: (command: ControlCommand) => void, onClose: () => void): void {
    if (!this.enabled) return;
    const lines = createInterface({ input: process.stdin });
    lines.on('line', (line) => {
      if (line.length > 1_000_000) return;
      let parsed: unknown;
      try { parsed = JSON.parse(line); } catch { this.emit({ type: 'error', text: 'invalid JSON' }); return; }
      if (typeof parsed !== 'object' || parsed === null || typeof (parsed as { type?: unknown }).type !== 'string') {
        this.emit({ type: 'error', text: 'command without type' });
        return;
      }
      handler(parsed as ControlCommand);
    });
    // The parent went away: a controlled host must not outlive it.
    lines.on('close', onClose);
    // Writing to a parent that has exited raises EPIPE asynchronously; treat it as the parent leaving.
    process.stdout.on('error', onClose);
  }

  /** `done` runs once the line has been handed to the pipe (used before exiting). */
  emit(event: Record<string, unknown> & { type: string }, done?: () => void): void {
    if (!this.enabled) { done?.(); return; }
    try {
      process.stdout.write(JSON.stringify(event) + '\n', () => done?.());
    } catch {
      done?.();
    }
  }
}
