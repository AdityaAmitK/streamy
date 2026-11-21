import { v } from "convex/values";
import { internalMutation, internalQuery } from "./_generated/server";

export const cached = internalQuery({
  args: { key: v.string() },
  handler: async (ctx, { key }) => {
    const entry = await ctx.db
      .query("relayCache")
      .withIndex("by_key", (q) => q.eq("key", key))
      .unique();
    if (!entry || entry.expiresAt <= Date.now()) return null;
    return { status: entry.status, body: entry.body };
  },
});

export const store = internalMutation({
  args: { key: v.string(), status: v.number(), body: v.string(), ttlMs: v.number() },
  handler: async (ctx, { key, status, body, ttlMs }) => {
    const expiresAt = Date.now() + ttlMs;
    const existing = await ctx.db
      .query("relayCache")
      .withIndex("by_key", (q) => q.eq("key", key))
      .unique();
    if (existing) await ctx.db.patch(existing._id, { status, body, expiresAt });
    else await ctx.db.insert("relayCache", { key, status, body, expiresAt });
  },
});

/** Counts one request against the monthly cap. Returns false, without counting, once the cap is reached. */
export const reserve = internalMutation({
  args: { service: v.string(), cap: v.number() },
  handler: async (ctx, { service, cap }) => {
    const month = new Date().toISOString().slice(0, 7);
    const usage = await ctx.db
      .query("relayUsage")
      .withIndex("by_service_month", (q) => q.eq("service", service).eq("month", month))
      .unique();
    const count = usage?.count ?? 0;
    if (count >= cap) return false;
    if (usage) await ctx.db.patch(usage._id, { count: count + 1 });
    else await ctx.db.insert("relayUsage", { service, month, count: 1 });
    return true;
  },
});

/** Removes expired cache entries in small batches. */
export const prune = internalMutation({
  args: {},
  handler: async (ctx) => {
    const expired = await ctx.db
      .query("relayCache")
      .withIndex("by_expiry", (q) => q.lt("expiresAt", Date.now()))
      .take(500);
    for (const entry of expired) await ctx.db.delete(entry._id);
  },
});

