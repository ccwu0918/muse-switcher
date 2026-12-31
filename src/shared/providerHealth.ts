/** Offline domain rules for v0.4.0. No I/O, tokens/secrets, or endpoint probing. */
export type UsageProvenance = "exact" | "estimated" | "unknown";
export type UsageSource = "group_chat" | "muse_code" | "media";
export type RequestOutcome = "success" | "error" | "cancelled";
export type HealthState = "unknown" | "stale" | "healthy" | "degraded" | "auth_required" | "rate_limited";

export interface TokenUsage {
  provenance: UsageProvenance;
  input: number | null;
  output: number | null;
  total: number | null;
}
export interface TokenFields { input?: number; output?: number; total?: number; }
export interface ProviderObservation {
  requestId: string;
  providerId: string;
  model: string;
  source: UsageSource;
  observedAtMs: number;
  outcome: RequestOutcome;
  status?: number;
  latencyMs?: number;
  firstTokenMs?: number;
  retryAfterMs?: number;
  usage: TokenUsage;
}

const count = (v: unknown): number | null =>
  typeof v === "number" && Number.isSafeInteger(v) && v >= 0 ? v : null;
const UNKNOWN: TokenUsage = { provenance: "unknown", input: null, output: null, total: null };
function normalize(fields?: TokenFields): Omit<TokenUsage, "provenance"> | null {
  if (!fields) return null;
  const input = count(fields.input), output = count(fields.output), reported = count(fields.total);
  const inferred = input !== null && output !== null ? count(input + output) : null;
  if (input !== null && output !== null && inferred === null) return null;
  const total = reported !== null ? Math.max(reported, inferred ?? 0, input ?? 0, output ?? 0) : inferred;
  if (total === null || total === 0) return null;
  return { input, output, total };
}

/** Provider zero/absent usage does not establish exact zero. */
export function classifyTokenUsage(
  provider: TokenFields | undefined,
  explicitlyEstimated: boolean,
  localEstimate?: TokenFields,
): TokenUsage {
  const known = normalize(provider);
  if (known) return { ...known, provenance: explicitlyEstimated ? "estimated" : "exact" };
  const local = normalize(localEstimate);
  return local ? { ...local, provenance: "estimated" } : { ...UNKNOWN };
}

/** Never copy arbitrary payload/headers/error strings into a persisted observation. */
export function observationFrom(input: ProviderObservation): ProviderObservation {
  if (!input.requestId.trim() || input.requestId.length > 128 ||
      !input.providerId.trim() || input.providerId.length > 128 ||
      !input.model.trim() || input.model.length > 256 ||
      count(input.observedAtMs) === null) throw new Error("invalid observation identity");
  if (!["group_chat", "muse_code", "media"].includes(input.source) ||
      !["success", "error", "cancelled"].includes(input.outcome)) throw new Error("invalid observation category");
  const status = count(input.status);
  const usage = input.outcome === "success" && input.source !== "media" &&
    (input.usage.provenance === "exact" || input.usage.provenance === "estimated")
    ? classifyTokenUsage({
      input: input.usage.input ?? undefined,
      output: input.usage.output ?? undefined,
      total: input.usage.total ?? undefined,
    }, input.usage.provenance === "estimated")
    : { ...UNKNOWN };
  return {
    requestId: input.requestId, providerId: input.providerId, model: input.model,
    source: input.source, observedAtMs: input.observedAtMs, outcome: input.outcome,
    status: status !== null && status >= 100 && status <= 599 ? status : undefined,
    latencyMs: count(input.latencyMs) ?? undefined, firstTokenMs: count(input.firstTokenMs) ?? undefined,
    retryAfterMs: count(input.retryAfterMs) ?? undefined, usage,
  };
}

/** Deduplicate completed request events; an existing request cannot be charged twice. */
export function appendObservation(existing: readonly ProviderObservation[], input: ProviderObservation): ProviderObservation[] {
  const obs = observationFrom(input);
  if (existing.some(x => x.providerId === obs.providerId && x.requestId === obs.requestId)) return [...existing];
  return [...existing, obs];
}

