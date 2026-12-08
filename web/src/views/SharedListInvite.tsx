import { useEffect, useState } from "react";
import { Check, ExternalLink, ListVideo, Users } from "lucide-react";
import { Empty } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { api, client, type SharedWatchlistPreview } from "../lib/client";
import { useTitle } from "../lib/hooks";
import { Link, navigate, useParams } from "../lib/router";
import { useStore } from "../lib/store";
import { toast } from "../lib/toast";

export function SharedListInvite() {
  const { code: rawCode } = useParams();
  const code = (rawCode ?? "").trim().toUpperCase();
  const user = useStore(session)?.user;
  const [preview, setPreview] = useState<SharedWatchlistPreview | null | undefined>(undefined);
  const [joining, setJoining] = useState(false);

  useTitle(preview ? `${preview.name} · Shared Watchlist` : `Shared Watchlist ${code}`);

  useEffect(() => {
    if (!user || code.length !== 6) {
      setPreview(undefined);
      return;
    }
    let cancelled = false;
    client
      .query(api.watchlist.preview, { code })
      .then((res) => {
        if (!cancelled) setPreview(res);
      })
      .catch(() => {
        if (!cancelled) setPreview(null);
      });
    return () => {
      cancelled = true;
    };
  }, [user, code]);

  async function join() {
    if (!user) {
      signIn();
      return;
    }
    setJoining(true);
    try {
      const res = await client.mutation(api.watchlist.joinByCode, { code });
      toast(res.joined ? `Joined ${res.name}` : `Opened ${res.name}`);
      navigate(`/watchlist?list=${encodeURIComponent(res.id)}`);
    } catch (err) {
      toast(err instanceof Error ? err.message : "Could not join shared watchlist.", "error");
    } finally {
      setJoining(false);
    }
  }

  if (code.length !== 6) {
    return (
      <div className="center-screen">
        <Empty
          icon={<ListVideo />}
          title="Invalid invite link"
          action={
            <Link to="/watchlist" className="btn primary">
              Go to Watchlist
            </Link>
          }
        >
          Check the 6-character invite code and try again.
        </Empty>
      </div>
    );
  }

  return (
    <div className="center-screen">
      <div className="card" style={{ maxWidth: 440, width: "100%", padding: 24 }}>
        <div className="row" style={{ gap: 10, marginBottom: 10 }}>
          <Users size={22} />
          <h1 style={{ margin: 0, fontSize: 22 }}>{preview?.name ?? `Shared Watchlist (${code})`}</h1>
        </div>
        {!user ? (
          <>
            <p className="muted" style={{ marginBottom: 18 }}>
              Sign in to join this shared watchlist, add videos anytime, and watch together in Streamy.
            </p>
            <button className="btn primary" onClick={() => signIn()}>
              Sign in to join
            </button>
          </>
        ) : preview === null ? (
          <>
            <p className="muted" style={{ marginBottom: 18 }}>
              This invite link is no longer active or the code was reset.
            </p>
            <Link to="/watchlist" className="btn">
              Back to Watchlist
            </Link>
          </>
        ) : (
          <>
            <p className="muted" style={{ marginBottom: 18 }}>
              {preview
                ? `Hosted by ${preview.ownerName} · ${preview.memberCount} member${preview.memberCount === 1 ? "" : "s"} · ${preview.toWatchCount} to watch`
                : "Add videos anytime — then jump into a live Watch Room whenever you’re ready."}
            </p>
            <div className="row wrap" style={{ gap: 10 }}>
              <button className="btn primary" disabled={joining} onClick={join}>
                {preview?.alreadyMember ? (
                  <>
                    <Check size={16} /> Open Shared Watchlist
                  </>
                ) : (
                  joining ? "Joining…" : "Join Shared Watchlist"
                )}
              </button>
              <a className="btn" href={`streamy://list/${code}`}>
                <ExternalLink size={16} /> Open in App
              </a>
            </div>
          </>
        )}
      </div>
    </div>
  );
}
