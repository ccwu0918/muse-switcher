import type { MediaJob, MediaOperation, MediaState } from "../shared/providerMedia";
import {eligibleLocalMediaProvider,localMediaOrigin,isVideoOperation,validateMediaComposition,encodeMediaReferences,MEDIA_RATIOS,
  summarizeMediaUsage,combineMediaUsage,type MediaUsageSnapshot,type MediaUsagePeriod,
  type LocalMediaProvider,type DesktopMediaApi,type DesktopMediaOutcome,type DesktopMediaFileOutcome} from "../shared/mediaDesktop";

type Bi=(zh:string,en:string)=>string;
const ops:MediaOperation[]=["image.generate","image.edit","video.generate","video.first_frame"];
const opLabels:Record<MediaOperation,[string,string]>={"image.generate":["文生圖","Text to image"],"image.edit":["圖生圖","Image editing"],"video.generate":["文生影片","Text to video"],"video.first_frame":["首幀圖生影片","First-frame video"]};
const stateLabels:Record<MediaState,[string,string]>={draft:["草稿","Draft"],submitting:["提交中／待確認","Submitting / reconcile"],queued:["排隊中","Queued"],running:["執行中","Running"],succeeded:["成功","Succeeded"],failed:["失敗","Failed"],uncertain:["結果未確定","Uncertain"],polling_stopped:["已暫停查詢","Polling paused"]};

