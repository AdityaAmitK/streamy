import { useEffect, useRef, useState } from "react";
import type { FunctionReference } from "convex/server";
import { authenticated, convex, errorMessage } from "./convex";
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

/* eslint-disable @typescript-eslint/no-explicit-any */
/** Live Convex query. Pass `null` args to skip. `requireAuth` waits for a signed-in session. */
export function useConvexQuery<R>(
  query: FunctionReference<"query", "public", any, R>,
  args: Record<string, unknown> | null,
  requireAuth = false,
): { data?: R; error?: string } {
  const isAuthed = useStore(authenticated);
  const [state, setState] = useState<{ data?: R; error?: string }>({});
  const key = args ? JSON.stringify(args) : null;
  useEffect(() => {
    if (key === null || (requireAuth && !isAuthed)) {
      setState({});
      return;
    }
    const unsubscribe = convex.onUpdate(
      query,
      JSON.parse(key),
      (data: R) => setState({ data }),
      (error: Error) => setState({ error: errorMessage(error) }),
    );
    return () => unsubscribe();
  }, [query, key, requireAuth, isAuthed]);
  return state;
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
