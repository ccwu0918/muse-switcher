import type {
  ByokModelDayUsage,
  ByokUsageSource,
  MuseAccountDayUsage,
  UsageDayBucket,
  UsageHourBucket,
  UsageLedger,
} from "./types";

export type UsageRange = "24h" | "today" | "7d" | "30d" | "all";

export interface AggregatedMuseUsageRow {
  accountId: string;
  alias: string;
  turns: number;
  estimatedInputTokens: number;
  estimatedOutputTokens: number;
  estimatedTotalTokens: number;
  quotaDeltaPercent: number;
}

export interface AggregatedByokUsageRow {
  key: string;
  source: ByokUsageSource;
  providerId: string;
  providerName: string;
  model: string;
  requests: number;
  inputTokens: number;
  outputTokens: number;
  totalTokens: number;
  exactRequests: number;
  estimatedRequests: number;
  unknownRequests: number;
  unclassifiedRequests: number;
  exactTokens: number;
  estimatedTokens: number;
  unclassifiedTokens: number;
}

export interface HourlyUsagePoint {
  hourStartMs: number;
  label: string;
  museInputTokens: number;
  museOutputTokens: number;
  museEstimatedTokens: number;
  museTurns: number;
  museQuotaDeltaPercent: number;
  byokInputTokens: number;
  byokOutputTokens: number;
  byokTokens: number;
  byokRequests: number;
  totalTokens: number;
}

export interface UsageSummary {
  range: UsageRange;
  dayCount: number;
  hasHourlyData: boolean;
  hourlyFallbackUsed: boolean;
  museTotalTurns: number;
  museEstimatedInputTokens: number;
  museEstimatedOutputTokens: number;
  museEstimatedTotalTokens: number;
  museTotalQuotaDeltaPercent: number;
  byokTotalRequests: number;
  byokExactRequests: number;
  byokEstimatedRequests: number;
  byokUnknownRequests: number;
  byokUnclassifiedRequests: number;
  byokExactTokens: number;
  byokEstimatedTokens: number;
  byokUnclassifiedTokens: number;
  byokInputTokens: number;
  byokOutputTokens: number;
  byokTotalTokens: number;
  museRows: AggregatedMuseUsageRow[];
  byokRows: AggregatedByokUsageRow[];
  hourlySeries: HourlyUsagePoint[];
  dailySeries: Array<{
    date: string;
    museEstimatedTokens: number;
    byokTokens: number;
    museTurns: number;
    byokRequests: number;
  }>;
}

const HOUR_MS = 3_600_000;
const validCount = (value: unknown): number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : 0;

/** Existing ledgers only recorded exactRequests; never guess the remaining categories. */
export function byokProvenance(row: Pick<AggregatedByokUsageRow, "requests" | "exactRequests" | "estimatedRequests" | "unknownRequests" | "unclassifiedRequests">):
  "exact" | "estimated" | "unknown" | "unclassified" | "mixed" {
  if (!row.requests || row.unclassifiedRequests === row.requests) return "unclassified";
  if (row.exactRequests === row.requests) return "exact";
  if (row.estimatedRequests === row.requests) return "estimated";
  if (row.unknownRequests === row.requests) return "unknown";
  return "mixed";
}
function normalizedByokCounts(row: ByokModelDayUsage, total: number) {
  const requests = validCount(row.requests);
  // Zero total usage cannot establish an exact token count, even in old data.
  const exactRequests = total > 0 ? Math.min(requests, validCount(row.exactRequests)) : 0;
  const estimatedRequests = total > 0 ? Math.min(requests - exactRequests, validCount(row.estimatedRequests)) : 0;
  const unknownRequests = Math.min(requests - exactRequests - estimatedRequests, validCount(row.unknownRequests));
  const exactTokens = exactRequests > 0 ? Math.min(total, validCount(row.exactTokens)) : 0;
  const estimatedTokens = estimatedRequests > 0 ? Math.min(total - exactTokens, validCount(row.estimatedTokens)) : 0;
  return { requests, exactRequests, estimatedRequests, unknownRequests,
    unclassifiedRequests: requests - exactRequests - estimatedRequests - unknownRequests,
    exactTokens, estimatedTokens, unclassifiedTokens: total - exactTokens - estimatedTokens };
}