export function createMediaPanel(api:DesktopMediaApi) {
  let host:HTMLElement|null=null,providers:LocalMediaProvider[]=[],bi:Bi=(z)=>z;
  let jobs:MediaJob[]=[],loaded=false,busy=false,message="",isError=false;
  let providerId="",operation:MediaOperation="image.generate",model="",prompt="",ratio="16:9",duration=6,files:File[]=[];
  let asyncImages=false,videoContent=false,idempotencyKey=false;
  let schedulerBusy=false;
  let usage:MediaUsageSnapshot|null=null,usagePeriod:MediaUsagePeriod=7;
  let usageReadFailed=false;
  const deadline=(j:MediaJob)=>Number.isSafeInteger(j.pollNotBeforeMs)&&j.pollNotBeforeMs!>0?j.pollNotBeforeMs!:0;
  const waitUntil=(j:MediaJob)=>Math.max(deadline(j),...jobs.filter(v=>v.providerId===j.providerId&&v.providerOrigin===j.providerOrigin&&
    (v.pollError==="rate_limit"||v.pollError==="retry_after_unrecognized")).map(deadline));
  async function tick(){
    if(schedulerBusy||busy)return;
    schedulerBusy=true;
    try {
      const result=await api.pollDue();
      // Refresh authoritative state after a background result, never resubmit.
      if(result&&!busy){const fresh=await api.list();await reloadUsage();if(!busy){jobs=fresh;loaded=true;paint();}}
    }catch{/* manager refuses inaccessible/locked jobs; no automatic POST, no sensitive error data */}
    finally{schedulerBusy=false;}
  }
  // Lives with the desktop manager renderer, not only the mounted media tab.
  // No automatic network I/O for any job without persisted native consent.
  const timer=setInterval(()=>{
    if(!busy&&host?.isConnected){
      for(const el of host.querySelectorAll<HTMLButtonElement>("button[data-poll-until]")){
        const due=Number(el.dataset.pollUntil);
        if(due>0&&Date.now()>=due){el.disabled=false;el.textContent=label("查詢一次","Poll once");delete el.dataset.pollUntil;}
      }
    }
    void tick();
  },15000);
  const el=<K extends keyof HTMLElementTagNameMap>(tag:K,text?:string,cls?:string):HTMLElementTagNameMap[K]=>{
    const node=document.createElement(tag);if(text!==undefined)node.textContent=text;if(cls)node.className=cls;return node;
  };
  const label=(zh:string,en:string)=>bi(zh,en);
  const button=(text:string,fn:()=>void,disabled=false,primary=false)=>{
    const b=el("button",text,"btn sm"+(primary?" primary":""));b.type="button";b.disabled=busy||disabled;b.onclick=fn;return b;
  };
  function updateJob(job:MediaJob){jobs=[job,...jobs.filter(x=>x.id!==job.id)].sort((a,b)=>b.createdAtMs-a.createdAtMs||a.id.localeCompare(b.id));}
  function outcome(r:DesktopMediaOutcome) {
    updateJob(r.job);
    isError=Boolean(r.error)||r.job.state==="uncertain"||r.job.state==="failed";
    message=label(...stateLabels[r.job.state])+(r.status!=null?" · HTTP "+r.status:"")+(r.retryAfterSeconds!=null?" · Retry-After "+r.retryAfterSeconds+"s":"");
  }
  async function reloadUsage(){
    try{usage=await api.usage();usageReadFailed=false;}catch{usageReadFailed=true;}
  }
  async function reload(){jobs=await api.list();loaded=true;}
  async function action(fn:()=>Promise<void>,reloadOnError=false,errorMessage?:string){
    if(busy)return;
    busy=true;message="";isError=false;paint();
    try {await fn();}
    catch {
      isError=true;message=errorMessage??label("操作未完成，請重新整理任務紀錄；若曾提交，請勿自動重送。","Action not completed. Refresh the job records; never automatically repeat a submission.");
      if(reloadOnError){try{await reload();}catch{/* preserve the prior metadata */}}
    }finally{await reloadUsage();busy=false;paint();}
  }
  function resultOutcome(r:DesktopMediaFileOutcome) {
    const size=Number.isSafeInteger(r.byteCount)&&r.byteCount>=0?" · "+(r.byteCount/(1024*1024)).toFixed(2)+" MiB":"";
    isError=r.action==="preview_failed";
    switch(r.action){
      case "saved":message=label("已另存為新檔案。","Saved as a new file.")+size;break;
      case "previewed":message=label("已請求開啟系統媒體檢視器。","Requested opening in the system media viewer.")+size;break;
      case "cancelled":message=label("已取消另存，未寫入檔案。","Save cancelled; no file written.");break;
      case "preview_failed":message=label("未能啟動系統檢視器，暫存檔仍保留。可清除暫存或另存。","System viewer could not be started; cached file remains. Clear cache or save separately.");break;
    }
  }
  function fileAction(job:MediaJob,preview:boolean){
    if(busy||job.state!=="succeeded")return;
    const p=providers.find(p=>p.id===job.providerId&&eligibleLocalMediaProvider(p)&&localMediaOrigin(p.baseUrl)===job.providerOrigin);
    if(!p){isError=true;message=label("原供應商已變更或無法使用。","Original provider changed or unavailable.");paint();return;}
    void action(async()=>resultOutcome(await (preview?api.preview(job.id):api.save(job.id))),false,
      label("結果操作未完成：請檢查本機供應商、檔案格式、暫存容量，或選擇未存在的另存檔名。","Result action incomplete. Check local provider, file format, preview cache capacity, or choose a new save filename."));
  }
  function clearCache(){
    void action(async()=>{
      const r=await api.clearPreviewCache();
      isError=r.remaining>0;
      message=label("已清除預覽暫存","Preview cache cleared")+": "+r.removed+" · "+label("未移除","Remaining")+": "+r.remaining;
    },false,label("未能清除預覽暫存；請關閉檢視器後重試。","Could not clear preview cache; close the viewer and retry."));
  }
  function submit(){
    if(busy)return;
    const p=providers.find(p=>p.id===providerId&&eligibleLocalMediaProvider(p));
    if(!p)return;
    try{validateMediaComposition(operation,model,prompt,ratio,duration,files);}
    catch{isError=true;message=label("請檢查模型、提示詞、長寬比、秒數及圖片數量／大小。","Check model, prompt, ratio, duration and image count/size.");paint();return;}
    // Freeze the intentional action. A failed response is never retried.
    const captured={providerId:p.id,operation,model,prompt,aspectRatio:ratio,duration:isVideoOperation(operation)?duration:undefined,
      references:files.slice(),asyncImages:!isVideoOperation(operation)&&asyncImages,videoContent:isVideoOperation(operation)&&videoContent,idempotencyKey};
    void action(async()=>{
      const references=await encodeMediaReferences(captured.references);
      const draft=await api.createDraft({providerId:captured.providerId,operation:captured.operation});
      updateJob(draft);
      outcome(await api.submit({id:draft.id,model:captured.model,prompt:captured.prompt,aspectRatio:captured.aspectRatio,duration:captured.duration,
        references,asyncImages:captured.asyncImages,videoContent:captured.videoContent,idempotencyKey:captured.idempotencyKey}));
      prompt="";files=[];
    },true);
  }
  function selectField<T extends string>(caption:string,values:readonly {value:T;text:string}[],value:T,onChange:(v:T)=>void){
    const box=el("label",undefined,"media-field");box.append(el("span",caption));
    const sel=el("select");sel.disabled=busy;
    for(const v of values){const option=el("option",v.text);option.value=v.value;sel.append(option);}
    sel.value=value;sel.onchange=()=>onChange(sel.value as T);box.append(sel);return box;
  }
  function inputField(caption:string,value:string,onChange:(v:string)=>void,multiline=false){
    const box=el("label",undefined,"media-field"),input=multiline?el("textarea"):el("input");
    box.append(el("span",caption));input.value=value;input.disabled=busy;
    if(input instanceof HTMLTextAreaElement)input.rows=4;
    input.oninput=()=>onChange(input.value);box.append(input);return box;
  }
  function check(caption:string,value:boolean,onChange:(v:boolean)=>void){
    const box=el("label",undefined,"media-check"),input=el("input");input.type="checkbox";input.checked=value;input.disabled=busy;input.onchange=()=>onChange(input.checked);box.append(input,el("span",caption));return box;
  }
  function usageSection(){
    const section=el("section",undefined,"media-usage");
    section.append(el("h3",label("媒體 API 用量（本機觀測）","Media API usage (locally observed)")));
    section.append(el("p",label("依 UTC 日期統計。生成、狀態查詢、下載分開計量；非供應商帳單或生成張數。費用未知。","UTC dates. Separate generation, status checks and downloads; not provider bills or asset counts. Cost unknown."),"hint-text"));
    if(usageReadFailed||usage?.available===false)section.append(el("p",label("用量帳本讀取或寫入異常；統計可能不完整。","Usage ledger unavailable; counts may be incomplete."),"media-status media-error"));
    if(!usage){section.append(el("p",label("尚未載入用量資料","Usage not loaded"),"hint-text"));return section;}
    if(usage.droppedEvents>0)section.append(el("p",label("因容量或驗證限制未納入的觀測數：","Observations not recorded due to capacity or validation: ")+usage.droppedEvents,"hint-text"));
    const choices=[{value:"1",text:label("今天（UTC）","Today (UTC)")},{value:"7",text:label("最近 7 天","Last 7 days")},{value:"30",text:label("最近 30 天","Last 30 days")}] as const;
    section.append(selectField(label("統計期間","Period"),choices,String(usagePeriod) as "1"|"7"|"30",v=>{usagePeriod=Number(v) as MediaUsagePeriod;paint();}));
    const report=summarizeMediaUsage(usage,usagePeriod,Date.now()),total=combineMediaUsage(report.totals);
    const summary=el("div",undefined,"media-form-grid");
    for(const [name,value] of [
      [label("生成請求","Generation requests"),report.totals.generation.attempts],
      [label("狀態查詢","Status checks"),report.totals.poll.attempts],
      [label("結果下載","Result downloads"),report.totals.download.attempts],
      [label("限流回應","Rate-limited responses"),total.rateLimited],
      [label("已接收 2xx","Accepted 2xx"),total.validated2xx],
      [label("非 2xx／未確認","Non-2xx / unconfirmed"),total.httpErrors+total.unconfirmed],
      [label("平均請求耗時","Average request latency"),total.attempts?Math.round(total.elapsedMs/total.attempts)+" ms":"—"],
      [label("收到的媒體資料","Received media bytes"),(report.totals.download.receivedBytes/(1024*1024)).toFixed(2)+" MiB"]
    ] as const){const box=el("div",undefined,"media-field");box.append(el("span",name,"hint-text"),el("strong",String(value)));summary.append(box);}
    section.append(summary);
    const retained=jobs.filter(j=>j.state==="succeeded").length;
    section.append(el("p",label("本機保留的成功任務（不受期間篩選）：","Succeeded jobs retained locally (all retained): ")+retained,"hint-text"));
    const details=el("details"),title=el("summary",label("供應商／模型／操作明細","Provider / model / operation details"));
    details.append(title);
    for(const g of report.groups.slice(0,30)){
      const c=combineMediaUsage(g),row=el("div",undefined,"media-job-row");
      const info=el("div",undefined,"media-job-info");
      info.append(el("strong",g.providerId+" · "+(g.model??label("未知模型","Unknown model"))+" · "+label(...opLabels[g.operation])),
        el("div",label("生成／查詢／下載：","Generation / poll / download: ")+[g.generation.attempts,g.poll.attempts,g.download.attempts].join(" / ")+" · "+label("限流：","429: ")+c.rateLimited+" · "+label("2xx：","2xx: ")+c.validated2xx+"/"+c.attempts,"hint-text"));
      row.append(info);details.append(row);
    }
    if(report.groups.length>30)details.append(el("p",label("僅顯示前 30 組（總計包含所有組）。","Showing first 30 groups (totals include all groups)."),"hint-text"));
    if(!report.groups.length)details.append(el("p",label("本期間尚無資料","No observations in this period"),"hint-text"));
    section.append(details);
    const days=el("details");days.append(el("summary",label("逐日趨勢（UTC）","Daily trend (UTC)")));
    for(const d of report.daily){const total=combineMediaUsage(d);days.append(el("p",new Date(d.dayStartMs).toISOString().slice(0,10)+" · "+label("生成／查詢／下載：","Generation / poll / download: ")+[d.generation.attempts,d.poll.attempts,d.download.attempts].join(" / ")+" · "+label("限流：","429: ")+total.rateLimited,"hint-text"));}
    section.append(days);return section;
  }
  function paint(){
    if(!host?.isConnected)return;
    const p=providers.filter(eligibleLocalMediaProvider);
    if(!p.some(x=>x.id===providerId)){providerId=p[0]?.id||"";model=p[0]?.model||"";asyncImages=false;videoContent=false;idempotencyKey=false;}
    const panel=el("div",undefined,"card media-workspace");
    panel.append(el("h2",label("多媒體任務 · 本機測試","Media jobs · Local preview")),
      el("p",label("僅限現有數字 loopback HTTP 供應商；每次生成須通過原生確認。本機閘道可能轉送至外部服務。","Existing numeric HTTP loopback providers only. Native confirmation for each generation. A local gateway may forward to external services."),"hint-text"));
    if(!p.length){
      panel.append(el("p",label("請先於 Muse Code 新增本機供應商，例如 http://127.0.0.1:8000/v1，並明確選擇無鑑權或設定 Bearer Key。不會自動發送測試請求。","Add a local provider in Muse Code, e.g. http://127.0.0.1:8000/v1, with explicit no-auth or Bearer key. No automatic test request."),"hint-text"));
    }else{
      const grid=el("div",undefined,"media-form-grid");
      grid.append(selectField(label("供應商","Provider"),p.map(x=>({value:x.id,text:x.name+" · "+localMediaOrigin(x.baseUrl)})),providerId,v=>{providerId=v;model=p.find(x=>x.id===v)?.model||"";asyncImages=false;videoContent=false;idempotencyKey=false;paint();}),
        selectField(label("操作","Operation"),ops.map(v=>({value:v,text:label(...opLabels[v])})),operation,v=>{operation=v;files=[];asyncImages=false;videoContent=false;idempotencyKey=false;paint();}),
        inputField(label("模型","Model"),model,v=>model=v),
        selectField(label("長寬比","Aspect ratio"),MEDIA_RATIOS.map(v=>({value:v,text:v})),ratio as typeof MEDIA_RATIOS[number],v=>ratio=v));
      if(isVideoOperation(operation))grid.append(inputField(label("影片秒數（4–30）","Video seconds (4–30)"),String(duration),v=>duration=Number(v)));
      panel.append(grid,inputField(label("提示詞","Prompt"),prompt,v=>prompt=v,true));
      if(operation==="image.edit"||operation==="video.first_frame"){
        const field=el("label",undefined,"media-field"),picker=el("input");picker.type="file";picker.accept="image/png,image/jpeg,image/webp";picker.multiple=operation==="image.edit";picker.disabled=busy;
        field.append(el("span",label("參考圖片（每張 8 MiB；合計 16 MiB）","Reference images (8 MiB each; 16 MiB total)")),picker);
        picker.onchange=()=>{files=Array.from(picker.files||[]);paint();};
        if(files.length){field.append(el("span",files.map(f=>f.name).join(", "),"hint-text"),button(label("清除圖片","Clear images"),()=>{files=[];paint();}));}
        panel.append(field);
      }
      const checks=el("div",undefined,"media-choices");
      checks.append(isVideoOperation(operation)?check(label("供應商支援影片 content 端點","Provider supports video content endpoint"),videoContent,v=>videoContent=v):
        check(label("供應商支援非同步圖片任務","Provider supports asynchronous image tasks"),asyncImages,v=>asyncImages=v),
        check(label("供應商支援 Idempotency-Key（不保證遠端去重）","Provider supports Idempotency-Key (remote deduplication not guaranteed)"),idempotencyKey,v=>idempotencyKey=v));
      panel.append(checks,button(label("建立任務並確認生成","Create job & confirm generation"),submit,false,true));
    }
    if(message){const status=el("p",message,isError?"media-status media-error":"media-status");status.setAttribute("role","status");panel.append(status);}
    panel.append(usageSection());
    const head=el("div",undefined,"row media-jobs-head");head.append(el("h3",label("本機任務紀錄","Local job records")),button(label("重新整理","Refresh"),()=>{void action(reload);}),button(label("清除預覽暫存","Clear preview cache"),clearCache));
    panel.append(head);
    if(!jobs.length)panel.append(el("p",loaded?label("尚無任務","No jobs yet"):label("尚未載入任務紀錄","Job records not loaded"),"hint-text"));
    const list=el("div",undefined,"media-jobs-list");
    for(const job of jobs){
      const card=el("div",undefined,"media-job-row"),info=el("div",undefined,"media-job-info");
      info.append(el("strong",label(...opLabels[job.operation])+" · "+label(...stateLabels[job.state])),
        el("div",job.providerId+" · "+new Date(job.createdAtMs).toLocaleString(),"hint-text"),el("div",job.id,"hint-text media-job-id"));
      if(job.state==="uncertain"||job.state==="submitting")info.append(el("div",label("禁止自動重送；請人工核對。","Never auto-resubmit; reconcile manually."),"hint-text"));
      const resultAvailable=job.state==="succeeded"&&Boolean(job.resultPath||job.contentPath)&&providers.some(p=>p.id===job.providerId&&eligibleLocalMediaProvider(p)&&localMediaOrigin(p.baseUrl)===job.providerOrigin);
      if(job.state==="succeeded")info.append(el("div",resultAvailable?
        label("預覽由系統檢視器開啟；清除預覽暫存不會刪除另存檔。","Preview opens in the system viewer. Clearing preview cache does not delete saved files."):
        label("原供應商不可用或已變更。","Original provider is unavailable or changed."),"hint-text"));
      const actions=el("div",undefined,"row media-job-actions");
      if(job.state==="queued"||job.state==="running"){
        const until=waitUntil(job),wait=Math.max(0,until-Date.now());
        info.append(el("div",job.autoPoll?label("已允許自動查詢（應用程式執行時）","Automatic checks enabled (while app is running)"):label("僅手動查詢","Manual checks only"),"hint-text"));
        if(wait>0)info.append(el("div",label("最早下次查詢：","Earliest next check: ")+new Date(until).toLocaleString(),"hint-text"));
        if(job.pollError){
          const errors={transport:["連線錯誤","Transport error"],rate_limit:["限流","Rate limited"],http:["HTTP 錯誤","HTTP error"],retry_after_unrecognized:["無法識別 Retry-After，已停止自動查詢","Unrecognized Retry-After; automatic checks stopped"]} as const;
          info.append(el("div",label("上次查詢狀態：","Last check status: ")+label(errors[job.pollError][0],errors[job.pollError][1])+(job.pollFailures? " · "+job.pollFailures:""),"hint-text"));
        }
        actions.append(button(job.autoPoll?label("關閉自動查詢","Turn off automatic checks"):label("允許自動查詢","Allow automatic checks"),()=>{
          void action(async()=>updateJob(await (job.autoPoll?api.autoStop(job.id):api.autoStart(job.id))),true);
        }));
        const pollButton=button(wait>0?label("等待下次查詢","Waiting for next check"):label("查詢一次","Poll once"),()=>{
          if(Date.now()<waitUntil(job))return;
          void action(async()=>outcome(await api.poll(job.id)),true);
        },wait>0);if(wait>0)pollButton.dataset.pollUntil=String(until);
        actions.append(pollButton,button(label("暫停查詢","Pause polling"),()=>{void action(async()=>{updateJob(await api.pause(job.id));});}));
      }else if(job.state==="polling_stopped"){
        actions.append(button(label("恢復查詢","Resume polling"),()=>{void action(async()=>{updateJob(await api.resume(job.id));});}));
        if(job.autoPoll)actions.append(button(label("關閉自動查詢","Turn off automatic checks"),()=>{void action(async()=>updateJob(await api.autoStop(job.id)),true);}));
      }
      else if(job.state==="succeeded")actions.append(
        button(label("系統預覽","System preview"),()=>fileAction(job,true),!resultAvailable),
        button(label("另存新檔","Save new file"),()=>fileAction(job,false),!resultAvailable));
      card.append(info,actions);list.append(card);
    }
    panel.append(list);host.replaceChildren(panel);
  }
  return {
    tick,
    dispose(){clearInterval(timer);},
    mount(container:HTMLElement,available:LocalMediaProvider[],translate:Bi) {
      host=container;providers=available;bi=translate;paint();
      // Only local metadata read, no provider probe or media request.
      if(!loaded&&!busy)void action(reload);
    }
  };
}