export interface ProviderHealthSummary {
  state: HealthState;
  requests: number;
  successes: number;
  errors: number;
  cancelled: number;
  consecutiveFailures: number;
  lastSuccessMs: number | null;
  lastObservedMs: number | null;
  latencyP95Ms: number | null;
  firstTokenP95Ms: number | null;
  retryNotBeforeMs: number | null;
  exactTokens: number;
  estimatedTokens: number;
  unknownUsageRequests: number;
  mediaRequests: number;
}
const percentile95 = (values: number[]): number | null => {
  if (!values.length) return null;
  const sorted = [...values].sort((a,b) => a-b);
  return sorted[Math.ceil(sorted.length * .95) - 1];
};
export function summarizeProviderHealth(
  observations: readonly ProviderObservation[], providerId: string, nowMs: number, staleAfterMs = 300_000,
): ProviderHealthSummary {
  if (count(nowMs) === null || count(staleAfterMs) === null || staleAfterMs < 1) throw new Error("invalid observation window");
  const rows = observations.filter(x => x.providerId === providerId && x.observedAtMs <= nowMs)
    .sort((a,b) => b.observedAtMs-a.observedAtMs);
  // A cancellation is not evidence of provider failure or recovery.
  const nonCancelled = rows.filter(x => x.outcome !== "cancelled");
  const last = nonCancelled[0];
  const successes = rows.filter(x => x.outcome === "success");
  let consecutiveFailures = 0;
  for (const x of nonCancelled) { if (x.outcome !== "error") break; consecutiveFailures++; }
  const retryNotBeforeMs = last?.status === 429 && last.retryAfterMs !== undefined
    ? count(last.observedAtMs + last.retryAfterMs) : null;
  let state: HealthState = "unknown";
  if (last && last.status === 429 && retryNotBeforeMs !== null && retryNotBeforeMs > nowMs) state = "rate_limited";
  else if (last && nowMs - last.observedAtMs > staleAfterMs) state = "stale";
  else if (last?.outcome === "success") state = "healthy";
  else if (last?.status === 401 || last?.status === 403) state = "auth_required";
  else if (last?.status === 429) state = "rate_limited";
  else if (last) state = "degraded";
  const tokenRows = successes.filter(x => x.source !== "media");
  return {
    state, requests: rows.length, successes: successes.length,
    errors: rows.filter(x => x.outcome === "error").length,
    cancelled: rows.filter(x => x.outcome === "cancelled").length,
    consecutiveFailures, lastSuccessMs: successes[0]?.observedAtMs ?? null,
    lastObservedMs: last?.observedAtMs ?? null,
    latencyP95Ms: percentile95(successes.flatMap(x => x.latencyMs === undefined ? [] : [x.latencyMs])),
    firstTokenP95Ms: percentile95(successes.flatMap(x => x.firstTokenMs === undefined ? [] : [x.firstTokenMs])),
    retryNotBeforeMs,
    exactTokens: tokenRows.reduce((sum,x) => sum + (x.usage.provenance === "exact" ? x.usage.total ?? 0 : 0),0),
    estimatedTokens: tokenRows.reduce((sum,x) => sum + (x.usage.provenance === "estimated" ? x.usage.total ?? 0 : 0),0),
    unknownUsageRequests: tokenRows.filter(x => x.usage.provenance === "unknown").length,
    mediaRequests: rows.filter(x => x.source === "media").length,
  };
}

/** User-initiated GET /models result only. It is not generation health or a billable request. */
export interface ProviderModelProbe {
  observedAtMs: number;
  ok: boolean;
  status: number | null;
  latencyMs: number | null;
}
export function modelProbeFromResult(
  result: { ok: boolean; latencyMs: number; statusCode: number | null },
  observedAtMs: number,
): ProviderModelProbe {
  if (count(observedAtMs) === null) throw new Error("invalid probe timestamp");
  const status = count(result.statusCode);
  const httpStatus = status !== null && status >= 100 && status <= 599 ? status : null;
  return { observedAtMs, ok: result.ok === true && httpStatus !== null && httpStatus >= 200 && httpStatus < 300,
    status: httpStatus, latencyMs: count(result.latencyMs) };
}
export function modelProbeHealth(probe: ProviderModelProbe | undefined, nowMs: number, staleAfterMs = 300_000): HealthState {
  if (!probe || count(nowMs) === null || count(staleAfterMs) === null || staleAfterMs < 1 ||
      probe.observedAtMs > nowMs || count(probe.observedAtMs) === null) return "unknown";
  if (nowMs - probe.observedAtMs > staleAfterMs) return "stale";
  if (probe.ok) return "healthy";
  if (probe.status === 401 || probe.status === 403) return "auth_required";
  if (probe.status === 429) return "rate_limited";
  return "degraded";
}
