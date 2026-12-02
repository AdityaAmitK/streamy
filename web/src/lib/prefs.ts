import { Store } from "./store";
import { readJSON, readString, writeJSON, writeString } from "./storage";

export type Theme = "dark" | "light";

export const theme = new Store<Theme>(readString("streamy.theme") === "light" ? "light" : "dark");
theme.subscribe(() => {
  writeString("streamy.theme", theme.get());
  document.documentElement.dataset.theme = theme.get();
  document.querySelector('meta[name="theme-color"]')?.setAttribute("content", theme.get() === "light" ? "#f3f2ef" : "#08090d");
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
