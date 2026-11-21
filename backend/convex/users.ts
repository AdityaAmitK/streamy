import { v } from "convex/values";
import { mutation, query } from "./_generated/server";

/** Records the signed-in user (called after each sign-in) and returns their profile. */
export const store = mutation({
  args: { email: v.optional(v.string()), name: v.optional(v.string()) },
  handler: async (ctx, { email, name }) => {
    const identity = await ctx.auth.getUserIdentity();
    if (!identity) throw new Error("Not signed in.");
    const profile = { email: identity.email ?? email, name: identity.name ?? name };
    const existing = await ctx.db
      .query("users")
      .withIndex("by_subject", (q) => q.eq("subject", identity.subject))
      .unique();
    if (existing) {
      await ctx.db.patch(existing._id, { ...profile, lastSeenAt: Date.now() });
      return { ...existing, ...profile };
    }
    const id = await ctx.db.insert("users", { subject: identity.subject, ...profile, lastSeenAt: Date.now() });
    return await ctx.db.get(id);
  },
});

export const me = query({
  args: {},
  handler: async (ctx) => {
    const identity = await ctx.auth.getUserIdentity();
    if (!identity) return null;
    return await ctx.db
      .query("users")
      .withIndex("by_subject", (q) => q.eq("subject", identity.subject))
      .unique();
  },
});
