import assert from "node:assert/strict";
import test from "node:test";
import { appendObservation, classifyTokenUsage, observationFrom, summarizeProviderHealth, modelProbeFromResult, modelProbeHealth,
} from "../shared/providerHealth";
import type { ProviderObservation } from "../shared/providerHealth";

const exact = classifyTokenUsage({input:2, output:3, total:5}, false);
const base = (partial: Partial<ProviderObservation> = {}): ProviderObservation => ({
  requestId:"r1", providerId:"p1", model:"m1", source:"group_chat", observedAtMs:1000, outcome:"success",
  status:200, latencyMs:120, firstTokenMs:20, usage:exact, ...partial,
});
test("zero or missing usage is unknown; explicit estimated and locally estimated are separate", () => {
  assert.equal(classifyTokenUsage({input:0,output:0,total:0},false).provenance,"unknown");
  assert.equal(classifyTokenUsage(undefined,false,{input:2,output:3}).provenance,"estimated");
  assert.equal(classifyTokenUsage({total:5},true).provenance,"estimated");
  assert.equal(classifyTokenUsage({input:2,output:3,total:1},false).total,5);
  assert.equal(classifyTokenUsage({input:9007199254740991,output:5,total:7},false).provenance,"unknown");
});
test("unknown input/output remains unknown rather than fabricated exact zeros", () => {
  assert.deepEqual(classifyTokenUsage({total:6},false),{provenance:"exact",input:null,output:null,total:6});
});
test("append deduplicates request identity and strips arbitrary fields", () => {
  const raw = {...base(), incidental:"synthetic text never persisted"};
  const list = appendObservation([],raw);
  assert.equal(Object.hasOwn(list[0],"incidental"),false);
  assert.equal(appendObservation(list,base({usage:classifyTokenUsage({total:100},false)})).length,1);
});
test("usage provenance and media are separate; errors do not inflate success usage", () => {
  let rows: ProviderObservation[] = [];
  for (const o of [
    base(),base({requestId:"r2",usage:classifyTokenUsage({total:3},true)}),
    base({requestId:"r3",usage:classifyTokenUsage(undefined,false)}),base({requestId:"r4",outcome:"error",status:500}),
    base({requestId:"r5",source:"media"}),base({requestId:"r6",outcome:"cancelled"}),
  ]) rows=appendObservation(rows,o);
  const s=summarizeProviderHealth(rows,"p1",1100);
  assert.equal(s.requests,6); assert.equal(s.successes,4); assert.equal(s.errors,1); assert.equal(s.cancelled,1);
  assert.equal(s.exactTokens,5); assert.equal(s.estimatedTokens,3); assert.equal(s.unknownUsageRequests,1); assert.equal(s.mediaRequests,1);
  assert.equal(observationFrom(base({outcome:"cancelled"})).usage.provenance,"unknown");
});
test("rate limit retry window and cancellation do not masquerade as healthy", () => {
  const rows=[base(),base({requestId:"r2",observedAtMs:2000,outcome:"error",status:429,retryAfterMs:60_000}),base({requestId:"r3",observedAtMs:3000,outcome:"cancelled"})].map(observationFrom);
  const s=summarizeProviderHealth(rows,"p1",5000,1000);
  assert.equal(s.state,"rate_limited");assert.equal(s.retryNotBeforeMs,62000);assert.equal(s.consecutiveFailures,1);
});
test("auth, stale, unknown and p95 are explicitly distinguished", () => {
  assert.equal(summarizeProviderHealth([],"p1",1000).state,"unknown");
  assert.equal(summarizeProviderHealth([base()],"p1",5000,1000).state,"stale");
  assert.equal(summarizeProviderHealth([base({outcome:"error",status:401})],"p1",1001).state,"auth_required");
  const rows=[base(),base({requestId:"r2",latencyMs:400,firstTokenMs:35,observedAtMs:1200})];
  const s=summarizeProviderHealth(rows,"p1",1300);
  assert.equal(s.state,"healthy");assert.equal(s.latencyP95Ms,400);assert.equal(s.firstTokenP95Ms,35);
});

test("manual model probe has separate bounded metadata, stale state and HTTP classification", () => {
  const raw = {ok:true,latencyMs:32,statusCode:200,message:"arbitrary body",apiKey:"synthetic-secret"};
  const good = modelProbeFromResult(raw,1000);
  assert.deepEqual(good,{observedAtMs:1000,ok:true,status:200,latencyMs:32});
  assert.equal(modelProbeHealth(good,1001),"healthy");
  assert.equal(modelProbeHealth(good,301001),"stale");
  assert.equal(modelProbeHealth(good,500),"unknown");
  assert.equal(modelProbeHealth(undefined,1001),"unknown");
  for (const [status,state] of [[401,"auth_required"],[403,"auth_required"],[429,"rate_limited"],[503,"degraded"],[null,"degraded"]] as const) {
    assert.equal(modelProbeHealth(modelProbeFromResult({ok:false,latencyMs:1,statusCode:status},1000),1001),state);
  }
  assert.equal(modelProbeHealth(modelProbeFromResult({ok:true,latencyMs:1,statusCode:503},1000),1001),"degraded");
});
