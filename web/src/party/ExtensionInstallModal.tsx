import { useEffect, useState } from "react";
import { CheckCircle2, Download, Puzzle, RefreshCw } from "lucide-react";
import { Modal, Notice } from "../components/ui";
import { EXTENSION_DOWNLOAD_URL, extensionVersion, pingExtension } from "../lib/extension";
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
  const [checking, setChecking] = useState(false);
  const [notFound, setNotFound] = useState(false);

  useEffect(() => {
    if (!open) return;
    setNotFound(false);
    void pingExtension();
  }, [open]);

  // If the extension appears while the modal is open, continue automatically.
  useEffect(() => {
    if (open && version) {
      onContinue();
    }
  }, [open, version, onContinue]);

  const checkAgain = async () => {
    setChecking(true);
    setNotFound(false);
    const ok = await pingExtension();
    setChecking(false);
    if (ok) {
      onContinue();
    } else {
      setNotFound(true);
    }
  };

  if (!open) return null;

  return (
    <Modal onClose={onClose} title="Install Streamy Sync Extension">
      <div className="stack" style={{ gap: 14 }}>
        <p className="muted" style={{ margin: 0, fontSize: "0.9rem" }}>
          To control play, pause, and seek on Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, and FanCode during a web Watch Party, install the lightweight Streamy Sync extension.
        </p>

        <div className="panel" style={{ padding: 14, gap: 8 }}>
          <div className="row" style={{ gap: 8, fontWeight: 600, fontSize: "0.86rem" }}>
            <Puzzle size={16} />
            Quick 3-step install (Chrome, Brave, Edge, Arc)
          </div>
          <ol style={{ margin: "6px 0 0", paddingLeft: 20, fontSize: "0.84rem", lineHeight: 1.55 }} className="muted">
            <li>Download and unzip <code>streamy-extension.zip</code> below.</li>
            <li>Open <code>chrome://extensions</code> and turn on <b>Developer mode</b>.</li>
            <li>Click <b>Load unpacked</b>, select the unzipped folder, then reload this tab.</li>
          </ol>
        </div>

        {notFound && (
          <Notice tone="error">
            Extension not detected yet. After loading it in <code>chrome://extensions</code>, reload this page once so the browser injects the bridge.
          </Notice>
        )}

        <div className="stack" style={{ gap: 8 }}>
          <a className="btn accent lg" href={EXTENSION_DOWNLOAD_URL} download="streamy-extension.zip">
            <Download />
            Download Extension (.zip)
          </a>
          <button type="button" className="btn primary" onClick={() => void checkAgain()} disabled={checking}>
            {checking ? <span className="spinner" /> : <RefreshCw />}
            {checking ? "Checking…" : "I’ve installed it — check again"}
          </button>
          <button type="button" className="btn ghost" onClick={onContinue}>
            <CheckCircle2 />
            {actionLabel} without extension
          </button>
        </div>
      </div>
    </Modal>
  );
}
