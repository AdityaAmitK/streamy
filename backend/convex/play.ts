import { v } from "convex/values";
import { internal } from "./_generated/api";
import { internalMutation, internalQuery, mutation, query } from "./_generated/server";
import { subjectOf } from "./account";

/** A request older than this is dropped instead of opened, so a device that was off never plays something stale. */
export const LIFETIME = 10 * 60 * 1000;

/** Sends a title to another of the person's devices: open apps see it at once, closed ones get a push. */
export const send = mutation({
  args: { targetDeviceId: v.string(), fromDeviceId: v.optional(v.string()), title: v.string(), url: v.string() },
  handler: async (ctx, request) => {
    const subject = await subjectOf(ctx);
    const target = await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", request.targetDeviceId)).unique();
    if (!target || target.subject !== subject) throw new Error("That device is no longer signed in.");
    const id = await ctx.db.insert("playRequests", { subject, ...request, createdAt: Date.now() });
    await ctx.scheduler.runAfter(0, internal.push.play, { requestId: id });
    // Void for the apps, which call this without reading a reply (any value fails to decode there).
    return null;
  },
});

/** Requests waiting for this device. Apps subscribe to this while open. */
export const pending = query({
  args: { deviceId: v.string() },
  handler: async (ctx, { deviceId }) => {
    const subject = await subjectOf(ctx);
    const fresh = Date.now() - LIFETIME;
    const requests = await ctx.db.query("playRequests").withIndex("by_target", (q) => q.eq("targetDeviceId", deviceId).gt("createdAt", fresh)).collect();
    return requests.filter((r) => r.subject === subject).map(({ _id, title, url, createdAt }) => ({ id: _id, title, url, createdAt }));
  },
});

/** Marks a request handled once the device has opened it (or decided not to). */
export const done = mutation({
  args: { id: v.id("playRequests") },
  handler: async (ctx, { id }) => {
    const subject = await subjectOf(ctx);
    const request = await ctx.db.get(id);
    if (request && request.subject === subject) await ctx.db.delete(id);
  },
});

export const forPush = internalQuery({
  args: { requestId: v.id("playRequests") },
  handler: async (ctx, { requestId }) => {
    const request = await ctx.db.get(requestId);
    if (!request) return null;
    const target = await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", request.targetDeviceId)).unique();
    const from = request.fromDeviceId
      ? await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", request.fromDeviceId!)).unique()
      : null;
    return target ? { request, target, fromName: from?.name } : null;
  },
});

/** Forgets a push token the push service says is no longer valid. */
export const dropPushToken = internalMutation({
  args: { deviceId: v.string() },
  handler: async (ctx, { deviceId }) => {
    const device = await ctx.db.query("devices").withIndex("by_device", (q) => q.eq("deviceId", deviceId)).unique();
    if (device) await ctx.db.patch(device._id, { pushToken: undefined });
  },
});

/** Deletes requests nobody opened in time. */
export const prune = internalMutation({
  args: {},
  handler: async (ctx) => {
    const stale = await ctx.db.query("playRequests").withIndex("by_created", (q) => q.lt("createdAt", Date.now() - LIFETIME)).take(500);
    for (const request of stale) await ctx.db.delete(request._id);
  },
});
