import test from "node:test";
import assert from "node:assert/strict";
import {
  aggregateUsageLedger,
  byokProvenance,
  estimateTextTokens,
  formatCompactTokens,
  usageSummaryToCsv,
} from "../shared/usage";
import type { UsageLedger } from "../shared/types";

test("estimateTextTokens handles CJK and English text reasonably", () => {
  assert.equal(estimateTextTokens(""), 0);
  assert.equal(estimateTextTokens("   "), 0);
  assert.equal(estimateTextTokens("hello world"), 3); // 11 * 0.25 = 2.75 -> 3
  assert.equal(estimateTextTokens("你好世界"), 3); // 4 * 0.75 = 3
  assert.ok(estimateTextTokens("用 TypeScript 写一个快速排序") >= 8);
});

test("aggregateUsageLedger filters date ranges and merges Muse + BYOK rows", () => {
  const ledger: UsageLedger = {
    version: 1,
    updatedAtMs: 1700000000000,
    days: [
      {
        date: "2026-12-01",
        museAccounts: {
          acc1: {
            accountId: "acc1",
            alias: "主号",
            turns: 5,
            estimatedInputTokens: 500,
            estimatedOutputTokens: 1200,
            quotaDeltaPercent: 12,
            lastSeenUsedPercent: 30,
          },
        },
        byokModels: {
          "muse_code::p1::gemini-2.5-pro": {
            source: "muse_code",
            providerId: "p1",
            providerName: "OpenRouter",
            model: "gemini-2.5-pro",
            requests: 4,
            inputTokens: 2000,
            outputTokens: 1000,
            totalTokens: 3000,
            exactRequests: 4,
          },
        },
      },
      {
        date: "2026-12-17",
        museAccounts: {
          acc1: {
            accountId: "acc1",
            alias: "主号",
            turns: 2,
            estimatedInputTokens: 300,
            estimatedOutputTokens: 700,
            quotaDeltaPercent: 5,
            lastSeenUsedPercent: 35,
          },
        },
        byokModels: {
          "muse_code::p1::gemini-2.5-pro": {
            source: "muse_code",
            providerId: "p1",
            providerName: "OpenRouter",
            model: "gemini-2.5-pro",
            requests: 2,
            inputTokens: 1500,
            outputTokens: 500,
            totalTokens: 2000,
            exactRequests: 2,
          },
          "group_chat::ext1::gpt-4.1": {
            source: "group_chat",
            providerId: "ext1",
            providerName: "OpenAI",
            model: "gpt-4.1",
            requests: 1,
            inputTokens: 400,
            outputTokens: 200,
            totalTokens: 600,
            exactRequests: 1,
          },
        },
      },
    ],
  };

  const now = new Date(2026, 11, 17, 15, 0, 0);
  const today = aggregateUsageLedger(ledger, "today", now);
  assert.equal(today.museTotalTurns, 2);
  assert.equal(today.museEstimatedTotalTokens, 1000);
  assert.equal(today.museTotalQuotaDeltaPercent, 5);
  assert.equal(today.byokTotalRequests, 3);
  assert.equal(today.byokTotalTokens, 2600);
  assert.equal(today.byokRows.length, 2);

  const all = aggregateUsageLedger(ledger, "all", now);
  assert.equal(all.museTotalTurns, 7);
  assert.equal(all.museEstimatedTotalTokens, 2700);
  assert.equal(all.museTotalQuotaDeltaPercent, 17);
  assert.equal(all.byokTotalTokens, 5600);
  assert.equal(all.byokRows[0].totalTokens, 5000);

  const csv = usageSummaryToCsv(all);
  assert.match(csv, /muse_account,muse_web,主号,acc1,7,800,1900,2700,17,estimated/);
  assert.match(csv, /byok_external,muse_code,OpenRouter,gemini-2\.5-pro,6,3500,1500,5000,,exact/);
  assert.equal(formatCompactTokens(1_250_000), "1.25M");
  assert.equal(formatCompactTokens(12_340), "12.3K");
});

