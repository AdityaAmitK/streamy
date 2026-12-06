import { useMemo } from "react";
import { SERVICES, serviceById, type ServiceId, type StreamingService } from "./services";
import { Store, useStore } from "./store";
import { readJSON, readString, writeJSON, writeString } from "./storage";

export type Theme = "dark" | "light";

/** An explicit choice wins; otherwise follow the system appearance, like the Mac app. */
function initialTheme(): Theme {
  const stored = readString("streamy.theme");
  if (stored === "light" || stored === "dark") return stored;
  try {
    return matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark";
  } catch {
    return "dark";
  }
}

export const theme = new Store<Theme>(initialTheme());
theme.subscribe(() => {
  writeString("streamy.theme", theme.get());
  document.documentElement.dataset.theme = theme.get();
  document.querySelector('meta[name="theme-color"]')?.setAttribute("content", theme.get() === "light" ? "#ffffff" : "#1e1e1e");
});

export const country = new Store<string>(readString("streamy.country") ?? "IN");
country.subscribe(() => writeString("streamy.country", country.get()));

export const displayName = new Store<string>(readString("streamy.displayName") ?? "");
displayName.subscribe(() => writeString("streamy.displayName", displayName.get()));

export const recentSearches = new Store<string[]>(readJSON<string[]>("streamy.recentSearches", []));
recentSearches.subscribe(() => writeJSON("streamy.recentSearches", recentSearches.get()));

export function rememberSearch(query: string) {
  const text = query.trim();
  if (text.length < 2) return;
  recentSearches.set((prev) => [text, ...prev.filter((q) => q.toLowerCase() !== text.toLowerCase())].slice(0, 6));
}

export const COUNTRIES = ["IN", "US", "GB", "CA", "AU", "AE", "SG", "DE", "FR", "ES", "IT", "NL", "JP", "KR", "BR", "MX", "ZA", "NZ", "IE", "SE"];

const regionNames = (() => {
  try {
    return new Intl.DisplayNames(["en"], { type: "region" });
  } catch {
    return null;
  }
})();

export const countryName = (code: string) => regionNames?.of(code) ?? code;

// MARK: Services and first-run setup (mirrors Onboarding.swift; synced as the account's "Settings" row)

/** Known service ids from a stored list (array or Mac-style comma-joined string), deduped, unknown ones dropped. */
export function parseServiceIds(value: readonly string[] | string | null | undefined): ServiceId[] {
  if (value == null) return [];
  const list = typeof value === "string" ? value.split(",") : value;
  return [...new Set(list.map((id) => id.trim()).filter((id): id is ServiceId => !!serviceById(id)))];
}

function storedServices(key: string): ServiceId[] | null {
  const raw = readJSON<string[] | null>(key, null);
  return Array.isArray(raw) ? parseServiceIds(raw) : null;
}

/** Services shown in the sidebar, in order. `null` means never chosen, which shows every service. */
export const visibleServices = new Store<ServiceId[] | null>(storedServices("streamy.visibleServices"));
visibleServices.subscribe(() => writeJSON("streamy.visibleServices", visibleServices.get()));

/** The sidebar order of every service. `null` means the default order. */
export const serviceOrder = new Store<ServiceId[] | null>(storedServices("streamy.serviceOrder"));
serviceOrder.subscribe(() => writeJSON("streamy.serviceOrder", serviceOrder.get()));

export const onboardingCompleted = new Store<boolean>(readJSON<boolean>("streamy.onboardingCompleted", false));
onboardingCompleted.subscribe(() => writeJSON("streamy.onboardingCompleted", onboardingCompleted.get()));

/** Whether the user wants live Cricket & Football scores shown on Home (synced as `homeShowsLiveSports`). */
export const liveSportsEnabled = new Store<boolean>(readJSON<boolean>("streamy.liveSportsEnabled", false));
liveSportsEnabled.subscribe(() => writeJSON("streamy.liveSportsEnabled", liveSportsEnabled.get()));

/** Selected favorite Football & Cricket team IDs (synced as `favoriteSportsTeams`, comma-joined). */
export const favoriteTeams = new Store<string[]>(readJSON<string[]>("streamy.favoriteTeams", []));
favoriteTeams.subscribe(() => writeJSON("streamy.favoriteTeams", favoriteTeams.get()));

