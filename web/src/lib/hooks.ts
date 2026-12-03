import { useEffect, useRef, useState } from "react";
import { session } from "./auth";
import { client, errorMessage, type FnRef } from "./client";
import { useStore } from "./store";

export interface AsyncState<T> {
  data?: T;
  error?: string;
  loading: boolean;
}

export function useAsync<T>(run: (() => Promise<T>) | null, deps: unknown[]): AsyncState<T> {
  const [state, setState] = useState<AsyncState<T>>({ loading: !!run });
  useEffect(() => {
    if (!run) {
      setState({ loading: false });
      return;
    }
    let alive = true;
    setState((prev) => ({ data: prev.data, loading: true }));
    run().then(
      (data) => alive && setState({ data, loading: false }),
      (error) => alive && setState({ error: errorMessage(error), loading: false }),
    );
    return () => {
      alive = false;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, deps);
  return state;
}

/**
 * Live backend query over the WebSocket. Pass `null` args to skip. `requireAuth` waits for a signed-in session.
 * The last good `data` survives socket reconnects and token renewals (the client resubscribes on its own); it is only
 * cleared when the args change or the person signs out.
 */
export function useLiveQuery<R>(
  query: FnRef<"query", R>,
  args: Record<string, unknown> | null,
  requireAuth = false,
): { data?: R; error?: string } {
  const userId = useStore(session)?.user.id ?? null;
  const key = args ? JSON.stringify(args) : null;
  const scope = key === null || (requireAuth && !userId) ? null : `${query.name}|${requireAuth ? userId : ""}|${key}`;
  const [state, setState] = useState<{ scope: string | null; data?: R; error?: string }>({ scope: null });
  useEffect(() => {
    if (scope === null || key === null) {
      setState({ scope: null });
      return;
    }
    setState((prev) => (prev.scope === scope ? prev : { scope }));
    const unsubscribe = client.onUpdate(
      query,
      JSON.parse(key),
      (data: R) => setState({ scope, data }),
      // Keep the last good data next to the error: a rejected subscription is retried and usually recovers.
      (error: Error) => setState((prev) => ({ scope, data: prev.scope === scope ? prev.data : undefined, error: errorMessage(error) })),
    );
    return () => unsubscribe();
    // `scope` covers query, args and the signed-in user.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [scope]);
  return state.scope === scope && scope !== null ? { data: state.data, error: state.error } : {};
}

export function useDebounced<T>(value: T, ms = 300): T {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const id = setTimeout(() => setDebounced(value), ms);
    return () => clearTimeout(id);
  }, [value, ms]);
  return debounced;
}

/** Re-renders on an interval (for live clocks). */
export function useTicker(ms: number, enabled = true): number {
  const [tick, setTick] = useState(0);
  useEffect(() => {
    if (!enabled) return;
    const id = setInterval(() => setTick((t) => t + 1), ms);
    return () => clearInterval(id);
  }, [ms, enabled]);
  return tick;
}

export function useLatest<T>(value: T) {
  const ref = useRef(value);
  ref.current = value;
  return ref;
}

export function useTitle(title: string) {
  useEffect(() => {
    document.title = title ? `${title} · Streamy` : "Streamy";
  }, [title]);
}
