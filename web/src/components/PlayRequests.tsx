import { useEffect, useState } from "react";
import { MonitorPlay, PartyPopper, Play, X } from "lucide-react";
import { openExternal, startPartyWith } from "../lib/actions";
import { api, convex, deviceId, type PlayRequest } from "../lib/convex";
import { useConvexQuery } from "../lib/hooks";
import { serviceForURL } from "../lib/services";
import { navigate } from "../lib/router";
import { ServiceBadge } from "./ui";

/** Shows titles sent from Streamy on Mac or iOS with "Play On → this browser". */
export function PlayRequests() {
  const pending = useConvexQuery(api.play.pending, { deviceId: deviceId() }, true);
  const [handled, setHandled] = useState<Set<string>>(new Set());
  const request = (pending.data ?? []).find((r: PlayRequest) => !handled.has(r.id));

  const finish = (r: PlayRequest) => {
    setHandled((prev) => new Set(prev).add(r.id));
    void convex.mutation(api.play.done, { id: r.id }).catch(() => {});
  };

  // A party invite opens straight in this tab.
  useEffect(() => {
    if (!request) return;
    const party = request.url.match(/(?:streamy:\/\/party\/|\/party\/)([A-Za-z0-9-]+)/);
    if (party) {
      finish(request);
      navigate(`/party/${party[1].toUpperCase()}`);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [request?.id]);

  if (!request) return null;
  const service = serviceForURL(request.url);
  return (
    <div className="banner" role="status">
      {service ? <ServiceBadge service={service.id} size={34} /> : <MonitorPlay />}
      <div className="info">
        <b>{request.title || "Something to watch"}</b>
        <span>Sent from another device{service ? ` · ${service.name}` : ""}</span>
      </div>
      <button
        className="btn primary sm"
        onClick={() => {
          openExternal(request.url);
          finish(request);
        }}
      >
        <Play />
        Play
      </button>
      <button
        className="btn sm"
        onClick={() => {
          startPartyWith({ url: request.url, title: request.title, service: service?.id });
          finish(request);
        }}
      >
        <PartyPopper />
        Watch together
      </button>
      <button className="btn ghost icon sm" aria-label="Dismiss" onClick={() => finish(request)}>
        <X />
      </button>
    </div>
  );
}
