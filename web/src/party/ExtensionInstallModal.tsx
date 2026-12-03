import { useEffect, useState } from "react";
import { CheckCircle2, Download, Puzzle, RefreshCw } from "lucide-react";
import { Modal, Notice } from "../components/ui";
import {
  EXTENSION_DOWNLOAD_URL,
  LATEST_EXTENSION_VERSION,
  extensionVersion,
  isExtensionOutdated,
  checkExtension,
} from "../lib/extension";
import { useStore } from "../lib/store";

export function ExtensionInstallModal({
  open,
  actionLabel,
  onClose,
  onContinue,
}: {
  open: boolean;
  actionLabel: string;
  onClose: () => void;
  onContinue: () => void;
}) {
  const version = useStore(extensionVersion);
  const outdated = isExtensionOutdated(version);
  const isUpdate = !!version && outdated;
  const [checking, setChecking] = useState(false);
  const [notFound, setNotFound] = useState(false);

  useEffect(() => {
    if (!open) return;
    setNotFound(false);
    void checkExtension();
  }, [open]);

  // If the latest extension appears while the modal is open, continue automatically.
  useEffect(() => {
    if (open && version && !isExtensionOutdated(version)) {
      onContinue();
    }
  }, [open, version, onContinue]);

  const checkAgain = async () => {
    setChecking(true);
    setNotFound(false);
    const ok = await checkExtension();
    setChecking(false);
    const current = extensionVersion.get();
    if (ok && current && !isExtensionOutdated(current)) {
      onContinue();
    } else {
      setNotFound(true);
    }
  };

  if (!open) return null;

  return (
    <Modal onClose={onClose} title={isUpdate ? `Update Streamy Sync Extension (v${LATEST_EXTENSION_VERSION})` : "Install Streamy Sync Extension"}>
      <div className="stack" style={{ gap: 14 }}>
        <p className="muted" style={{ margin: 0, fontSize: "0.9rem" }}>
          {isUpdate
            ? `You have v${version} installed. Update to v${LATEST_EXTENSION_VERSION} to get the minimizable playback, chat, and voice overlay inside your streaming tabs.`
            : "To control play, pause, and seek on Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, and FanCode during a web Watch Party, install the lightweight Streamy Sync extension."}
        </p>

        <div className="panel" style={{ padding: 14, gap: 8 }}>
          <div className="row" style={{ gap: 8, fontWeight: 600, fontSize: "0.86rem" }}>
            <Puzzle size={16} />
            {isUpdate ? "Quick 3-step update (Chrome, Brave, Edge, Arc)" : "Quick 3-step install (Chrome, Brave, Edge, Arc)"}
          </div>
          {isUpdate ? (
            <ol style={{ margin: "6px 0 0", paddingLeft: 20, fontSize: "0.84rem", lineHeight: 1.55 }} className="muted">
              <li>Download and unzip the new <code>streamy-extension.zip</code> below.</li>
              <li>Open <code>chrome://extensions</code> (or <code>brave://extensions</code>), remove v{version}, and click <b>Load unpacked</b> on the new folder (or click Reload if loaded from the repo).</li>
              <li>Refresh this tab so the browser injects v{LATEST_EXTENSION_VERSION}.</li>
            </ol>
          ) : (
            <ol style={{ margin: "6px 0 0", paddingLeft: 20, fontSize: "0.84rem", lineHeight: 1.55 }} className="muted">
              <li>Download and unzip <code>streamy-extension.zip</code> below.</li>
              <li>Open <code>chrome://extensions</code> and turn on <b>Developer mode</b>.</li>
              <li>Click <b>Load unpacked</b>, select the unzipped folder, then reload this tab.</li>
            </ol>
          )}
        </div>

        {notFound && (
          <Notice tone="error">
            {isUpdate
              ? `Still detecting v${version}. After replacing or reloading the extension, refresh this tab once.`
              : <>Extension not detected yet. After loading it in <code>chrome://extensions</code>, reload this page once so the browser injects the bridge.</>}
          </Notice>
        )}

        <div className="stack" style={{ gap: 8 }}>
          <a className="btn accent lg" href={EXTENSION_DOWNLOAD_URL} download="streamy-extension.zip">
            <Download />
            {isUpdate ? `Download v${LATEST_EXTENSION_VERSION} (.zip)` : "Download Extension (.zip)"}
          </a>
          <button type="button" className="btn primary" onClick={() => void checkAgain()} disabled={checking}>
            {checking ? <span className="spinner" /> : <RefreshCw />}
            {checking ? "Checking…" : isUpdate ? "I’ve updated — check again" : "I’ve installed it — check again"}
          </button>
          <button type="button" className="btn ghost" onClick={onContinue}>
            <CheckCircle2 />
            {isUpdate ? `${actionLabel} with v${version}` : `${actionLabel} without extension`}
          </button>
        </div>
      </div>
    </Modal>
  );
}
