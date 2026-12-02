import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

export default defineSchema({
  // One row per Streamy account. `subject` is the WorkOS user ID from the access token.
  users: defineTable({
    subject: v.string(),
    email: v.optional(v.string()),
    name: v.optional(v.string()),
    lastSeenAt: v.number(),
    /** Last sequence number handed to one of this person's `syncItems`; each write takes the next one. */
    syncSeq: v.optional(v.number()),
  }).index("by_subject", ["subject"]),

  // Everything a person keeps across devices (watchlist, history, followed series, settings), one row per item.
  // `data` is the app's own JSON for the item. `seq` only grows, so a device asks for everything after the last
  // `seq` it applied. Deletions stay as tombstones so other devices learn about them.
  syncItems: defineTable({
    subject: v.string(),
    type: v.string(),
    itemId: v.string(),
    data: v.string(),
    deleted: v.boolean(),
    /** When the item was last edited on a device, in ms; the newest edit wins. */
    modified: v.number(),
    seq: v.number(),
  })
    .index("by_subject_item", ["subject", "type", "itemId"])
    .index("by_subject_seq", ["subject", "seq"]),

  // Every device signed in to an account, so any of them can send a title to another ("Play on").
  devices: defineTable({
    subject: v.string(),
    deviceId: v.string(),
    name: v.string(),
    model: v.string(),
    /** "macos", "ios", "ipados", "android" or "web": decides how a request is pushed and opened. */
    platform: v.string(),
    /** APNs device token (Apple) or FCM registration token (Android, web). */
    pushToken: v.optional(v.string()),
    /** "apns" or "fcm". */
    pushService: v.optional(v.string()),
    /** APNs only: "production" or "development", and the app's bundle ID. */
    pushEnvironment: v.optional(v.string()),
    pushTopic: v.optional(v.string()),
    lastSeen: v.number(),
  })
    .index("by_subject", ["subject"])
    .index("by_device", ["deviceId"]),

  // A title sent to one of the person's devices. Open apps watch for theirs; closed ones get a push.
  playRequests: defineTable({
    subject: v.string(),
    targetDeviceId: v.string(),
    fromDeviceId: v.optional(v.string()),
    title: v.string(),
    url: v.string(),
    createdAt: v.number(),
  })
    .index("by_target", ["targetDeviceId", "createdAt"])
    .index("by_created", ["createdAt"]),

  // Movie of the Night responses, shared by every user: each lookup is paid, so one fetch serves everyone until it
  // expires. TMDB is free and passes straight through.
  relayCache: defineTable({
    key: v.string(),
    status: v.number(),
    body: v.string(),
    expiresAt: v.number(),
  })
    .index("by_key", ["key"])
    .index("by_expiry", ["expiresAt"]),

  // Paid upstream requests per service and UTC calendar month, checked before each request is sent.
  relayUsage: defineTable({
    service: v.string(),
    month: v.string(),
    count: v.number(),
  }).index("by_service_month", ["service", "month"]),

  watchParties: defineTable({
    code: v.string(),
    hostSubject: v.string(),
    hostName: v.string(),
    hostPeerId: v.string(),
    title: v.string(),
    mediaUrl: v.string(),
    service: v.optional(v.string()),
    posterUrl: v.optional(v.string()),
    isPlaying: v.boolean(),
    positionSec: v.number(),
    playbackRate: v.number(),
    stateVersion: v.number(),
    updatedAt: v.number(),
    updatedBy: v.string(),
    updatedByPeerId: v.string(),
    allowParticipantControl: v.boolean(),
    status: v.union(v.literal("active"), v.literal("ended")),
    createdAt: v.number(),
    endedAt: v.optional(v.number()),
  })
    .index("by_code", ["code"])
    .index("by_status_created", ["status", "createdAt"])
    .index("by_status_ended", ["status", "endedAt", "updatedAt"]),

  watchPartyMembers: defineTable({
    partyId: v.id("watchParties"),
    peerId: v.string(),
    subject: v.string(),
    displayName: v.string(),
    platform: v.string(),
    role: v.union(v.literal("host"), v.literal("participant")),
    voiceJoined: v.boolean(),
    voiceMuted: v.boolean(),
    reportedPositionSec: v.optional(v.number()),
    reportedPlaying: v.optional(v.boolean()),
    lastSeenAt: v.number(),
  })
    .index("by_party", ["partyId"])
    .index("by_party_peer", ["partyId", "peerId"])
    .index("by_last_seen", ["lastSeenAt"]),

  watchPartyMessages: defineTable({
    partyId: v.id("watchParties"),
    subject: v.string(),
    displayName: v.string(),
    platform: v.string(),
    kind: v.union(v.literal("chat"), v.literal("system"), v.literal("reaction")),
    body: v.string(),
    createdAt: v.number(),
  }).index("by_party_created", ["partyId", "createdAt"]),

  watchPartySignals: defineTable({
    partyId: v.id("watchParties"),
    fromPeerId: v.string(),
    toPeerId: v.string(),
    kind: v.union(v.literal("offer"), v.literal("answer"), v.literal("ice"), v.literal("bye")),
    payload: v.string(),
    createdAt: v.number(),
  })
    .index("by_party_to", ["partyId", "toPeerId", "createdAt"])
    .index("by_party_from", ["partyId", "fromPeerId"])
    .index("by_created", ["createdAt"]),
});
