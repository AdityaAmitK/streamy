import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

export default defineSchema({
  // One row per Streamy account. `subject` is the WorkOS user ID from the access token.
  users: defineTable({
    subject: v.string(),
    email: v.optional(v.string()),
    name: v.optional(v.string()),
    lastSeenAt: v.number(),
  }).index("by_subject", ["subject"]),

  // Upstream responses shared by every user. Catalog lists barely differ between people in one region, so one
  // fetch serves everyone until it expires.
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
});
