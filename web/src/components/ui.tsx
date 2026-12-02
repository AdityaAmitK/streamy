import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { AlertCircle, CheckCircle2, ChevronLeft, ChevronRight, Globe, Info, Laptop, Smartphone, Tablet, X } from "lucide-react";
import { Link } from "../lib/router";
import { serviceById, serviceIcon } from "../lib/services";
import { image, type TitleSummary } from "../lib/tmdb";
import { dismissToast, toasts } from "../lib/toast";
import { useStore } from "../lib/store";

export function ServiceBadge({ service, size = 28 }: { service: string; size?: number }) {
  const known = serviceById(service);
  if (!known) {
    return (
      <span className="service-badge" style={{ width: size, height: size, display: "grid", placeItems: "center", borderRadius: size * 0.22 }}>
        <Globe size={size * 0.6} />
      </span>
    );
  }
  return (
    <span className="service-badge" style={{ width: size, height: size, borderRadius: size * 0.22 }}>
      <img src={serviceIcon(known.id)} alt="" width={size} height={size} loading="lazy" />
    </span>
  );
}

export function serviceName(id: string): string {
  return serviceById(id)?.name ?? (id ? id.charAt(0).toUpperCase() + id.slice(1) : "Web");
}

export function PosterCard({ title, badge }: { title: TitleSummary; badge?: ReactNode }) {
  const art = image(title.poster, "w342");
  const kind = title.mediaType === "tv" ? "Series" : "Film";
  return (
    <Link to={`/title/${title.mediaType}/${title.id}`} className="poster" aria-label={`${title.title}${title.year ? `, ${title.year}` : ""}, ${kind}`}>
      <div className="poster-art">
        {art ? <img src={art} alt="" loading="lazy" /> : <div className="fallback">{title.title}</div>}
        {badge && <div className="corner">{badge}</div>}
      </div>
      <div className="poster-meta">
        <b title={title.title}>{title.title}</b>
        <span>{[title.year, kind].filter(Boolean).join(" · ")}</span>
      </div>
    </Link>
  );
}

/** Horizontal shelf with paging arrows that appear on hover, like the Mac app's shelves. */
export function Shelf({ children, className = "" }: { children: ReactNode; className?: string }) {
  const ref = useRef<HTMLDivElement>(null);
  const [edges, setEdges] = useState({ back: false, forward: false });
  const measure = useCallback(() => {
    const el = ref.current;
    if (!el) return;
    setEdges({ back: el.scrollLeft > 4, forward: el.scrollLeft + el.clientWidth < el.scrollWidth - 4 });
  }, []);
  useEffect(() => {
    measure();
    const el = ref.current;
    if (!el) return;
    const observer = new ResizeObserver(measure);
    observer.observe(el);
    return () => observer.disconnect();
  }, [measure, children]);
  const page = (direction: number) => ref.current?.scrollBy({ left: direction * ref.current.clientWidth * 0.85 });
  return (
    <div className="shelf-wrap">
      <button className="shelf-arrow prev" hidden={!edges.back} onClick={() => page(-1)} aria-label="Scroll back" tabIndex={-1}>
        <span>
          <ChevronLeft />
        </span>
      </button>
      <div className={`shelf ${className}`} ref={ref} onScroll={measure}>
        {children}
      </div>
      <button className="shelf-arrow next" hidden={!edges.forward} onClick={() => page(1)} aria-label="Scroll forward" tabIndex={-1}>
        <span>
          <ChevronRight />
        </span>
      </button>
    </div>
  );
}

export function PosterSkeletons({ count = 8, grid = false }: { count?: number; grid?: boolean }) {
  return (
    <div className={grid ? "poster-grid" : "shelf"} aria-hidden="true">
      {Array.from({ length: count }, (_, i) => (
        <div key={i} className="poster">
          <div className="poster-art skeleton" />
          <div className="skeleton" style={{ height: 12, width: "70%" }} />
        </div>
      ))}
    </div>
  );
}

export function Empty({ icon, title, children, action }: { icon: ReactNode; title: string; children?: ReactNode; action?: ReactNode }) {
  return (
    <div className="empty">
      {icon}
      <h3>{title}</h3>
      {children && <p>{children}</p>}
      {action}
    </div>
  );
}

