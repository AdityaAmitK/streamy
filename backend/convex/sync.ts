import { v } from "convex/values";
import { mutation, query } from "./_generated/server";
import { subjectOf } from "./account";

const item = v.object({
  type: v.string(),
  itemId: v.string(),
  data: v.string(),
  deleted: v.boolean(),
  modified: v.number(),
});

/** Saves edits from a device. An edit older than the stored one is ignored, so the newest edit wins everywhere. */
export const push = mutation({
  args: { items: v.array(item) },
  handler: async (ctx, { items }) => {
    const subject = await subjectOf(ctx);
    const user = await ctx.db.query("users").withIndex("by_subject", (q) => q.eq("subject", subject)).unique();
    let seq = user?.syncSeq ?? 0;
    for (const edit of items) {
      const existing = await ctx.db
        .query("syncItems")
        .withIndex("by_subject_item", (q) => q.eq("subject", subject).eq("type", edit.type).eq("itemId", edit.itemId))
        .unique();
      if (existing && existing.modified > edit.modified) continue;
      if (existing && existing.modified === edit.modified && existing.data === edit.data && existing.deleted === edit.deleted) continue;
      seq += 1;
      const row = { ...edit, data: edit.deleted ? "" : edit.data, seq };
      if (existing) await ctx.db.patch(existing._id, row);
      else await ctx.db.insert("syncItems", { subject, ...row });
    }
    if (user) await ctx.db.patch(user._id, { syncSeq: seq });
    else await ctx.db.insert("users", { subject, lastSeenAt: Date.now(), syncSeq: seq });
    // Returns nothing: the apps call this as a void mutation and fail to decode any other reply, which left every
    // device resending the same queue forever.
    return null;
  },
});

/** Items changed after `since`, oldest first, a page at a time. Devices subscribe to this with their last `seq`. */
export const changes = query({
  args: { since: v.number() },
  handler: async (ctx, { since }) => {
    const subject = await subjectOf(ctx);
    const page = await ctx.db
      .query("syncItems")
      .withIndex("by_subject_seq", (q) => q.eq("subject", subject).gt("seq", since))
      .take(200);
    return page.map(({ type, itemId, data, deleted, modified, seq }) => ({ type, itemId, data, deleted, modified, seq }));
  },
});
