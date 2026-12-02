import { Store } from "./store";

export interface Toast {
  id: number;
  text: string;
  tone: "info" | "success" | "error";
  action?: { label: string; run: () => void };
}

export const toasts = new Store<Toast[]>([]);
let next = 1;

export function toast(text: string, tone: Toast["tone"] = "info", action?: Toast["action"], ms = 4200) {
  const id = next++;
  toasts.set((list) => [...list.slice(-2), { id, text, tone, action }]);
  setTimeout(() => dismissToast(id), ms);
}

export function dismissToast(id: number) {
  toasts.set((list) => list.filter((t) => t.id !== id));
}