export function Notice({ tone = "info", children }: { tone?: "info" | "error"; children: ReactNode }) {
  return (
    <div className={`notice ${tone === "error" ? "error" : ""}`} role={tone === "error" ? "alert" : "status"}>
      {tone === "error" ? <AlertCircle /> : <Info />}
      <div>{children}</div>
    </div>
  );
}

export function Modal({ title, onClose, children, labelledBy = "modal-title" }: { title: string; onClose: () => void; children: ReactNode; labelledBy?: string }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    const first = ref.current?.querySelector<HTMLElement>("input, select, textarea, button:not([data-close])");
    first?.focus();
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") onClose();
      if (event.key === "Tab" && ref.current) {
        const focusable = [...ref.current.querySelectorAll<HTMLElement>("a[href], button:not(:disabled), input, select, textarea")];
        if (!focusable.length) return;
        const [head, tail] = [focusable[0], focusable[focusable.length - 1]];
        if (event.shiftKey && document.activeElement === head) {
          event.preventDefault();
          tail.focus();
        } else if (!event.shiftKey && document.activeElement === tail) {
          event.preventDefault();
          head.focus();
        }
      }
    };
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("keydown", onKey);
      previous?.focus?.();
    };
  }, [onClose]);
  return (
    <div className="overlay" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="modal" role="dialog" aria-modal="true" aria-labelledby={labelledBy} ref={ref}>
        <div className="row between">
          <h2 id={labelledBy}>{title}</h2>
          <button className="btn ghost icon sm" onClick={onClose} aria-label="Close" data-close>
            <X />
          </button>
        </div>
        {children}
      </div>
    </div>
  );
}

export function Toasts() {
  const list = useStore(toasts);
  return (
    <div className="toasts" aria-live="polite">
      {list.map((t) => (
        <div key={t.id} className={`toast ${t.tone}`} role={t.tone === "error" ? "alert" : "status"}>
          {t.tone === "success" ? <CheckCircle2 /> : t.tone === "error" ? <AlertCircle /> : <Info />}
          <span>{t.text}</span>
          {t.action && (
            <button
              className="btn sm"
              onClick={() => {
                t.action!.run();
                dismissToast(t.id);
              }}
            >
              {t.action.label}
            </button>
          )}
          <button className="btn ghost icon sm" aria-label="Dismiss" onClick={() => dismissToast(t.id)}>
            <X />
          </button>
        </div>
      ))}
    </div>
  );
}

export function Avatar({ name, size, speaking }: { name: string; size?: "sm" | "lg"; speaking?: boolean }) {
  const initials = name
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0]?.toUpperCase())
    .join("");
  // A stable hue per name so people are easy to tell apart.
  let hash = 0;
  for (const ch of name) hash = (hash * 31 + ch.charCodeAt(0)) | 0;
  const hue = Math.abs(hash) % 360;
  return (
    <span
      className={`avatar ${size ?? ""} ${speaking ? "speaking" : ""}`}
      style={{ background: `hsl(${hue} 45% 48%)` }}
      aria-hidden="true"
    >
      {initials || "?"}
    </span>
  );
}

export function platformLabel(platform: string): string {
  switch (platform) {
    case "macos":
      return "Mac";
    case "ios":
      return "iPhone";
    case "ipados":
      return "iPad";
    case "android":
      return "Android";
    default:
      return "Web";
  }
}

export function PlatformIcon({ platform, size = 14 }: { platform: string; size?: number }) {
  if (platform === "macos") return <Laptop size={size} aria-label="Mac" />;
  if (platform === "ios" || platform === "android") return <Smartphone size={size} aria-label={platformLabel(platform)} />;
  if (platform === "ipados") return <Tablet size={size} aria-label="iPad" />;
  return <Globe size={size} aria-label="Web" />;
}

export function Switch({ checked, onChange, label, disabled }: { checked: boolean; onChange: (v: boolean) => void; label: string; disabled?: boolean }) {
  return <button className="switch" role="switch" aria-checked={checked} aria-label={label} disabled={disabled} onClick={() => onChange(!checked)} />;
}
