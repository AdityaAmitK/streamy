import { useEffect, useRef } from "react";
import type { LocalEvent, PlayerAdapter } from "../lib/party";

interface PlayerProps {
  onReady: (adapter: PlayerAdapter | null) => void;
  onLocal: (event: LocalEvent) => void;
  onError: (message: string) => void;
}

// MARK: YouTube IFrame API

let apiPromise: Promise<typeof YT> | null = null;

function loadYouTubeAPI(): Promise<typeof YT> {
  if (window.YT?.Player) return Promise.resolve(window.YT);
  apiPromise ??= new Promise((resolve, reject) => {
    const previous = (window as unknown as { onYouTubeIframeAPIReady?: () => void }).onYouTubeIframeAPIReady;
    (window as unknown as { onYouTubeIframeAPIReady: () => void }).onYouTubeIframeAPIReady = () => {
      previous?.();
      resolve(window.YT);
    };
    const script = document.createElement("script");
    script.src = "https://www.youtube.com/iframe_api";
    script.async = true;
    script.onerror = () => {
      apiPromise = null;
      reject(new Error("Couldn’t load the YouTube player. Check your connection or ad blocker."));
    };
    document.head.appendChild(script);
  });
  return apiPromise;
}

const YT_ERRORS: Record<number, string> = {
  2: "That YouTube link isn’t valid.",
  5: "This video can’t play in an embedded player.",
  100: "This video was removed or is private.",
  101: "The owner doesn’t allow this video to play outside YouTube.",
  150: "The owner doesn’t allow this video to play outside YouTube.",
};

export function YouTubePlayer({ videoId, onReady, onLocal, onError }: PlayerProps & { videoId: string }) {
  const host = useRef<HTMLDivElement>(null);
  const handlers = useRef({ onReady, onLocal, onError });
  handlers.current = { onReady, onLocal, onError };

  useEffect(() => {
    let player: YT.Player | null = null;
    let disposed = false;
    let state = -1;
    let wasBuffering = false;
    let sample: { time: number; at: number; rate: number; playing: boolean } | null = null;
    let poll: ReturnType<typeof setInterval> | undefined;

    const adapter: PlayerAdapter = {
      currentTime: () => player?.getCurrentTime?.() ?? 0,
      duration: () => player?.getDuration?.() ?? 0,
      paused: () => state !== 1 && state !== 3,
      rate: () => player?.getPlaybackRate?.() ?? 1,
      buffering: () => state === 3,
      play: () =>
        new Promise<void>((resolve, reject) => {
          if (!player) return reject(new Error("not ready"));
          player.playVideo();
          // Autoplay with sound can be blocked; YouTube then stays unstarted or paused.
          const started = Date.now();
          const check = setInterval(() => {
            if (state === 1 || state === 3) {
              clearInterval(check);
              resolve();
            } else if (Date.now() - started > 2000) {
              clearInterval(check);
              reject(new Error("blocked"));
            }
          }, 150);
        }),
      pause: () => player?.pauseVideo(),
      seek: (seconds) => {
        player?.seekTo(seconds, true);
        sample = null;
      },
      setRate: (rate) => player?.setPlaybackRate(rate),
    };

    loadYouTubeAPI()
      .then((api) => {
        if (disposed || !host.current) return;
        const mount = document.createElement("div");
        mount.className = "yt-host";
        host.current.replaceChildren(mount);
        player = new api.Player(mount, {
          videoId,
          width: "100%",
          height: "100%",
          playerVars: { playsinline: 1, rel: 0, modestbranding: 1, enablejsapi: 1, origin: location.origin },
          events: {
            onReady: () => {
              if (disposed) return;
              handlers.current.onReady(adapter);
              // YouTube has no seek event: a jump in position that playback alone can't explain is a seek.
              poll = setInterval(() => {
                if (!player?.getCurrentTime) return;
                const now = Date.now();
                const time = player.getCurrentTime();
                const playing = state === 1;
                if (sample && !wasBuffering) {
                  const expected = sample.time + (sample.playing ? ((now - sample.at) / 1000) * sample.rate : 0);
                  if (Math.abs(time - expected) > 2) handlers.current.onLocal("seek");
                }
                wasBuffering = state === 3;
                sample = { time, at: now, rate: player.getPlaybackRate?.() ?? 1, playing };
              }, 500);
            },
            onStateChange: (event) => {
              state = event.data;
              if (state === 1) handlers.current.onLocal("play");
              else if (state === 2) handlers.current.onLocal("pause");
              if (state === 3) wasBuffering = true;
            },
            onPlaybackRateChange: () => handlers.current.onLocal("rate"),
            onError: (event) => handlers.current.onError(YT_ERRORS[event.data] ?? "YouTube couldn’t play this video."),
          },
        });
      })
      .catch((error: Error) => handlers.current.onError(error.message));

    return () => {
      disposed = true;
      clearInterval(poll);
      handlers.current.onReady(null);
      try {
        player?.destroy();
      } catch {
        /* already gone */
      }
    };
  }, [videoId]);

  return <div ref={host} className="yt-host" />;
}

