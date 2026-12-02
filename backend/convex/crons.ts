import { cronJobs } from "convex/server";
import { internal } from "./_generated/api";

const crons = cronJobs();
crons.hourly("prune expired relay cache", { minuteUTC: 17 }, internal.relayStore.prune, {});
crons.interval("drop unopened play requests", { minutes: 10 }, internal.play.prune, {});
crons.interval("prune watch parties", { minutes: 2 }, internal.watchParty.prune, {});
export default crons;
