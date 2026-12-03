// Streamy Watch Party Sync — Bridge injected into streamy.adityakinjawadekar.com
// Announces extension presence and relays messages between the web app and background.js.

(() => {
  const VERSION = "1.1.0";

  function markPresent() {
    if (document.documentElement) {
      document.documentElement.dataset.streamyExtension = VERSION;
    }
    window.postMessage({ source: "streamy-extension", type: "READY", version: VERSION }, "*");
  }

  markPresent();
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", markPresent, { once: true });
  }

  window.addEventListener("message", (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.source !== "streamy-web") return;

    if (data.type === "PING") {
      markPresent();
      window.postMessage({ source: "streamy-extension", type: "PONG", version: VERSION }, "*");
      return;
    }

    try {
      chrome.runtime.sendMessage(data, (response) => {
        if (chrome.runtime.lastError) return;
        if (data.requestId) {
          window.postMessage(
            { source: "streamy-extension", type: "RESPONSE", requestId: data.requestId, response },
            "*"
          );
        }
      });
    } catch (_) {}
  });

  chrome.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== "object") return;
    window.postMessage({ ...msg, source: "streamy-extension" }, "*");
  });
})();