test("aggregateUsageLedger builds 24-hour rolling hourly series and filters expired hours", () => {
  const now = new Date(2026, 11, 19, 16, 20, 0);
  const currentHour = Math.floor(now.getTime() / 3_600_000) * 3_600_000;
  const twoHoursAgo = currentHour - 2 * 3_600_000;
  const expiredHour = currentHour - 26 * 3_600_000;

  const ledger: UsageLedger = {
    version: 1,
    updatedAtMs: now.getTime(),
    days: [],
    hours: [
      {
        hourStartMs: expiredHour,
        museAccounts: {
          acc1: {
            accountId: "acc1",
            alias: "Jenny",
            turns: 99,
            estimatedInputTokens: 9999,
            estimatedOutputTokens: 9999,
            quotaDeltaPercent: 50,
            lastSeenUsedPercent: 50,
          },
        },
        byokModels: {},
      },
      {
        hourStartMs: twoHoursAgo,
        museAccounts: {
          acc1: {
            accountId: "acc1",
            alias: "Jenny",
            turns: 3,
            estimatedInputTokens: 600,
            estimatedOutputTokens: 400,
            quotaDeltaPercent: 4,
            lastSeenUsedPercent: 60,
          },
        },
        byokModels: {},
      },
      {
        hourStartMs: currentHour,
        museAccounts: {
          acc2: {
            accountId: "acc2",
            alias: "Misa",
            turns: 2,
            estimatedInputTokens: 300,
            estimatedOutputTokens: 200,
            quotaDeltaPercent: 2,
            lastSeenUsedPercent: 40,
          },
        },
        byokModels: {
          "muse_code::p1::claude-sonnet": {
            source: "muse_code",
            providerId: "p1",
            providerName: "Anthropic",
            model: "claude-sonnet",
            requests: 1,
            inputTokens: 1200,
            outputTokens: 800,
            totalTokens: 2000,
            exactRequests: 1,
          },
        },
      },
    ],
  };

  const s24 = aggregateUsageLedger(ledger, "24h", now);
  assert.equal(s24.hasHourlyData, true);
  assert.equal(s24.hourlyFallbackUsed, false);
  assert.equal(s24.hourlySeries.length, 24);
  assert.equal(s24.museTotalTurns, 5);
  assert.equal(s24.museEstimatedTotalTokens, 1500);
  assert.equal(s24.museTotalQuotaDeltaPercent, 6);
  assert.equal(s24.byokTotalTokens, 2000);
  assert.equal(s24.hourlySeries[21].museEstimatedTokens, 1000);
  assert.equal(s24.hourlySeries[23].museEstimatedTokens, 500);
  assert.equal(s24.hourlySeries[23].byokTokens, 2000);
  assert.equal(s24.hourlySeries[23].totalTokens, 2500);
});

test("BYOK provenance keeps historical data unclassified and splits new request/token counts", () => {
  const now = new Date(2026, 11, 19, 16, 20, 0);
  const hour = Math.floor(now.getTime() / 3_600_000) * 3_600_000;
  const key = "group_chat::p::m";
  const identity = {source:"group_chat" as const, providerId:"p", providerName:"Fixture", model:"m"};
  const legacy = {...identity, requests:3, exactRequests:1, inputTokens:40, outputTokens:20, totalTokens:60};
  const newer = {...identity, requests:3, exactRequests:1, estimatedRequests:1, unknownRequests:1,
    inputTokens:10, outputTokens:20, totalTokens:30, exactTokens:20, estimatedTokens:10};
  const zeroLegacy = {...identity, providerId:"zero", requests:1, exactRequests:1, inputTokens:0, outputTokens:0, totalTokens:0};
  const ledger: UsageLedger = {version:1, updatedAtMs:now.getTime(),
    days:[{date:"2026-12-18", museAccounts:{}, byokModels:{[key]:legacy}},
      {date:"2026-12-19", museAccounts:{}, byokModels:{[key]:newer, zero:zeroLegacy}}],
    hours:[{hourStartMs:hour-3_600_000, museAccounts:{}, byokModels:{[key]:legacy}},
      {hourStartMs:hour, museAccounts:{}, byokModels:{[key]:newer, zero:zeroLegacy}}]};
  for (const range of ["all","24h"] as const) {
    const summary = aggregateUsageLedger(ledger, range, now);
    const row = summary.byokRows.find(r => r.key === key)!;
    assert.deepEqual([row.requests, row.exactRequests, row.estimatedRequests, row.unknownRequests, row.unclassifiedRequests], [6,2,1,1,2]);
    assert.deepEqual([row.totalTokens,row.exactTokens,row.estimatedTokens,row.unclassifiedTokens], [90,20,10,60]);
    assert.equal(byokProvenance(row), "mixed");
    assert.equal(byokProvenance(summary.byokRows.find(r=>r.key==="zero")!), "unclassified");
    assert.equal(summary.byokUnclassifiedRequests, 3);
    assert.equal(summary.byokExactTokens, 20);
    assert.match(usageSummaryToCsv(summary), /,mixed,2,1,1,2,20,10,60/);
  }
});

test("malformed historical counts cannot create negative or more-than-total classified usage", () => {
  const now = new Date(2026, 11, 19, 16, 20, 0);
  const ledger: UsageLedger = {version:1,updatedAtMs:now.getTime(),days:[{date:"2026-12-19",museAccounts:{},
    byokModels:{bad:{source:"muse_code",providerId:"bad",providerName:"Fixture",model:"m",requests:2,exactRequests:9,
      estimatedRequests:99,unknownRequests:9,inputTokens:3,outputTokens:2,totalTokens:5,exactTokens:99,estimatedTokens:20}}}]};
  const row = aggregateUsageLedger(ledger,"today",now).byokRows[0];
  assert.deepEqual([row.exactRequests,row.estimatedRequests,row.unknownRequests,row.unclassifiedRequests],[2,0,0,0]);
  assert.deepEqual([row.exactTokens,row.estimatedTokens,row.unclassifiedTokens],[5,0,0]);
});
