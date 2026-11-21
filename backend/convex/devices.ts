import { v } from "convex/values";
import { mutation, query } from "./_generated/server";
import { subjectOf } from "./account";

/** Lists this device on the account, or refreshes its name, push token and last-seen time. */
export const register = mutation({
  args: {
    deviceId: v.string(),
    name: v.string(),
    model: v.string(),
    platform: v.string(),
    pushToken: v.optional(v.string()),
    pushService: v.optional(v.string()),
    pushEnvironment: v.optional(v.string()),
    pushTopic: v.optional(v.string()),
  },
  handler: async (ctx, device) => {
    const subject = await subjectOf(ctx);
    const existing = await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", device.deviceId)).unique();
    const row = { subject, ...device, lastSeen: Date.now() };
    if (existing) {
      // Keep a known push token when this launch has not received one yet.
      await ctx.db.patch(existing._id, { ...row, pushToken: device.pushToken ?? (existing.subject === subject ? existing.pushToken : undefined) });
    } else {
      await ctx.db.insert("devices", row);
    }
  },
});

/** Removes this device from the account when the person signs out on it. */
export const remove = mutation({
  args: { deviceId: v.string() },
  handler: async (ctx, { deviceId }) => {
    const subject = await subjectOf(ctx);
    const existing = await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", deviceId)).unique();
    if (existing && existing.subject === subject) await ctx.db.delete(existing._id);
    for (const request of await ctx.db.query("playRequests").withIndex("by_target", (q) => q.eq("targetDeviceId", deviceId)).collect()) {
      await ctx.db.delete(request._id);
    }
  },
});

/** Every device signed in to the account, most recently seen first. */
export const list = query({
  args: {},
  handler: async (ctx) => {
    const subject = await subjectOf(ctx);
    const devices = await ctx.db.query("devices").withIndex("by_subject", (q) => q.eq("subject", subject)).collect();
    return devices
      .sort((a, b) => b.lastSeen - a.lastSeen)
      .map(({ deviceId, name, model, platform, lastSeen }) => ({ deviceId, name, model, platform, lastSeen }));
  },
});