/**
 * Lightweight BPE-approximate token estimator for mixed CJK + Latin text.
 * Matches the Swift and Rust native estimators.
 */
export function estimateTextTokens(text: string): number {
  const s = text.trim();
  if (!s) return 0;
  let cjk = 0;
  let other = 0;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3000 && code <= 0x303f) ||
      (code >= 0xff00 && code <= 0xffef) ||
      (code >= 0x3040 && code <= 0x30ff) ||
      (code >= 0xac00 && code <= 0xd7af)
    ) {
      cjk++;
    } else {
      other++;
    }
  }
  return Math.max(1, Math.ceil(cjk * 0.75 + other * 0.25));
}

export function formatLocalDateKey(now: Date = new Date()): string {
  const y = now.getFullYear();
  const m = String(now.getMonth() + 1).padStart(2, "0");
  const d = String(now.getDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}

export function formatLocalHourLabel(ms: number): string {
  const d = new Date(ms);
  return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
}

export function formatCompactTokens(n: number): string {
  const v = Math.max(0, Math.round(n));
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(2)}M`;
  if (v >= 10_000) return `${(v / 1_000).toFixed(1)}K`;
  if (v >= 1_000) return `${(v / 1_000).toFixed(2)}K`;
  return String(v);
}

function cutoffDateKey(range: UsageRange, now: Date): string | null {
  if (range === "all") return null;
  if (range === "today" || range === "24h") return formatLocalDateKey(now);
  const d = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  d.setDate(d.getDate() - (range === "7d" ? 6 : 29));
  return formatLocalDateKey(d);
}

function buildRolling24hSeries(
  hours: UsageHourBucket[] | undefined,
  now: Date
): { series: HourlyUsagePoint[]; activeBuckets: UsageHourBucket[] } {
  const currentHourStart = Math.floor(now.getTime() / HOUR_MS) * HOUR_MS;
  const windowStart = currentHourStart - 23 * HOUR_MS;
  const byHour = new Map<number, UsageHourBucket>();
  const activeBuckets: UsageHourBucket[] = [];

  for (const b of hours || []) {
    if (!Number.isFinite(b.hourStartMs)) continue;
    const aligned = Math.floor(b.hourStartMs / HOUR_MS) * HOUR_MS;
    if (aligned < windowStart || aligned > currentHourStart) continue;
    activeBuckets.push({ ...b, hourStartMs: aligned });
    const existing = byHour.get(aligned);
    if (!existing) {
      byHour.set(aligned, {
        hourStartMs: aligned,
        museAccounts: { ...(b.museAccounts || {}) },
        byokModels: { ...(b.byokModels || {}) },
      });
    } else {
      for (const [accId, rec] of Object.entries(b.museAccounts || {})) {
        const prev = existing.museAccounts[accId];
        if (prev) {
          existing.museAccounts[accId] = {
            ...prev,
            alias: rec.alias || prev.alias,
            turns: (prev.turns || 0) + (rec.turns || 0),
            estimatedInputTokens: (prev.estimatedInputTokens || 0) + (rec.estimatedInputTokens || 0),
            estimatedOutputTokens: (prev.estimatedOutputTokens || 0) + (rec.estimatedOutputTokens || 0),
            quotaDeltaPercent: (prev.quotaDeltaPercent || 0) + (rec.quotaDeltaPercent || 0),
            lastSeenUsedPercent: rec.lastSeenUsedPercent ?? prev.lastSeenUsedPercent,
          };
        } else {
          existing.museAccounts[accId] = { ...rec };
        }
      }
      for (const [k, rec] of Object.entries(b.byokModels || {})) {
        const prev = existing.byokModels[k];
        if (prev) {
          existing.byokModels[k] = {
            ...prev,
            providerName: rec.providerName || prev.providerName,
            requests: (prev.requests || 0) + (rec.requests || 0),
            inputTokens: (prev.inputTokens || 0) + (rec.inputTokens || 0),
            outputTokens: (prev.outputTokens || 0) + (rec.outputTokens || 0),
            totalTokens: (prev.totalTokens || 0) + (rec.totalTokens || 0),
            exactRequests: (prev.exactRequests || 0) + (rec.exactRequests || 0),
            estimatedRequests: (prev.estimatedRequests || 0) + (rec.estimatedRequests || 0),
            unknownRequests: (prev.unknownRequests || 0) + (rec.unknownRequests || 0),
            exactTokens: (prev.exactTokens || 0) + (rec.exactTokens || 0),
            estimatedTokens: (prev.estimatedTokens || 0) + (rec.estimatedTokens || 0),
          };
        } else {
          existing.byokModels[k] = { ...rec };
        }
      }
    }
  }

  const series: HourlyUsagePoint[] = [];
  for (let i = 0; i < 24; i++) {
    const hStart = windowStart + i * HOUR_MS;
    const b = byHour.get(hStart);
    let museIn = 0;
    let museOut = 0;
    let museTurns = 0;
    let museQuotaDelta = 0;
    let byokIn = 0;
    let byokOut = 0;
    let byokTot = 0;
    let byokReqs = 0;
    if (b) {
      for (const rec of Object.values(b.museAccounts || {})) {
        museIn += Math.max(0, rec.estimatedInputTokens || 0);
        museOut += Math.max(0, rec.estimatedOutputTokens || 0);
        museTurns += Math.max(0, rec.turns || 0);
        museQuotaDelta += Math.max(0, rec.quotaDeltaPercent || 0);
      }
      for (const rec of Object.values(b.byokModels || {})) {
        const inp = Math.max(0, rec.inputTokens || 0);
        const out = Math.max(0, rec.outputTokens || 0);
        byokIn += inp;
        byokOut += out;
        byokTot += Math.max(inp + out, rec.totalTokens || 0);
        byokReqs += Math.max(0, rec.requests || 0);
      }
    }
    const museEst = museIn + museOut;
    series.push({
      hourStartMs: hStart,
      label: formatLocalHourLabel(hStart),
      museInputTokens: museIn,
      museOutputTokens: museOut,
      museEstimatedTokens: museEst,
      museTurns,
      museQuotaDeltaPercent: museQuotaDelta,
      byokInputTokens: byokIn,
      byokOutputTokens: byokOut,
      byokTokens: byokTot,
      byokRequests: byokReqs,
      totalTokens: museEst + byokTot,
    });
  }
  return { series, activeBuckets };
}

export function aggregateUsageLedger(
  ledger: UsageLedger | undefined | null,
  range: UsageRange,
  now: Date = new Date()
): UsageSummary {
  const is24h = range === "24h";
  const { series: hourlySeries, activeBuckets: activeHourBuckets } = buildRolling24hSeries(
    ledger?.hours,
    now
  );
  const hasHourlyData = activeHourBuckets.length > 0;

  const cutoff = cutoffDateKey(range, now);
  const days: UsageDayBucket[] = (ledger?.days || [])
    .filter((d) => !cutoff || d.date >= cutoff)
    .slice()
    .sort((a, b) => a.date.localeCompare(b.date));

  const useHourlySource = is24h && hasHourlyData;
  const hourlyFallbackUsed = is24h && !hasHourlyData && days.length > 0;

  const museMap = new Map<string, AggregatedMuseUsageRow>();
  const byokMap = new Map<string, AggregatedByokUsageRow>();
  const dailySeries: UsageSummary["dailySeries"] = [];

  let museTotalTurns = 0;
  let museEstimatedInputTokens = 0;
  let museEstimatedOutputTokens = 0;
  let museTotalQuotaDeltaPercent = 0;
  let byokTotalRequests = 0;
  let byokExactRequests = 0;
  let byokInputTokens = 0;
  let byokOutputTokens = 0;
  let byokTotalTokens = 0;

  const consumeAccountsAndModels = (
    museAccounts: Record<string, MuseAccountDayUsage> | undefined,
    byokModels: Record<string, ByokModelDayUsage> | undefined
  ) => {
    let bucketMuseEst = 0;
    let bucketMuseTurns = 0;
    let bucketByokTok = 0;
    let bucketByokReq = 0;

    for (const [accId, rec] of Object.entries<MuseAccountDayUsage>(museAccounts || {})) {
      const inp = Math.max(0, rec.estimatedInputTokens || 0);
      const out = Math.max(0, rec.estimatedOutputTokens || 0);
      const turns = Math.max(0, rec.turns || 0);
      const qDelta = Math.max(0, rec.quotaDeltaPercent || 0);
      bucketMuseEst += inp + out;
      bucketMuseTurns += turns;
      museTotalTurns += turns;
      museEstimatedInputTokens += inp;
      museEstimatedOutputTokens += out;
      museTotalQuotaDeltaPercent += qDelta;

      const existing = museMap.get(accId);
      if (existing) {
        existing.alias = rec.alias || existing.alias;
        existing.turns += turns;
        existing.estimatedInputTokens += inp;
        existing.estimatedOutputTokens += out;
        existing.estimatedTotalTokens += inp + out;
        existing.quotaDeltaPercent += qDelta;
      } else {
        museMap.set(accId, {
          accountId: accId,
          alias: rec.alias || accId,
          turns,
          estimatedInputTokens: inp,
          estimatedOutputTokens: out,
          estimatedTotalTokens: inp + out,
          quotaDeltaPercent: qDelta,
        });
      }
    }

    for (const [key, rec] of Object.entries<ByokModelDayUsage>(byokModels || {})) {
      const inp = validCount(rec.inputTokens);
      const out = validCount(rec.outputTokens);
      const tot = Math.max(validCount(inp + out), validCount(rec.totalTokens), inp, out);
      const provenance = normalizedByokCounts(rec, tot);
      const reqs = provenance.requests;
      const exactReqs = provenance.exactRequests;
      bucketByokTok += tot;
      bucketByokReq += reqs;
      byokTotalRequests += reqs;
      byokExactRequests += exactReqs;
      byokInputTokens += inp;
      byokOutputTokens += out;
      byokTotalTokens += tot;

      const existing = byokMap.get(key);
      if (existing) {
        existing.providerName = rec.providerName || existing.providerName;
        existing.requests += reqs;
        existing.exactRequests += exactReqs;
        existing.estimatedRequests += provenance.estimatedRequests;
        existing.unknownRequests += provenance.unknownRequests;
        existing.unclassifiedRequests += provenance.unclassifiedRequests;
        existing.exactTokens += provenance.exactTokens;
        existing.estimatedTokens += provenance.estimatedTokens;
        existing.unclassifiedTokens += provenance.unclassifiedTokens;
        existing.inputTokens += inp;
        existing.outputTokens += out;
        existing.totalTokens += tot;
      } else {
        byokMap.set(key, {
          key,
          source: rec.source,
          providerId: rec.providerId,
          providerName: rec.providerName || rec.providerId,
          model: rec.model || "default",
          inputTokens: inp,
          outputTokens: out,
          totalTokens: tot,
          ...provenance,
        });
      }
    }

    return { bucketMuseEst, bucketMuseTurns, bucketByokTok, bucketByokReq };
  };

  if (useHourlySource) {
    for (const hb of activeHourBuckets) {
      consumeAccountsAndModels(hb.museAccounts, hb.byokModels);
    }
    for (const day of days) {
      let dayMuseEst = 0;
      let dayMuseTurns = 0;
      let dayByokTok = 0;
      let dayByokReq = 0;
      for (const rec of Object.values(day.museAccounts || {})) {
        dayMuseEst += Math.max(0, rec.estimatedInputTokens || 0) + Math.max(0, rec.estimatedOutputTokens || 0);
        dayMuseTurns += Math.max(0, rec.turns || 0);
      }
      for (const rec of Object.values(day.byokModels || {})) {
        dayByokTok += Math.max(
          Math.max(0, rec.inputTokens || 0) + Math.max(0, rec.outputTokens || 0),
          rec.totalTokens || 0
        );
        dayByokReq += Math.max(0, rec.requests || 0);
      }
      dailySeries.push({
        date: day.date,
        museEstimatedTokens: dayMuseEst,
        byokTokens: dayByokTok,
        museTurns: dayMuseTurns,
        byokRequests: dayByokReq,
      });
    }
  } else {
    for (const day of days) {
      const { bucketMuseEst, bucketMuseTurns, bucketByokTok, bucketByokReq } =
        consumeAccountsAndModels(day.museAccounts, day.byokModels);
      dailySeries.push({
        date: day.date,
        museEstimatedTokens: bucketMuseEst,
        byokTokens: bucketByokTok,
        museTurns: bucketMuseTurns,
        byokRequests: bucketByokReq,
      });
    }
  }

  const museRows = Array.from(museMap.values()).sort(
    (a, b) =>
      b.estimatedTotalTokens - a.estimatedTotalTokens ||
      b.quotaDeltaPercent - a.quotaDeltaPercent ||
      b.turns - a.turns
  );
  const byokRows = Array.from(byokMap.values()).sort(
    (a, b) => b.totalTokens - a.totalTokens || b.requests - a.requests
  );

  return {
    range,
    dayCount: days.length,
    hasHourlyData,
    hourlyFallbackUsed,
    museTotalTurns,
    museEstimatedInputTokens,
    museEstimatedOutputTokens,
    museEstimatedTotalTokens: museEstimatedInputTokens + museEstimatedOutputTokens,
    museTotalQuotaDeltaPercent,
    byokTotalRequests,
    byokExactRequests,
    byokEstimatedRequests: byokRows.reduce((n, r) => n + r.estimatedRequests, 0),
    byokUnknownRequests: byokRows.reduce((n, r) => n + r.unknownRequests, 0),
    byokUnclassifiedRequests: byokRows.reduce((n, r) => n + r.unclassifiedRequests, 0),
    byokExactTokens: byokRows.reduce((n, r) => n + r.exactTokens, 0),
    byokEstimatedTokens: byokRows.reduce((n, r) => n + r.estimatedTokens, 0),
    byokUnclassifiedTokens: byokRows.reduce((n, r) => n + r.unclassifiedTokens, 0),    byokInputTokens,
    byokOutputTokens,
    byokTotalTokens,
    museRows,
    byokRows,
    hourlySeries,
    dailySeries,
  };
}

export function usageSummaryToCsv(summary: UsageSummary): string {
  const escCsv = (v: string | number) => {
    const s = String(v);
    return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  const lines: string[] = [
    "category,source,name,model_or_id,turns_or_requests,input_tokens,output_tokens,total_tokens,quota_delta_pct,accuracy,exact_requests,estimated_requests,unknown_requests,unclassified_requests,exact_tokens,estimated_tokens,unclassified_tokens",
  ];
  for (const m of summary.museRows) {
    lines.push(
      [
        "muse_account",
        "muse_web",
        m.alias,
        m.accountId,
        m.turns,
        m.estimatedInputTokens,
        m.estimatedOutputTokens,
        m.estimatedTotalTokens,
        m.quotaDeltaPercent,
        "estimated", "", "", "", "", "", "", "",
      ]
        .map(escCsv)
        .join(",")
    );
  }
  for (const b of summary.byokRows) {
    lines.push(
      [
        "byok_external",
        b.source,
        b.providerName,
        b.model,
        b.requests,
        b.inputTokens,
        b.outputTokens,
        b.totalTokens,
        "",
        byokProvenance(b),
        b.exactRequests, b.estimatedRequests, b.unknownRequests, b.unclassifiedRequests,
        b.exactTokens, b.estimatedTokens, b.unclassifiedTokens,
      ]
        .map(escCsv)
        .join(",")
    );
  }
  return lines.join("\n");
}
