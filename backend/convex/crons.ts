import { cronJobs } from "convex/server";
import { internal } from "./_generated/api";

const crons = cronJobs();
crons.hourly("prune expired relay cache", { minuteUTC: 17 }, internal.relayStore.prune, {});
export default crons;
