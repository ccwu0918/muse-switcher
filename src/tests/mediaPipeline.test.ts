import test from "node:test";
import assert from "node:assert/strict";
import {prepareMediaBatch,batchReadiness,submitNextMediaBatch,collectNativeMediaGallery,type MediaBatchOptions} from "../shared/mediaPipeline.js";
import type {DesktopMediaApi,DesktopMediaSubmit,LocalMediaProvider} from "../shared/mediaDesktop.js";
import type {MediaJob} from "../shared/providerMedia.js";

const origin="http://127.0.0.1:8000";
const provider:LocalMediaProvider={id:"local",name:"Fixture",baseUrl:origin+"/v1",model:"test-model",authMode:"none",hasCredential:false};
const options:MediaBatchOptions={providerId:provider.id,operation:"image.generate",model:"test-model",aspectRatio:"16:9",duration:6,
 asyncImages:false,videoContent:false,idempotencyKey:false,rawPrompts:"first\nsecond",splitMode:"lines",repeatCount:2};
function nativeMock(){
 const jobs:MediaJob[]=[],calls:string[]=[],submissions:DesktopMediaSubmit[]=[];
 let counter=0,cancel=false,limited=false;
 const api:Pick<DesktopMediaApi,"list"|"createDraft"|"submit">={
  list:async()=>{calls.push("list");return jobs.map(j=>({...j}));},
  createDraft:async input=>{
   calls.push("create");const j:MediaJob={id:"job-"+(++counter),providerId:input.providerId,providerOrigin:origin,operation:input.operation,state:"draft",createdAtMs:counter};
   jobs.push(j);return {...j};
  },
  submit:async input=>{
   calls.push("submit");submissions.push(input);
   if(cancel)throw Error("native cancelled");
   const j=jobs.find(j=>j.id===input.id)!;
   if(limited){j.state="uncertain";return {job:{...j},status:429,error:"http"};}
   j.state="queued";j.remoteId="remote";return {job:{...j},status:200};
  },
 };
 return {jobs,calls,submissions,api,setCancel(){cancel=true;},setLimited(){limited=true;}};
}
const ready=()=>true;
const providers=()=>[provider];
function complete(j:MediaJob){j.state="succeeded";j.resultPath="/v1/media/result.png";}