/** Accounts that finished setup on any device; synced, so finishing once skips setup everywhere. */
export const onboardedAccounts = new Store<string[]>(readJSON<string[]>("streamy.onboardedAccounts", []));
onboardedAccounts.subscribe(() => writeJSON("streamy.onboardedAccounts", onboardedAccounts.get()));

/** The person chose "Sign up later" on the welcome screen, so setup runs without an account. */
export const signInDeferred = new Store<boolean>(readJSON<boolean>("streamy.signInDeferred", false));
signInDeferred.subscribe(() => writeJSON("streamy.signInDeferred", signInDeferred.get()));

/** "Retake Onboarding…" from Settings: shows setup again even where it would count as done. */
export const onboardingRequested = new Store<boolean>(readJSON<boolean>("streamy.onboardingRequested", false));
onboardingRequested.subscribe(() => writeJSON("streamy.onboardingRequested", onboardingRequested.get()));

/** Every service in the person's order; services missing from a stored order keep their default place at the end. */
export function orderedServices(order: readonly ServiceId[] | null = serviceOrder.get()): StreamingService[] {
  const ids = [...(order ?? []), ...SERVICES.map((s) => s.id)];
  return [...new Set(ids)].map((id) => serviceById(id)).filter((s): s is StreamingService => !!s);
}

/** The services to show, in order, falling back to all of them when none are chosen. */
export function shownServices(visible: readonly ServiceId[] | null, order: readonly ServiceId[] | null): StreamingService[] {
  const all = orderedServices(order);
  const chosen = visible?.length ? all.filter((s) => visible.includes(s.id)) : [];
  return chosen.length ? chosen : all;
}

export function useShownServices(): StreamingService[] {
  const visible = useStore(visibleServices);
  const order = useStore(serviceOrder);
  return useMemo(() => shownServices(visible, order), [visible, order]);
}

/** The browser's region when its language names a real country, so availability matches where the person is. */
export function suggestedCountry(): string {
  const languages = typeof navigator === "undefined" ? [] : [...(navigator.languages ?? []), navigator.language];
  for (const tag of languages) {
    try {
      const region = new Intl.Locale(tag).region;
      if (region && /^[A-Z]{2}$/.test(region)) return region;
    } catch {
      /* not a valid language tag */
    }
  }
  return "IN";
}

/** The regional-indicator pair for a two-letter code, which renders as that country's flag. */
export function countryFlag(code: string): string {
  if (!/^[a-z]{2}$/i.test(code)) return "";
  return String.fromCodePoint(...[...code.toUpperCase()].map((c) => 127_397 + c.charCodeAt(0)));
}

/** True once a country was chosen here (or arrived from another device), rather than the built-in default. */
export const countryChosen = () => readString("streamy.country") != null;

/**
 * With an account, setup is done once that account finished it on any device. Without one, any chosen services
 * or region count as set up, as in the Mac app.
 */
export function isOnboardingComplete(accountId: string | null | undefined): boolean {
  if (onboardingRequested.get()) return false;
  if (accountId) return onboardedAccounts.get().includes(accountId);
  return onboardingCompleted.get() || visibleServices.get() != null || serviceOrder.get() != null || countryChosen();
}

/** Saves the choices; chosen services move to the front of the order, keeping their relative order. */
export function finishOnboarding({
  services,
  country: code,
  watchesLiveSports = false,
  teams = [],
  accountId,
}: {
  services: readonly ServiceId[];
  country: string;
  watchesLiveSports?: boolean;
  teams?: readonly string[];
  accountId?: string | null;
}) {
  const chosen = parseServiceIds(services);
  if (!chosen.length) return;
  const rest = orderedServices().map((s) => s.id).filter((id) => !chosen.includes(id));
  serviceOrder.set([...chosen, ...rest]);
  visibleServices.set(chosen);
  country.set(code);
  writeString("streamy.country", code);
  liveSportsEnabled.set(watchesLiveSports);
  favoriteTeams.set(watchesLiveSports ? [...new Set(teams.filter(Boolean))] : []);
  if (accountId && !onboardedAccounts.get().includes(accountId)) onboardedAccounts.set((prev) => [...prev, accountId]);
  onboardingCompleted.set(true);
  signInDeferred.set(false);
  onboardingRequested.set(false);
}

/** Re-opens setup for the current account (or this browser when signed out). */
export function resetOnboarding(accountId: string | null | undefined) {
  if (accountId) onboardedAccounts.set((prev) => prev.filter((id) => id !== accountId));
  onboardingCompleted.set(false);
  onboardingRequested.set(true);
}
