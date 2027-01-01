/** Real headless Chromium DOM smoke for the panel, with injected mock IPC.
 * Never runs the native provider transport, visits an external site, or clicks
 * an operating-system consent dialog. Uses installed runner Chrome only.
 */
import {build} from "esbuild";
import {createServer} from "node:http";
import {mkdtemp,readFile,writeFile,rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {spawn,spawnSync} from "node:child_process";
import assert from "node:assert/strict";

const browser=[process.env.CHROME_BIN,"google-chrome","google-chrome-stable","chromium"].filter(Boolean)
  .find(path=>spawnSync(path,["--version"],{stdio:"ignore"}).status===0);
if(!browser)throw Error("no installed Chrome/Chromium binary");
const dir=await mkdtemp(join(tmpdir(),"muse-media-browser-"));
const html=`<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8"><title>Media panel browser smoke</title><link rel="stylesheet" href="/styles.css"><style>body{padding:20px}.test-shell{max-width:1100px;margin:auto}</style></head>
<body><div class="test-shell" id="panel"></div><script type="module" src="/smoke.js"></script></body></html>`;
const harness=String.raw`
import {createMediaPanel} from "./panel.js";
import {createMediaPipelinePanel} from "./pipeline.js";
const calls=[];let jobs=[],n=0,cancel=false;
const origin="http://127.0.0.1:8000";
const counts=(attempts,ok,errors,unconfirmed,rateLimited,elapsedMs,receivedBytes=0)=>({attempts,validated2xx:ok,httpErrors:errors,unconfirmed,rateLimited,elapsedMs,receivedBytes});
const day=Math.floor(Date.now()/86400000)*86400000;
const usageFixture={available:true,updatedAtMs:Date.now(),droppedEvents:0,rows:[
 {dayStartMs:day,providerId:"fixture-provider",model:"fixture-model",operation:"image.generate",generation:counts(2,1,1,0,1,200),poll:counts(3,2,0,1,0,300),download:counts(1,1,0,0,0,50,69)},
 {dayStartMs:day-86400000,providerId:"fixture-provider",model:"fixture-model",operation:"video.generate",generation:counts(1,1,0,0,0,100),poll:counts(0,0,0,0,0,0),download:counts(0,0,0,0,0,0)}
]};
const api={
 usage:async()=>{calls.push(["usage"]);return usageFixture;},
 list:async()=>{calls.push(["list"]);return jobs.slice();},
 get:async id=>jobs.find(j=>j.id===id),
 createDraft:async input=>{calls.push(["create",input]);const job={id:"fixture-"+(++n),providerId:input.providerId,operation:input.operation,state:"draft",createdAtMs:1735689600000+n,providerOrigin:origin};jobs.unshift(job);return job;},
 submit:async input=>{calls.push(["submit",input]);if(cancel)throw Error("mock consent cancelled");const job=jobs.find(j=>j.id===input.id);Object.assign(job,{state:"queued",remoteId:"remote-"+n,pollPath:job.operation.startsWith("video.")?"/v1/videos/remote-"+n:"/v1/images/tasks/remote-"+n});return {job:{...job},status:200};},
 poll:async id=>{calls.push(["poll",id]);const job=jobs.find(j=>j.id===id);Object.assign(job,{state:"succeeded",resultPath:"/v1/media/fixture.png"});delete job.autoPoll;return {job:{...job},status:200};},
 autoStart:async id=>{calls.push(["autoStart",id]);const job=jobs.find(j=>j.id===id);job.autoPoll=true;return {...job};},
 autoStop:async id=>{calls.push(["autoStop",id]);const job=jobs.find(j=>j.id===id);delete job.autoPoll;return {...job};},
 pollDue:async()=>{calls.push(["tick"]);const job=jobs.find(j=>j.autoPoll&&["queued","running"].includes(j.state)&&(j.pollNotBeforeMs||0)<=Date.now());if(!job)return null;calls.push(["autoGet",job.id]);job.state="succeeded";job.resultPath="/v1/media/fixture.png";delete job.autoPoll;return {job:{...job},status:200};},
 pause:async id=>{calls.push(["pause",id]);const job=jobs.find(j=>j.id===id);job.state="polling_stopped";job.resumedState="queued";return {...job};},
 resume:async id=>{calls.push(["resume",id]);const job=jobs.find(j=>j.id===id);job.state="queued";delete job.resumedState;return {...job};},
 save:async id=>{calls.push(["save",id]);return {action:"saved",mime:"image/png",byteCount:9};},
 preview:async id=>{calls.push(["preview",id]);return {action:"previewed",mime:"image/png",byteCount:9};},
 clearPreviewCache:async()=>{calls.push(["clear"]);return {removed:1,remaining:0};}
};
const check=(v,m)=>{if(!v)throw Error(m);};
const wait=ms=>new Promise(r=>setTimeout(r,ms));
const until=async(test,message)=>{const end=performance.now()+5000;while(!test()){if(performance.now()>end)throw Error(message);await wait(15);}};
const buttons=()=>[...document.querySelectorAll("button")];
const byBtn=t=>buttons().find(x=>x.textContent===t);
const choose=(s,value)=>{s.value=value;s.dispatchEvent(new Event("change",{bubbles:true}));};
const prompt=(value)=>{const el=document.querySelector("textarea");el.value=value;el.dispatchEvent(new Event("input",{bubbles:true}));};
function reference(){
 const picker=document.querySelector('input[type="file"]');
 const dt=new DataTransfer();
 dt.items.add(new File([new Uint8Array([137,80,78,71,13,10,26,10,0])],"private.png",{type:"image/png"}));
 picker.files=dt.files;
 picker.dispatchEvent(new Event("change",{bubbles:true}));
}
const choice=op=>choose([...document.querySelectorAll("select")][1],op);
const idle=()=>until(()=>byBtn("建立任務並確認生成")&&!byBtn("建立任務並確認生成").disabled,"panel remained busy");
const click=async text=>{const b=byBtn(text);check(b&&!b.disabled,"button not ready: "+text);b.click();await idle();};
const submit=()=>click("建立任務並確認生成");
const last=(kind)=>calls.filter(x=>x[0]===kind).at(-1)?.[1];
try{
 const panel=createMediaPanel(api);
 panel.mount(document.getElementById("panel"),[
  {id:"fixture-provider",name:"本機模擬",baseUrl:origin+"/v1",model:"fixture-model",authMode:"none",hasCredential:false},
  {id:"external",name:"不允許的外部供應商",baseUrl:"https://external.example/v1",model:"fixture",authMode:"none",hasCredential:false}
 ],z=>z);
 await idle();
 check(calls.length===2&&calls[0][0]==="list"&&calls[1][0]==="usage","only metadata on mount");
 check(document.body.innerText.includes("媒體 API 用量（本機觀測）")&&document.body.innerText.includes("費用未知"),"usage labels");
 const period=[...document.querySelectorAll("select")].at(-1);choose(period,"1");
 const stat=[...document.querySelectorAll(".media-usage .media-field")].find(x=>x.innerText.includes("生成請求"));
 check(stat?.innerText.includes("2"),"daily period aggregation");
 check(document.querySelector("select").options.length===1,"external provider filtered");
 prompt("本機文生圖");await submit();
 check(last("create").operation==="image.generate"&&last("submit").prompt==="本機文生圖","image form values");
 check(!("apiKey" in last("submit"))&&!("baseUrl" in last("submit")),"no raw auth or URL");
 await panel.tick();check(!last("autoGet"),"no auto request by default");
 await click("允許自動查詢");check(last("autoStart")==="fixture-1"&&!last("autoGet"),"opt-in does not poll immediately");
 await click("暫停查詢");check(document.body.innerText.includes("已暫停查詢"),"pause state");
 await panel.tick();check(!last("autoGet"),"paused auto excluded");
 await click("恢復查詢");check(last("resume")==="fixture-1","resume");
 await click("關閉自動查詢");check(last("autoStop")==="fixture-1","turn off explicit");
 await panel.tick();check(!last("autoGet"),"disabled auto excluded");
 await click("允許自動查詢");
 await panel.tick();check(last("autoGet")==="fixture-1"&&document.body.innerText.includes("文生圖 · 成功"),"opted-in due poll completes");
 await click("系統預覽");
 check(last("preview")==="fixture-1"&&document.body.innerText.includes("已請求開啟系統媒體檢視器"),"preview result");
 await click("另存新檔");
 check(last("save")==="fixture-1"&&document.body.innerText.includes("已另存為新檔案"),"save result");
 await click("清除預覽暫存");
 check(calls.filter(x=>x[0]==="clear").length===1&&document.body.innerText.includes("已清除預覽暫存"),"clear explicit cache");
 choice("image.edit");prompt("本機圖生圖");reference();await submit();
 check(last("create").operation==="image.edit"&&last("submit").references[0].base64==="iVBORw0KGgoA","edit file input encodes bytes");
 check(!("name" in last("submit").references[0]),"no filename sent");
 await click("查詢一次");check(last("poll")==="fixture-2"&&document.body.innerText.includes("圖生圖 · 成功"),"manual poll still works");
 choice("video.generate");prompt("本機文生影片");await submit();
 check(last("create").operation==="video.generate"&&last("submit").duration===6,"video duration");
 choice("video.first_frame");prompt("本機首幀");reference();await submit();
 check(last("create").operation==="video.first_frame"&&last("submit").references.length===1,"first frame");
 const prior=calls.filter(x=>x[0]==="submit").length;
 cancel=true;choice("image.generate");prompt("取消測試");await submit();
 check(calls.filter(x=>x[0]==="submit").length===prior+1,"cancelled action not replayed");
 check(document.body.innerText.includes("操作未完成"),"cancellation reported");
 check(calls.filter(x=>x[0]==="create").length===5,"one draft per explicit action");
 panel.dispose();
 // Existing Pipeline API mode mounts this same panel. Its queue is local;
 // every actual generation remains a separately confirmed native operation.
 calls.length=0;jobs=[];n=0;cancel=false;
 const nativePipeline=createMediaPipelinePanel(api);
 const fixtureProvider={id:"fixture-provider",name:"本機模擬",baseUrl:origin+"/v1",model:"fixture-model",authMode:"none",hasCredential:false};
 const pipelineHost=document.getElementById("panel");
 nativePipeline.mount(pipelineHost,[fixtureProvider],z=>z);
 const pipeIdle=()=>until(()=>byBtn("重新整理 API 任務")&&!byBtn("重新整理 API 任務").disabled,"pipeline busy");
 const pipeClick=async text=>{const b=byBtn(text);check(b&&!b.disabled,"API pipeline button not ready: "+text);b.click();await pipeIdle();};
 await pipeIdle();
 check(calls.length===1&&calls[0][0]==="list","API gallery mount metadata only");
 prompt("batch first\nbatch second");
 await pipeClick("建立本機批次（不發送）");
 check(calls.length===1,"batch plan performs no IPC or network");
 await pipeClick("確認下一項生成");
 check(calls.filter(x=>x[0]==="create").length===1&&calls.filter(x=>x[0]==="submit").length===1,"one explicit approval attempt");
 check(last("submit").prompt==="batch first"&&byBtn("確認下一項生成").disabled,"wait for previous result");
 await pipeClick("查詢一次");
 check(!byBtn("確認下一項生成").disabled,"native success unlocks next item");
 check(document.body.innerText.includes("成品數：1"),"completed native gallery entry");
 check(!document.querySelector("img,video,a[href]")&&!document.body.innerText.includes("/v1/media/fixture.png"),"no eager remote URLs in gallery");
 await pipeClick("系統預覽");check(last("preview")==="fixture-1","gallery preview by local job ID");
 await pipeClick("另存新檔");check(last("save")==="fixture-1","gallery save by local job ID");
 nativePipeline.mount(pipelineHost,[{...fixtureProvider,baseUrl:"http://127.0.0.1:9999/v1"}],z=>z);
 check(byBtn("系統預覽").disabled&&byBtn("另存新檔").disabled&&byBtn("確認下一項生成").disabled,"changed provider disables actions");
 nativePipeline.mount(pipelineHost,[fixtureProvider],z=>z);
 cancel=true;await pipeClick("確認下一項生成");
 check(calls.filter(x=>x[0]==="submit").length===2&&byBtn("確認下一項生成").disabled&&document.body.innerText.includes("批次已停止"),"cancelled native consent holds remainder");
 await pipeClick("捨棄本機批次");
 check(calls.filter(x=>x[0]==="submit").length===2&&document.body.innerText.includes("成品數：1"),"discard local plan preserves native gallery and no replay");
 document.body.dataset.test="PASS";
 document.body.dataset.cases="4-media-operations-usage-period-opt-in-scheduler-pause-resume-poll-cancel-save-preview-cache-api-pipeline-gallery";
}catch(e){document.body.dataset.test="FAIL";document.body.dataset.error=String(e);}
await fetch("/report",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({test:document.body.dataset.test,cases:document.body.dataset.cases,error:document.body.dataset.error})});
`;
let server,proc;
try{
 await build({entryPoints:["src/renderer/media-panel.ts"],outfile:join(dir,"panel.js"),bundle:true,format:"esm",platform:"browser",target:"chrome120",logLevel:"error"});
 await build({entryPoints:["src/renderer/media-pipeline-panel.ts"],outfile:join(dir,"pipeline.js"),bundle:true,format:"esm",platform:"browser",target:"chrome120",logLevel:"error"});
 await writeFile(join(dir,"index.html"),html);await writeFile(join(dir,"smoke.js"),harness);
 const css=await readFile("src/renderer/styles.css");await writeFile(join(dir,"styles.css"),css);
 const routes=new Map([["/","index.html"],["/panel.js","panel.js"],["/pipeline.js","pipeline.js"],["/smoke.js","smoke.js"],["/styles.css","styles.css"]]);
 let reportResolve,reportReject;
 const report=new Promise((resolve,reject)=>{reportResolve=resolve;reportReject=reject;});
 server=createServer(async(req,res)=>{
  if(req.url==="/report"&&req.method==="POST"){
   let body="";for await(const chunk of req){body+=chunk;if(body.length>2048){res.writeHead(413);res.end();reportReject(Error("oversized browser report"));return;}}
   try{const value=JSON.parse(body);res.writeHead(200);res.end("ok");reportResolve(value);}
   catch{res.writeHead(400);res.end();reportReject(Error("invalid browser report"));}
   return;
  }
  const path=routes.get(req.url||"");
  if(!path){res.writeHead(404);res.end();return;}
  try{res.setHeader("Content-Type",path.endsWith(".js")?"text/javascript":path.endsWith(".css")?"text/css":"text/html; charset=utf-8");res.end(await readFile(join(dir,path)));}
  catch{res.writeHead(500);res.end();}
 });
 await new Promise((resolve,reject)=>{server.once("error",reject);server.listen(0,"127.0.0.1",resolve);});
 const port=server.address().port;
 const argv=["--headless","--no-sandbox","--disable-gpu","--disable-dev-shm-usage","--disable-background-networking","--disable-component-update","--disable-sync","--no-first-run","--no-default-browser-check","--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1","--user-data-dir="+join(dir,"profile"),"http://127.0.0.1:"+port+"/"];
 proc=spawn(browser,argv,{stdio:["ignore","ignore","pipe"]});
 let err="";proc.stderr.on("data",x=>{err=(err+x).slice(-4000);});
 let timer;
 try{
  const result=await Promise.race([report,new Promise((_,reject)=>{
    proc.once("error",reject);proc.once("close",code=>reject(Error("Chrome exited before report: "+code+" "+err)));
    timer=setTimeout(()=>reject(Error("Browser report timed out: "+err)),45000);
  })]);
  assert.equal(result.test,"PASS",result.error||"browser smoke did not pass");
  assert.equal(result.cases,"4-media-operations-usage-period-opt-in-scheduler-pause-resume-poll-cancel-save-preview-cache-api-pipeline-gallery");
 }finally{clearTimeout(timer);}
 console.log("PASS Chromium real DOM: four operations, reference picker, pause/resume/poll, cancelled mock consent, save/preview/cache actions, usage period, opt-in scheduler, API batch and native gallery; no automatic submission");
}finally{
 if(proc&&proc.exitCode===null&&proc.signalCode===null){const closed=new Promise(resolve=>proc.once("close",resolve));proc.kill("SIGKILL");await closed;}
 if(server){server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
 await rm(dir,{force:true,recursive:true});
}
