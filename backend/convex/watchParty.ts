import { v } from "convex/values";
import type { Doc, Id } from "./_generated/dataModel";
import { internalMutation, mutation, query, type MutationCtx, type QueryCtx } from "./_generated/server";
import { subjectOf } from "./account";

const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const MINUTE = 60_000;
const MEMBER_TIMEOUT = 2 * MINUTE;
const SIGNAL_TIMEOUT = 5 * MINUTE;
const EMPTY_PARTY_TIMEOUT = 10 * MINUTE;
const PARTY_TIMEOUT = 6 * 60 * MINUTE;

const memberArgs = {
  peerId: v.string(),
  displayName: v.string(),
  platform: v.union(v.literal("macos"), v.literal("ios"), v.literal("ipados"), v.literal("android"), v.literal("web")),
};
const partyPeerArgs = { code: v.string(), peerId: v.string() };
const mediaArgs = { service: v.optional(v.string()), posterUrl: v.optional(v.string()) };
const signalKind = v.union(v.literal("offer"), v.literal("answer"), v.literal("ice"), v.literal("bye"));

type Party = Doc<"watchParties">;
type Member = Doc<"watchPartyMembers">;
type ReadCtx = QueryCtx | MutationCtx;

function boundedText(value: string, label: string, maxLength: number) {
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > maxLength) throw new Error(`Invalid ${label}.`);
  return trimmed;
}

function validatePeerId(peerId: string) {
  if (!peerId.trim() || peerId.length > 128) throw new Error("Invalid peer ID.");
  return peerId;
}