test("batch planning reuses line, paragraph and repeat semantics with strict cap and no side effects",()=>{
 const a=prepareMediaBatch(options,[provider]);assert.deepEqual(a.rows.map(r=>r.prompt),["first","second"]);
 assert.equal(a.origin,origin);assert.equal(a.rows[0].phase,"pending");
 const b=prepareMediaBatch({...options,splitMode:"paragraphs",rawPrompts:"a\nb\n\nc"},[provider]);
 assert.deepEqual(b.rows.map(r=>r.prompt),["a\nb","c"]);
 const c=prepareMediaBatch({...options,splitMode:"repeat",rawPrompts:"single",repeatCount:20},[provider]);assert.equal(c.rows.length,20);
 for(const input of [{...options,repeatCount:21,splitMode:"repeat" as const},
  {...options,rawPrompts:Array.from({length:21},(_,i)=>String(i)).join("\n")},
  {...options,model:"bad\u0000model"},{...options,rawPrompts:"x".repeat(16385)},
  {...options,operation:"video.generate" as const,duration:99}])assert.throws(()=>prepareMediaBatch(input,[provider]));
 assert.throws(()=>prepareMediaBatch(options,[{...provider,baseUrl:"https://external.example"}]));
 assert.throws(()=>prepareMediaBatch(options,[provider,provider]));
});
test("one explicit draft and submit; next item waits for prior authoritative success",async()=>{
 const a=prepareMediaBatch(options,[provider]),m=nativeMock();
 assert.deepEqual(m.calls,[]);
 const first=await submitNextMediaBatch(a,m.api,providers,ready);
 assert.equal(first.kind,"submitted");assert.deepEqual(m.calls,["list","create","submit"]);
 assert.equal(a.rows[0].prompt,"");assert.equal(a.rows[1].prompt,"second");
 assert.equal(m.submissions[0].prompt,"first");assert.equal(m.submissions[0].id,"job-1");
 assert.equal("baseUrl" in m.submissions[0],false);assert.equal("apiKey" in m.submissions[0],false);
 assert.equal(batchReadiness(a,m.jobs,[provider]),"wait");
 assert.deepEqual(await submitNextMediaBatch(a,m.api,providers,ready),{kind:"blocked",reason:"wait"});
 assert.equal(m.calls.filter(x=>x==="submit").length,1);
 complete(m.jobs[0]);assert.equal(batchReadiness(a,m.jobs,[provider]),"ready");
 assert.equal((await submitNextMediaBatch(a,m.api,providers,ready)).kind,"submitted");
 assert.equal(m.calls.filter(x=>x==="submit").length,2);
 assert.equal(m.submissions[1].prompt,"second");
 assert.equal(batchReadiness(a,m.jobs,[provider]),"finished");
});
test("concurrent clicks cannot create or POST twice",async()=>{
 const a=prepareMediaBatch(options,[provider]),m=nativeMock();
 const first=submitNextMediaBatch(a,m.api,providers,ready);
 const second=await submitNextMediaBatch(a,m.api,providers,ready);
 assert.deepEqual(second,{kind:"blocked",reason:"busy"});await first;
 assert.equal(m.calls.filter(x=>x==="create").length,1);
 assert.equal(m.calls.filter(x=>x==="submit").length,1);
});
test("native cancellation and 429 hold remainder without replay or account switch",async()=>{
 for(const mode of ["cancel","429"]){
  const a=prepareMediaBatch(options,[provider]),m=nativeMock();
  if(mode==="cancel")m.setCancel();else m.setLimited();
  assert.equal((await submitNextMediaBatch(a,m.api,providers,ready)).kind,"review");
  assert.equal(a.held,true);assert.equal(a.rows[0].phase,"review");assert.equal(a.rows[0].prompt,"");
  assert.deepEqual(await submitNextMediaBatch(a,m.api,providers,ready),{kind:"blocked",reason:"held"});
  assert.equal(m.calls.filter(x=>x==="create").length,1);assert.equal(m.calls.filter(x=>x==="submit").length,1);
 }
});
test("closed view and changed provider binding stop before submit",async()=>{
 const a=prepareMediaBatch(options,[provider]),m=nativeMock();
 assert.deepEqual(await submitNextMediaBatch(a,m.api,providers,()=>false),{kind:"blocked",reason:"closed"});
 assert.equal(m.calls.includes("create"),false);
 let view=true;
 const create=m.api.createDraft;
 m.api.createDraft=async input=>{const j=await create(input);view=false;return j;};
 assert.equal((await submitNextMediaBatch(a,m.api,providers,()=>view)).kind,"review");
 assert.equal(m.calls.includes("submit"),false);assert.equal(a.rows[0].jobId,"job-1");
 const b=prepareMediaBatch(options,[provider]),n=nativeMock();
 assert.deepEqual(await submitNextMediaBatch(b,n.api,()=>[{...provider,baseUrl:"http://127.0.0.1:9999"}],ready),{kind:"blocked",reason:"provider"});
 assert.equal(n.calls.includes("create"),false);
});
test("missing authoritative job, failed prior job and provider rate-limit wait block next creation",async()=>{
 const a=prepareMediaBatch(options,[provider]),m=nativeMock();await submitNextMediaBatch(a,m.api,providers,ready);
 assert.equal(batchReadiness(a,[],[provider]),"reconcile");
 m.jobs[0].state="failed";assert.equal(batchReadiness(a,m.jobs,[provider]),"reconcile");
 complete(m.jobs[0]);
 m.jobs.push({...m.jobs[0],id:"rate",state:"running",pollError:"rate_limit",pollNotBeforeMs:10000});
 assert.equal(batchReadiness(a,m.jobs,[provider],1000),"rate_limit");
 assert.equal(batchReadiness(a,m.jobs,[provider],20000),"ready");
});
test("gallery emits only complete safe native metadata, filters duplicate IDs and marks unavailable binding",()=>{
 const a:MediaJob={id:"a",providerId:"local",providerOrigin:origin,operation:"image.generate",model:"safe-model",state:"succeeded",createdAtMs:1,resultPath:"/v1/media/a.png"};
 const b:MediaJob={...a,id:"b",operation:"video.generate",createdAtMs:2,remoteId:"r",resultPath:undefined,contentPath:"/v1/videos/r/content"};
 const c={...a,id:"c",providerOrigin:"http://127.0.0.1:9999"};
 const items=collectNativeMediaGallery([a,b,c,{...a,id:"bad",resultPath:"https://external.example/x"},
  {...a,id:"pending",state:"queued"},{...a,id:"dupe"},{...a,id:"dupe"}] as MediaJob[],[provider]);
 assert.deepEqual(items.map(x=>[x.id,x.kind,x.available]),[["b","video",true],["a","image",true],["c","image",false]]);
 for(const entry of items)assert.deepEqual(Object.keys(entry).sort(),["available","createdAtMs","id","kind","model","operation","providerId"]);
});
