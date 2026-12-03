import { ipcRenderer } from 'electron';

// Sandbox preloads can import Electron, but cannot require local modules.
if (process.isMainFrame && location.origin === 'https://streamy.adityakinjawadekar.com') {
  const version = '1.2.0';
  const reply = (message: object) => {
    window.postMessage({ ...message, source: 'streamy-extension' }, location.origin);
  };
  const announce = () => {
    document.documentElement.dataset.streamyExtension = version;
    reply({ type: 'READY', version });
  };
  if (document.documentElement) announce();
  else document.addEventListener('DOMContentLoaded', announce, { once: true });

  window.addEventListener('message', (event) => {
    if (event.source !== window || event.origin !== location.origin || event.data?.source !== 'streamy-web') return;
    if (event.data.type === 'PING') reply({ type: 'PONG', version });
    else ipcRenderer.send('streamy:party', event.data);
  });
  ipcRenderer.on('streamy:party', (_event, message: object) => reply(message));

  // Keep a draggable strip clear of the native Windows caption buttons.
  if (process.platform === 'win32') {
    document.addEventListener('DOMContentLoaded', () => {
      const bar = document.createElement('div');
      bar.setAttribute('aria-hidden', 'true');
      bar.style.cssText = 'position:fixed;top:0;left:0;width:env(titlebar-area-width,calc(100% - 140px));height:38px;background:#111114;z-index:2147483647;-webkit-app-region:drag';
      document.documentElement.append(bar);
      document.body.style.setProperty('border-top', '38px solid #111114', 'important');
      document.body.style.setProperty('box-sizing', 'border-box', 'important');
    }, { once: true });
  }
}