// MARK: HTML5 video (mp4, webm, mov, HLS)

export function VideoPlayer({ url, hls, onReady, onLocal, onError }: PlayerProps & { url: string; hls: boolean }) {
  const video = useRef<HTMLVideoElement>(null);
  const handlers = useRef({ onReady, onLocal, onError });
  handlers.current = { onReady, onLocal, onError };

  useEffect(() => {
    const element = video.current;
    if (!element) return;
    let disposed = false;
    let hlsInstance: { destroy(): void } | null = null;
    let waiting = false;

    const adapter: PlayerAdapter = {
      currentTime: () => element.currentTime,
      duration: () => (Number.isFinite(element.duration) ? element.duration : 0),
      paused: () => element.paused,
      rate: () => element.playbackRate,
      buffering: () => waiting,
      play: () => element.play(),
      pause: () => element.pause(),
      seek: (seconds) => {
        element.currentTime = seconds;
      },
      setRate: (rate) => {
        element.playbackRate = rate;
      },
    };

    const on = (type: string, fn: () => void) => element.addEventListener(type, fn);
    on("play", () => handlers.current.onLocal("play"));
    on("pause", () => !element.ended && handlers.current.onLocal("pause"));
    on("seeked", () => handlers.current.onLocal("seek"));
    on("ratechange", () => handlers.current.onLocal("rate"));
    on("waiting", () => (waiting = true));
    on("playing", () => (waiting = false));
    on("canplay", () => (waiting = false));
    on("error", () => handlers.current.onError("This video couldn’t be loaded. The link may have expired or block other sites."));
    const ready = () => !disposed && handlers.current.onReady(adapter);
    element.addEventListener("loadedmetadata", ready, { once: true });

    if (hls && !element.canPlayType("application/vnd.apple.mpegurl")) {
      import("hls.js")
        .then(({ default: Hls }) => {
          if (disposed) return;
          if (!Hls.isSupported()) {
            handlers.current.onError("This browser can’t play HLS streams.");
            return;
          }
          const instance = new Hls({ enableWorker: true });
          hlsInstance = instance;
          instance.on(Hls.Events.ERROR, (_e, data) => {
            if (data.fatal) handlers.current.onError("The stream stopped loading.");
          });
          instance.loadSource(url);
          instance.attachMedia(element);
        })
        .catch(() => handlers.current.onError("Couldn’t load the stream player."));
    } else {
      element.src = url;
    }

    return () => {
      disposed = true;
      hlsInstance?.destroy();
      element.removeAttribute("src");
      element.load();
      handlers.current.onReady(null);
    };
  }, [url, hls]);

  return <video ref={video} controls playsInline preload="auto" crossOrigin={undefined} />;
}
