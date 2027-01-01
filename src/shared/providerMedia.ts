/** v0.5 offline media contract. No HTTP calls, no implicit capability detection, no credentials. */
export type MediaOperation = "image.generate" | "image.edit" | "video.generate" | "video.first_frame";
export type MediaState = "draft" | "submitting" | "queued" | "running" | "succeeded" | "failed" | "uncertain" | "polling_stopped";
export interface MediaCapabilities {
  enabled: readonly MediaOperation[];
  asyncImageTasks: boolean;
  videoContent: boolean;
  idempotencyKey: boolean;
}
export interface MediaJob {
  id: string;
  providerId: string;
  operation: MediaOperation;
  state: MediaState;
  createdAtMs: number;
  remoteId?: string;
  /** Wire adapter binds a submitted job to this origin; no credentials or query strings. */
  providerOrigin?: string;
  /** Sanitized model identifier recorded at native submission; older jobs omit it. */
  model?: string;
  /** Same-origin result path persisted for later download. */
  resultPath?: string;
  pollPath?: string;
  contentPath?: string;
  resumedState?: "queued" | "running";
  /** Native scheduler metadata; older records omit these fields. */
  autoPoll?: boolean;
  pollNotBeforeMs?: number;
  pollFailures?: number;
  pollError?: "transport" | "rate_limit" | "http" | "retry_after_unrecognized";
}
export interface MediaCommand {
  kind: "create" | "poll" | "content";
  method: "POST" | "GET";
  path: string;
  encoding?: "json" | "multipart";
  idempotencyKey?: string;
}
const safeId = (s: string): boolean => /^[A-Za-z0-9_-]{1,128}$/.test(s);
function assertId(s: string): void { if (!safeId(s)) throw new Error("unsafe or missing media job identity"); }

export function makeMediaJob(id: string, providerId: string, operation: MediaOperation, nowMs: number): MediaJob {
  assertId(id); assertId(providerId);
  if (!["image.generate","image.edit","video.generate","video.first_frame"].includes(operation) ||
      !Number.isSafeInteger(nowMs) || nowMs < 0) throw new Error("invalid media job");
  return { id, providerId, operation, state: "draft", createdAtMs: nowMs };
}
function createRoute(op: MediaOperation, asyncImage: boolean): { path: string; encoding: "json" | "multipart" } {
  if (op === "image.generate") return {path: asyncImage ? "/v1/images/tasks" : "/v1/images/generations", encoding:"json"};
  if (op === "image.edit") return {path: "/v1/images/edits", encoding:"multipart"};
  return {path:"/v1/videos", encoding:"json"};
}

/** Eligibility comes from explicit config. Persist the returned job before sending exactly one POST. */
export function beginMediaCreate(job: MediaJob, caps: MediaCapabilities): { job: MediaJob; command: MediaCommand } {
  if (job.state !== "draft") throw new Error("creation already started; never automatically replay");
  if (!caps.enabled.includes(job.operation)) throw new Error("provider capability not authorized");
  const route = createRoute(job.operation, caps.asyncImageTasks);
  return {
    job: {...job, state:"submitting"},
    command: {kind:"create", method:"POST", ...route, idempotencyKey: caps.idempotencyKey ? job.id : undefined},
  };
}
/** A response loss after submit is ambiguous, not permission to create again. */
export function markSubmissionUncertain(job: MediaJob): MediaJob {
  if (job.state !== "submitting") throw new Error("not submitting");
  return {...job, state:"uncertain"};
}

/** Use only the remote task ID, never an arbitrary response-provided polling URL. */
export function acceptRemoteTask(job: MediaJob, remoteId: string, caps: MediaCapabilities): MediaJob {
  if (job.state !== "submitting" && job.state !== "uncertain") throw new Error("unexpected creation result");
  assertId(remoteId);
  if (job.remoteId && job.remoteId !== remoteId) throw new Error("remote job identity cannot change");
  const isVideo = job.operation === "video.generate" || job.operation === "video.first_frame";
  if (!isVideo && !caps.asyncImageTasks) throw new Error("provider asynchronous image tasks not enabled");
  const pollPath = isVideo ? "/v1/videos/" + remoteId : "/v1/images/tasks/" + remoteId;
  return {...job, remoteId, pollPath, contentPath: isVideo && caps.videoContent ? pollPath+"/content" : undefined, state:"queued"};
}
export function acceptSyncImage(job: MediaJob): MediaJob {
  if (job.state !== "submitting" || !job.operation.startsWith("image.")) throw new Error("unexpected sync image result");
  // Native adapter must validate response MIME/content before calling this.
  return {...job, state:"succeeded"};
}
export function pollMedia(job: MediaJob): MediaCommand {
  if ((job.state !== "queued" && job.state !== "running") || !job.remoteId || !job.pollPath) throw new Error("cannot poll in current state");
  assertId(job.remoteId);
  const expected = job.operation.startsWith("video.") ? "/v1/videos/" + job.remoteId : "/v1/images/tasks/" + job.remoteId;
  if (job.pollPath !== expected) throw new Error("untrusted poll path");
  return {kind:"poll", method:"GET", path:expected};
}
/** A missing/unknown status never becomes success. No generation POST is issued by polling. */
export function applyRemoteStatus(job: MediaJob, status: unknown): MediaJob {
  if (job.state !== "queued" && job.state !== "running") throw new Error("cannot apply status in current state");
  if (status === "queued" || status === "pending") return job;
  if (status === "running" || status === "in_progress" || status === "processing") return {...job, state:"running"};
  if (status === "succeeded" || status === "completed") return {...job, state:"succeeded"};
  if (status === "failed" || status === "cancelled") return {...job, state:"failed"};
  // Keep the remote ID and stop automatic interpretation; manual reconciliation required.
  return {...job, state:"uncertain"};
}
/** Stop local polling only. It does not assert remote cancellation. */
export function stopMediaPolling(job: MediaJob): MediaJob {
  if (job.state !== "queued" && job.state !== "running") throw new Error("cannot stop polling");
  return {...job, resumedState:job.state, state:"polling_stopped"};
}
export function resumeMediaPolling(job: MediaJob): MediaJob {
  if (job.state !== "polling_stopped" || !job.resumedState || !job.remoteId) throw new Error("cannot resume polling");
  return {...job, state:job.resumedState, resumedState:undefined};
}
export function mediaContent(job: MediaJob): MediaCommand {
  if (job.state !== "succeeded" || !job.remoteId || !job.contentPath || !job.operation.startsWith("video.")) throw new Error("video content unavailable");
  assertId(job.remoteId);
  const expected = "/v1/videos/" + job.remoteId + "/content";
  if (job.contentPath !== expected) throw new Error("untrusted content path");
  return {kind:"content", method:"GET", path:expected};
}

/** Conservative same-origin result policy for MUSE2API. Never forward provider Authorization cross-origin. */
export function safeMuseMediaResult(baseUrl: string, raw: string): string | null {
  try {
    const base = new URL(baseUrl);
    if (base.username || base.password || base.search || base.hash) return null;
    if (base.protocol !== "https:" && !(base.protocol === "http:" && ["127.0.0.1","localhost","[::1]"].includes(base.hostname))) return null;
    const result = new URL(raw, base.origin);
    if (result.origin !== base.origin || result.username || result.password || result.search || result.hash ||
        !/^\/v1\/media\/[A-Za-z0-9_.-]{1,256}$/.test(result.pathname)) return null;
    return result.href;
  } catch { return null; }
}

