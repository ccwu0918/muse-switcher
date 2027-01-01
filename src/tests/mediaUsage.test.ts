import test from "node:test";
import assert from "node:assert/strict";
import {summarizeMediaUsage,combineMediaUsage,type MediaUsageSnapshot,type MediaUsageCounts} from "../shared/mediaDesktop";

const DAY=86400000,now=Date.UTC(2027,0,1,8),today=Math.floor(now/DAY)*DAY;
const counts=(n:number,ok=n,http=0,unknown=0,limited=0,ms=n*10,bytes=0):MediaUsageCounts=>({
  attempts:n,validated2xx:ok,httpErrors:http,unconfirmed:unknown,rateLimited:limited,elapsedMs:ms,receivedBytes:bytes
});
const zero=counts(0);
test("media usage filters UTC periods and keeps transport kinds separate",()=>{
  const snapshot:MediaUsageSnapshot={available:true,updatedAtMs:now,droppedEvents:0,rows:[
    {dayStartMs:today,providerId:"p1",model:"m",operation:"image.generate",generation:counts(2,1,1,0,1),poll:counts(3,2,0,1),download:counts(1,1,0,0,0,40,69)},
    {dayStartMs:today-DAY,providerId:"p1",model:"m",operation:"image.generate",generation:counts(1),poll:zero,download:zero},
    {dayStartMs:today-DAY*8,providerId:"p2",model:null,operation:"video.generate",generation:counts(2),poll:zero,download:zero},
    {dayStartMs:today+DAY,providerId:"future",operation:"image.edit",generation:counts(900),poll:zero,download:zero}
  ]};
  const one=summarizeMediaUsage(snapshot,1,now),week=summarizeMediaUsage(snapshot,7,now),month=summarizeMediaUsage(snapshot,30,now);
  assert.equal(one.totals.generation.attempts,2);assert.equal(week.totals.generation.attempts,3);assert.equal(month.totals.generation.attempts,5);
  assert.equal(one.totals.poll.attempts,3);assert.equal(one.totals.download.receivedBytes,69);
  const combined=combineMediaUsage(one.totals);assert.equal(combined.attempts,6);assert.equal(combined.validated2xx,4);
  assert.equal(combined.rateLimited,1);assert.equal(combined.unconfirmed,1);assert.equal(combined.elapsedMs,90);
  assert.equal(week.groups.length,1);assert.equal(week.daily.length,7);assert.equal(month.groups.length,2);
  assert.equal(week.daily[0].generation.attempts,0);assert.equal(week.daily.at(-1)?.generation.attempts,2);
  assert.equal(month.groups.find(g=>g.providerId==="p2")?.model,null);
});
test("empty or unavailable snapshot has no fabricated observations",()=>{
  const result=summarizeMediaUsage({available:false,updatedAtMs:0,droppedEvents:0,rows:[]},7,now);
  assert.equal(combineMediaUsage(result.totals).attempts,0);assert.equal(result.groups.length,0);assert.equal(result.daily.length,7);
});
