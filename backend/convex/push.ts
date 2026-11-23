"use node";
import { connect } from "node:http2";
import { createSign } from "node:crypto";
import { v } from "convex/values";
import { internal } from "./_generated/api";
import { internalAction } from "./_generated/server";

// Wakes a closed app when a title is sent to it. Apple devices go through APNs (token auth: APNS_KEY is the .p8
// contents, with APNS_KEY_ID and APNS_TEAM_ID). Android and web devices will go through Firebase Cloud Messaging
// once those apps exist (pushService "fcm"). Without credentials nothing is pushed; open apps still get the request.

let cachedJWT: { token: string; issuedAt: number } | null = null;

function apnsJWT(): string | null {
  const key = process.env.APNS_KEY, keyId = process.env.APNS_KEY_ID, teamId = process.env.APNS_TEAM_ID;
  if (!key || !keyId || !teamId) return null;
  const now = Math.floor(Date.now() / 1000);
  // Apple accepts a provider token for an hour and rejects ones refreshed more than every 20 minutes.
  if (cachedJWT && now - cachedJWT.issuedAt < 40 * 60) return cachedJWT.token;
  const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const unsigned = `${encode({ alg: "ES256", kid: keyId })}.${encode({ iss: teamId, iat: now })}`;
  // Dashboards often flatten the .p8 file's line breaks into spaces or "\n", so the key is rebuilt from its base64 body.
  const body = key.replace(/-----[A-Z ]+-----|\\n|\s/g, "").match(/.{1,64}/g)?.join("\n");
  const pem = `-----BEGIN PRIVATE KEY-----\n${body}\n-----END PRIVATE KEY-----\n`;
  const signature = createSign("SHA256").update(unsigned).sign({ key: pem, dsaEncoding: "ieee-p1363" });
  cachedJWT = { token: `${unsigned}.${signature.toString("base64url")}`, issuedAt: now };
  return cachedJWT.token;
}

function sendAPNs(host: string, token: string, topic: string, jwt: string, payload: object): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const session = connect(`https://${host}`);
    session.on("error", reject);
    const stream = session.request({
      ":method": "POST",
      ":path": `/3/device/${token}`,
      authorization: `bearer ${jwt}`,
      "apns-topic": topic,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "apns-expiration": `${Math.floor(Date.now() / 1000) + 600}`,
      "content-type": "application/json",
    });
    let status = 0, body = "";
    stream.on("response", (headers) => { status = Number(headers[":status"]); });
    stream.on("data", (chunk) => { body += chunk; });
    stream.on("end", () => { session.close(); resolve({ status, body }); });
    stream.on("error", (error) => { session.close(); reject(error); });
    stream.end(JSON.stringify(payload));
  });
}

export const play = internalAction({
  args: { requestId: v.id("playRequests") },
  handler: async (ctx, { requestId }) => {
    const found = await ctx.runQuery(internal.play.forPush, { requestId });
    if (!found) return;
    const { request, target, fromName } = found;
    if (!target.pushToken) return;
    if (target.pushService === "apns" && target.pushTopic) {
      const jwt = apnsJWT();
      if (!jwt) return console.log("APNs is not configured; skipping push.");
      const host = target.pushEnvironment === "development" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
      const payload = {
        aps: { alert: { title: fromName ? `From ${fromName}` : "Play on this device", body: request.title }, sound: "default" },
        playRequestId: requestId,
        url: request.url,
      };
      const reply = await sendAPNs(host, target.pushToken, target.pushTopic, jwt, payload);
      if (reply.status === 410 || (reply.status === 400 && reply.body.includes("BadDeviceToken"))) {
        await ctx.runMutation(internal.play.dropPushToken, { deviceId: target.deviceId });
      } else if (reply.status !== 200) {
        console.error(`APNs ${reply.status}: ${reply.body}`);
      }
    }
    // pushService "fcm": Android and web, sent with the FCM HTTP v1 API once those apps exist.
  },
});
