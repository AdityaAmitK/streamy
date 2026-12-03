// Streamy Watch Party Sync — Bridge injected into streamy.adityakinjawadekar.com
// Announces extension presence and relays messages between the web app and background.js.

(() => {
  const VERSION = chrome.runtime.getManifest().version;
  const PING_TYPES = new Set(["PING", "STREAMY_EXT_PING", "checkExtension"]);
  const WORKER_TIMEOUT_MS = 1500;

  function contextAlive() {
    try {
      return !!chrome.runtime?.id;
    } catch (_) {
      return false;
    }
  }

  // Once the extension is reloaded or removed this script is orphaned; drop the marker so the page
  // doesn't keep trusting it.
  function clearMarker() {
    if (document.documentElement) delete document.documentElement.dataset.streamyExtension;
  }

  function markPresent() {
    if (document.documentElement) {
      document.documentElement.dataset.streamyExtension = VERSION;
    }
    window.postMessage({ source: "streamy-extension", type: "READY", version: VERSION }, "*");
  }

  // Fresh handshake with the service worker (wakes it if suspended).
  function pingWorker() {
    return new Promise((resolve) => {
      if (!contextAlive()) {
        resolve(null);
        return;
      }
      let done = false;
      const finish = (value) => {
        if (done) return;
        done = true;
        resolve(value);
      };
      const timer = setTimeout(() => finish(null), WORKER_TIMEOUT_MS);
      try {
        chrome.runtime.sendMessage({ type: "EXT_PING" }, (response) => {
          clearTimeout(timer);
          if (chrome.runtime.lastError || !response?.ok) finish(null);
          else finish(response);
        });
      } catch (_) {
        clearTimeout(timer);
        finish(null);
      }
    });
  }

  markPresent();
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", markPresent, { once: true });
  }

  const aliveCheck = setInterval(() => {
    if (contextAlive()) return;
    clearMarker();
    clearInterval(aliveCheck);
  }, 5000);

  window.addEventListener("message", async (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.source !== "streamy-web") return;

    if (PING_TYPES.has(data.type)) {
      const worker = await pingWorker();
      if (!worker) {
        // No live worker behind this bridge: stay silent so the page treats the extension as absent.
        clearMarker();
        return;
      }
      markPresent();
      window.postMessage(
        {
          source: "streamy-extension",
          type: "PONG",
          version: VERSION,
          worker: true,
          attached: !!worker.attached,
          requestId: data.requestId,
        },
        "*"
      );
      return;
    }

    if (!contextAlive()) {
      clearMarker();
      return;
    }
    try {
      chrome.runtime.sendMessage(data, (response) => {
        const failed = !!chrome.runtime.lastError;
        if (!data.requestId) return;
        window.postMessage(
          {
            source: "streamy-extension",
            type: "RESPONSE",
            requestId: data.requestId,
            response: failed ? { ok: false, reason: "worker_unavailable" } : response,
          },
          "*"
        );
      });
    } catch (_) {
      clearMarker();
    }
  });

  // Everything the worker sends this tab (TAB_ATTACHED, PLAYER_STATE, MEDIA_EVENT, SYNC_RESULT such as
  // a play() rejected with autoplay_blocked, PARTY_REPLACED, ...) is forwarded to the page.
  chrome.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== "object") return;
    window.postMessage({ ...msg, source: "streamy-extension" }, "*");
  });
})();
