import type { QueryCtx, MutationCtx } from "./_generated/server";

/** The signed-in person's WorkOS user ID. Every account function is scoped to it. */
export async function subjectOf(ctx: QueryCtx | MutationCtx): Promise<string> {
  const identity = await ctx.auth.getUserIdentity();
  if (!identity) throw new Error("Not signed in.");
  return identity.subject;
}