function validateUrl(value: string, label: string) {
  const url = boundedText(value, label, 2048);
  try {
    if (/^https?:\/\//i.test(url) && new URL(url).hostname) return url;
  } catch {
    // Use the same validation error for every malformed URL.
  }
  throw new Error(`Invalid ${label}.`);
}

function validatePosition(positionSec: number) {
  if (!Number.isFinite(positionSec) || positionSec < 0) throw new Error("Invalid playback position.");
  return positionSec;
}

function validateRate(playbackRate: number) {
  if (!Number.isFinite(playbackRate) || playbackRate < 0.25 || playbackRate > 4) {
    throw new Error("Invalid playback rate.");
  }
  return playbackRate;
}

async function partyByCode(ctx: ReadCtx, value: string) {
  const code = value.trim().toUpperCase();
  if (!/^[A-HJ-NP-Z2-9]{6}$/.test(code)) return null;
  return ctx.db.query("watchParties").withIndex("by_code", (q) => q.eq("code", code)).unique();
}

function partyMembers(ctx: ReadCtx, partyId: Id<"watchParties">) {
  return ctx.db.query("watchPartyMembers").withIndex("by_party", (q) => q.eq("partyId", partyId));
}

function memberByPeer(ctx: ReadCtx, partyId: Id<"watchParties">, peerId: string) {
  return ctx.db.query("watchPartyMembers")
    .withIndex("by_party_peer", (q) => q.eq("partyId", partyId).eq("peerId", validatePeerId(peerId)))
    .unique();
}

function requireActive(party: Party | null): Party {
  if (!party || party.status !== "active") throw new Error("This watch party is no longer active.");
  return party;
}

async function requireMember(ctx: ReadCtx, code: string, peerId: string) {
  const subject = await subjectOf(ctx);
  const party = await partyByCode(ctx, code);
  if (!party) throw new Error("Watch party not found.");
  const member = await memberByPeer(ctx, party._id, peerId);
  if (!member || member.subject !== subject) throw new Error("You are not a member of this watch party.");
  return { party, member, subject };
}

async function requireHost(ctx: MutationCtx, code: string) {
  const subject = await subjectOf(ctx);
  const party = requireActive(await partyByCode(ctx, code));
  if (party.hostSubject !== subject) throw new Error("Only the host can do this.");
  const host = await partyMembers(ctx, party._id).filter((q) => q.eq(q.field("role"), "host")).first();
  if (!host || host.subject !== subject) throw new Error("The host is no longer in the watch party.");
  return { party, host };
}

async function availableCode(ctx: MutationCtx) {
  for (let attempt = 0; attempt < 32; attempt++) {
    let code = "";
    for (let i = 0; i < 6; i++) code += CODE_ALPHABET[Math.floor(Math.random() * CODE_ALPHABET.length)];
    // Convex retries concurrent mutations that read the same missing code before inserting.
    if (!(await partyByCode(ctx, code))) return code;
  }
  throw new Error("Could not generate a party code. Try again.");
}

function addMessage(
  ctx: MutationCtx,
  partyId: Id<"watchParties">,
  author: Pick<Member, "subject" | "displayName" | "platform">,
  kind: Doc<"watchPartyMessages">["kind"],
  body: string,
) {
  return ctx.db.insert("watchPartyMessages", {
    partyId,
    subject: author.subject,
    displayName: author.displayName,
    platform: author.platform,
    kind,
    body,
    createdAt: Date.now(),
  });
}

function incomingSignals(ctx: ReadCtx, partyId: Id<"watchParties">, peerId: string) {
  return ctx.db.query("watchPartySignals")
    .withIndex("by_party_to", (q) => q.eq("partyId", partyId).eq("toPeerId", peerId));
}

async function deletePeerSignals(ctx: MutationCtx, partyId: Id<"watchParties">, peerId: string) {
  for (const signal of await incomingSignals(ctx, partyId, peerId).collect()) {
    await ctx.db.delete(signal._id);
  }
  const outgoing = await ctx.db.query("watchPartySignals")
    .withIndex("by_party_from", (q) => q.eq("partyId", partyId).eq("fromPeerId", peerId)).collect();
  for (const signal of outgoing) await ctx.db.delete(signal._id);
}

async function promoteHost(ctx: MutationCtx, member: Member) {
  await ctx.db.patch(member._id, { role: "host" });
  // Preserve the timestamp that anchors playback while changing the party's host.
  await ctx.db.patch(member.partyId, { hostSubject: member.subject, hostName: member.displayName });
}

export const create = mutation({
  args: {
    ...memberArgs,
    title: v.string(),
    mediaUrl: v.string(),
    ...mediaArgs,
    positionSec: v.optional(v.number()),
    isPlaying: v.optional(v.boolean()),
    allowParticipantControl: v.optional(v.boolean()),
  },
  handler: async (ctx, args) => {
    const subject = await subjectOf(ctx);
    const peerId = validatePeerId(args.peerId);
    const displayName = boundedText(args.displayName, "display name", 100);
    const title = boundedText(args.title, "title", 300);
    const mediaUrl = validateUrl(args.mediaUrl, "media URL");
    const service = args.service === undefined ? undefined : boundedText(args.service, "service", 64);
    const posterUrl = args.posterUrl === undefined ? undefined : validateUrl(args.posterUrl, "poster URL");
    const positionSec = validatePosition(args.positionSec ?? 0);
    const code = await availableCode(ctx);
    const now = Date.now();
    const partyId = await ctx.db.insert("watchParties", {
      code,
      hostSubject: subject,
      hostName: displayName,
      title,
      mediaUrl,
      service,
      posterUrl,
      isPlaying: args.isPlaying ?? false,
      positionSec,
      playbackRate: 1,
      stateVersion: 1,
      updatedAt: now,
      updatedBy: subject,
      allowParticipantControl: args.allowParticipantControl ?? false,
      status: "active",
      createdAt: now,
    });
    const author = { subject, displayName, platform: args.platform };
    await ctx.db.insert("watchPartyMembers", {
      partyId, peerId, ...author, role: "host", voiceJoined: false, voiceMuted: false, lastSeenAt: now,
    });
    await addMessage(ctx, partyId, author, "system", `${displayName} started the watch party.`);
    return { partyId, code, peerId };
  },
});

export const join = mutation({
  args: { code: v.string(), ...memberArgs },
  handler: async (ctx, args) => {
    const subject = await subjectOf(ctx);
    const peerId = validatePeerId(args.peerId);
    const displayName = boundedText(args.displayName, "display name", 100);
    const party = requireActive(await partyByCode(ctx, args.code));
    const partyId = party._id;
    const existing = await memberByPeer(ctx, partyId, peerId);
    const author = { subject, displayName, platform: args.platform };
    const lastSeenAt = Date.now();
    if (existing) {
      if (existing.subject !== subject) throw new Error("That peer ID is already in use.");
      await ctx.db.patch(existing._id, { displayName, platform: args.platform, lastSeenAt });
      if (existing.role === "host") await ctx.db.patch(partyId, { hostName: displayName });
    } else {
      // The last member can time out before the empty party expires.
      const role = (await partyMembers(ctx, partyId).first()) ? "participant" : "host";
      await ctx.db.insert("watchPartyMembers", {
        partyId, peerId, ...author, role, voiceJoined: false, voiceMuted: false, lastSeenAt,
      });
      if (role === "host") await ctx.db.patch(partyId, { hostSubject: subject, hostName: displayName });
      await addMessage(ctx, partyId, author, "system", `${displayName} joined the watch party.`);
    }
    return { partyId, code: party.code, peerId };
  },
});

export const leave = mutation({
  args: partyPeerArgs,
  handler: async (ctx, { code, peerId }) => {
    const { party, member } = await requireMember(ctx, code, peerId);
    await deletePeerSignals(ctx, party._id, peerId);
    await ctx.db.delete(member._id);
    if (party.status === "active" && member.role === "host") {
      const nextHost = await partyMembers(ctx, party._id).first();
      if (nextHost) await promoteHost(ctx, nextHost);
      else await ctx.db.patch(party._id, { status: "ended" });
    }
    return null;
  },
});

export const end = mutation({
  args: { code: v.string() },
  handler: async (ctx, { code }) => {
    const { party, host } = await requireHost(ctx, code);
    await ctx.db.patch(party._id, { status: "ended" });
    await addMessage(ctx, party._id, host, "system", `${host.displayName} ended the watch party.`);
    return null;
  },
});

export const preview = query({
  args: { code: v.string() },
  handler: async (ctx, { code }) => {
    await subjectOf(ctx);
    const party = await partyByCode(ctx, code);
    if (!party) return null;
    const { title, service, posterUrl, hostName, status } = party;
    const memberCount = (await partyMembers(ctx, party._id).collect()).length;
    return { code: party.code, title, service, posterUrl, hostName, memberCount, status };
  },
});

export const state = query({
  args: partyPeerArgs,
  handler: async (ctx, { code, peerId }) => {
    const subject = await subjectOf(ctx);
    const party = await partyByCode(ctx, code);
    if (!party) return null;
    const member = await memberByPeer(ctx, party._id, peerId);
    if (!member || member.subject !== subject) return null;
    const { _id, _creationTime, ...data } = party;
    const members = await partyMembers(ctx, _id).collect();
    return {
      party: { id: _id, ...data },
      members: members.map(({ _id: id, _creationTime, partyId, ...data }) => ({ id, ...data })),
      serverNow: Date.now(),
    };
  },
});

export const syncPlayback = mutation({
  args: {
    ...partyPeerArgs,
    isPlaying: v.boolean(),
    positionSec: v.number(),
    playbackRate: v.optional(v.number()),
    title: v.optional(v.string()),
    mediaUrl: v.optional(v.string()),
    ...mediaArgs,
  },
  handler: async (ctx, args) => {
    const { party, member, subject } = await requireMember(ctx, args.code, args.peerId);
    requireActive(party);
    if (!party.allowParticipantControl && member.role !== "host") throw new Error("Only the host can control playback.");
    const positionSec = validatePosition(args.positionSec);
    const stateVersion = party.stateVersion + 1;
    const updatedAt = Date.now();
    const patch: Partial<Party> = {
      isPlaying: args.isPlaying, positionSec, stateVersion, updatedAt, updatedBy: subject,
    };
    if (args.playbackRate !== undefined) patch.playbackRate = validateRate(args.playbackRate);
    if (args.title !== undefined) patch.title = boundedText(args.title, "title", 300);
    if (args.mediaUrl !== undefined) patch.mediaUrl = validateUrl(args.mediaUrl, "media URL");
    if (args.service !== undefined) patch.service = boundedText(args.service, "service", 64);
    if (args.posterUrl !== undefined) patch.posterUrl = validateUrl(args.posterUrl, "poster URL");
    await ctx.db.patch(party._id, patch);
    await ctx.db.patch(member._id, {
      reportedPositionSec: positionSec, reportedPlaying: args.isPlaying, lastSeenAt: updatedAt,
    });
    return { stateVersion, updatedAt };
  },
});

export const updateSettings = mutation({
  args: { code: v.string(), allowParticipantControl: v.optional(v.boolean()), newHostSubject: v.optional(v.string()) },
  handler: async (ctx, { code, allowParticipantControl, newHostSubject }) => {
    const { party, host } = await requireHost(ctx, code);
    if (newHostSubject !== undefined) {
      const subject = boundedText(newHostSubject, "host subject", 128);
      const activeSince = Date.now() - MEMBER_TIMEOUT;
      if (host.subject !== subject || host.lastSeenAt < activeSince) {
        const target = await partyMembers(ctx, party._id)
          .filter((q) => q.and(q.eq(q.field("subject"), subject), q.gte(q.field("lastSeenAt"), activeSince))).first();
        if (!target) throw new Error("The new host must be an active member of the watch party.");
        await ctx.db.patch(host._id, { role: "participant" });
        await promoteHost(ctx, target);
      }
    }
    if (allowParticipantControl !== undefined) await ctx.db.patch(party._id, { allowParticipantControl });
    return null;
  },
});

export const heartbeat = mutation({
  args: { ...partyPeerArgs, reportedPositionSec: v.optional(v.number()), reportedPlaying: v.optional(v.boolean()) },
  handler: async (ctx, { code, peerId, reportedPositionSec, reportedPlaying }) => {
    const { member } = await requireMember(ctx, code, peerId);
    const patch: Partial<Member> = { lastSeenAt: Date.now() };
    if (reportedPositionSec !== undefined) patch.reportedPositionSec = validatePosition(reportedPositionSec);
    if (reportedPlaying !== undefined) patch.reportedPlaying = reportedPlaying;
    await ctx.db.patch(member._id, patch);
    return null;
  },
});

export const messages = query({
  args: partyPeerArgs,
  handler: async (ctx, { code, peerId }) => {
    const { party } = await requireMember(ctx, code, peerId);
    const recent = await ctx.db.query("watchPartyMessages")
      .withIndex("by_party_created", (q) => q.eq("partyId", party._id)).order("desc").take(100);
    return recent.reverse().map(({ _id: id, _creationTime, partyId, ...message }) => ({ id, ...message }));
  },
});

export const sendMessage = mutation({
  args: { ...partyPeerArgs, body: v.string(), kind: v.optional(v.union(v.literal("chat"), v.literal("reaction"))) },
  handler: async (ctx, { code, peerId, body, kind }) => {
    const { party, member } = await requireMember(ctx, code, peerId);
    requireActive(party);
    await addMessage(ctx, party._id, member, kind ?? "chat", boundedText(body, "message", 500));
    return null;
  },
});

export const setVoiceState = mutation({
  args: { ...partyPeerArgs, voiceJoined: v.boolean(), voiceMuted: v.boolean() },
  handler: async (ctx, { code, peerId, voiceJoined, voiceMuted }) => {
    const { party, member } = await requireMember(ctx, code, peerId);
    requireActive(party);
    await ctx.db.patch(member._id, { voiceJoined, voiceMuted, lastSeenAt: Date.now() });
    if (!voiceJoined) await deletePeerSignals(ctx, party._id, peerId);
    return null;
  },
});

export const sendSignal = mutation({
  args: { code: v.string(), fromPeerId: v.string(), toPeerId: v.string(), kind: signalKind, payload: v.string() },
  handler: async (ctx, { code, fromPeerId, toPeerId, kind, payload }) => {
    const { party } = await requireMember(ctx, code, fromPeerId);
    requireActive(party);
    if (payload.length > 32_768) throw new Error("Signal payload is too long.");
    if (!(await memberByPeer(ctx, party._id, toPeerId))) throw new Error("The signal recipient is no longer in the watch party.");
    await ctx.db.insert("watchPartySignals", { partyId: party._id, fromPeerId, toPeerId, kind, payload, createdAt: Date.now() });
    return null;
  },
});

export const signals = query({
  args: partyPeerArgs,
  handler: async (ctx, { code, peerId }) => {
    const { party } = await requireMember(ctx, code, peerId);
    const pending = await incomingSignals(ctx, party._id, peerId).take(100);
    return pending.map(({ _id: id, _creationTime, partyId, ...signal }) => ({ id, ...signal }));
  },
});

export const ackSignals = mutation({
  args: { ...partyPeerArgs, signalIds: v.array(v.id("watchPartySignals")) },
  handler: async (ctx, { code, peerId, signalIds }) => {
    const { party } = await requireMember(ctx, code, peerId);
    for (const id of new Set(signalIds)) {
      const signal = await ctx.db.get(id);
      if (signal?.partyId === party._id && signal.toPeerId === peerId) await ctx.db.delete(id);
    }
    return null;
  },
});

export const prune = internalMutation({
  args: {},
  handler: async (ctx) => {
    const now = Date.now();
    const expiredSignals = await ctx.db.query("watchPartySignals")
      .withIndex("by_created", (q) => q.lt("createdAt", now - SIGNAL_TIMEOUT)).take(100);
    for (const signal of expiredSignals) await ctx.db.delete(signal._id);

    const expiredMembers = await ctx.db.query("watchPartyMembers")
      .withIndex("by_last_seen", (q) => q.lt("lastSeenAt", now - MEMBER_TIMEOUT)).take(100);
    const removedHosts = new Set<Id<"watchParties">>();
    for (const member of expiredMembers) {
      await deletePeerSignals(ctx, member.partyId, member.peerId);
      await ctx.db.delete(member._id);
      if (member.role === "host") removedHosts.add(member.partyId);
    }
    for (const partyId of removedHosts) {
      const party = await ctx.db.get(partyId);
      if (party?.status !== "active") continue;
      const nextHost = await partyMembers(ctx, partyId).first();
      if (nextHost) await promoteHost(ctx, nextHost);
    }

    const idleParties = ctx.db.query("watchParties")
      .withIndex("by_status_updated", (q) => q.eq("status", "active").lt("updatedAt", now - EMPTY_PARTY_TIMEOUT));
    for await (const party of idleParties) {
      if (party.updatedAt < now - PARTY_TIMEOUT || !(await partyMembers(ctx, party._id).first())) {
        await ctx.db.patch(party._id, { status: "ended" });
      }
    }
  },
});
