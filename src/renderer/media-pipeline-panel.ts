import type { MediaJob } from "../shared/providerMedia";
import type { DesktopMediaApi, LocalMediaProvider } from "../shared/mediaDesktop";
import { eligibleLocalMediaProvider, MEDIA_RATIOS } from "../shared/mediaDesktop";
import { MAX_API_BATCH_ITEMS, prepareMediaBatch, batchReadiness, submitNextMediaBatch,
  collectNativeMediaGallery, jobForBatchRow, boundMediaProvider,
  type MediaBatch, type MediaBatchOptions, type BatchReadiness } from "../shared/mediaPipeline";

type Bi=(zh:string,en:string)=>string;
const statuses:Record<string,[string,string]>={
  draft:["草稿","Draft"],submitting:["提交中／待確認","Submitting / reconcile"],
  queued:["排隊中","Queued"],running:["執行中","Running"],succeeded:["完成","Succeeded"],
  failed:["失敗","Failed"],uncertain:["未確定","Uncertain"],polling_stopped:["已暫停查詢","Polling paused"],
};
const reasons:Record<BatchReadiness|"closed",[string,string]>={
  ready:["可確認下一項","Ready to confirm next item"],busy:["操作中","Busy"],
  held:["批次已停止：請核對原生任務紀錄，勿重送","Batch held: reconcile native records; do not replay"],
  finished:["本批次無待送項目；請查看任務狀態","No unsent items; review task states"],
  provider:["原供應商已變更或無法使用","Original provider changed or unavailable"],
  wait:["等待前一項完成；可手動查詢","Waiting for previous job; check status manually"],
  reconcile:["前一項未確認成功；請核對紀錄，勿重送","Previous result not confirmed; reconcile before any new plan"],
  rate_limit:["供應商仍在限流等待期","Provider rate-limit wait is active"],
  closed:["面板已關閉／切換，未繼續提交","Panel closed or changed; stopped before submission"],
};

/** UI for the existing Pipeline modal's API mode. No new native methods,
 * background dispatch, persistence of task prompts, or media URLs. */
export function createMediaPipelinePanel(api:DesktopMediaApi){
  let host:HTMLElement|null=null,providers:readonly LocalMediaProvider[]=[],bi:Bi=z=>z;
  let activeView=()=>true;
  let jobs:MediaJob[]=[],loaded=false,loading=false,busy=false,message="",error=false;
  let batch:MediaBatch|null=null,filter:"all"|"image"|"video"="all";
  let config:MediaBatchOptions={providerId:"",operation:"image.generate",model:"",aspectRatio:"16:9",duration:6,
    asyncImages:false,videoContent:false,idempotencyKey:false,rawPrompts:"",splitMode:"lines",repeatCount:3};
  const label=(z:string,e:string)=>bi(z,e);
  const visible=()=>Boolean(host?.isConnected)&&activeView();
  const el=<K extends keyof HTMLElementTagNameMap>(tag:K,text?:string,cls?:string):HTMLElementTagNameMap[K]=>{
    const v=document.createElement(tag);if(text!==undefined)v.textContent=text;if(cls)v.className=cls;return v;
  };
  function btn(text:string,fn:()=>void,disabled=false,primary=false){
    const b=el("button",text,"btn sm"+(primary?" primary":""));b.type="button";b.disabled=busy||loading||disabled;b.onclick=fn;return b;
  }
  function select<T extends string>(caption:string,choices:readonly {value:T;text:string}[],value:T,change:(v:T)=>void,disabled=false){
    const box=el("label",undefined,"media-field"),s=el("select");
    box.append(el("span",caption));for(const c of choices){const o=el("option",c.text);o.value=c.value;s.append(o);}
    s.value=value;s.disabled=busy||loading||disabled;s.onchange=()=>change(s.value as T);box.append(s);return box;
  }
  function input(caption:string,value:string,change:(s:string)=>void,disabled=false,multiline=false){
    const box=el("label",undefined,"media-field"),i=multiline?el("textarea"):el("input");
    box.append(el("span",caption));i.value=value;i.disabled=busy||loading||disabled;
    if(i instanceof HTMLTextAreaElement){i.rows=4;i.maxLength=128*1024;}
    i.oninput=()=>change(i.value);box.append(i);return box;
  }
  function check(caption:string,value:boolean,change:(v:boolean)=>void,disabled=false){
    const box=el("label",undefined,"media-check"),i=el("input");i.type="checkbox";i.checked=value;i.disabled=busy||loading||disabled;
    i.onchange=()=>change(i.checked);box.append(i,el("span",caption));return box;
  }
  function notice(z:string,e:string,bad=false){message=label(z,e);error=bad;}
  async function reload(){
    try{jobs=await api.list();loaded=true;}
    catch{loaded=false;throw Error("local metadata unavailable");}
  }
  async function action(fn:()=>Promise<void>){
    if(busy||loading||!visible())return;
    busy=true;message="";error=false;paint();
    try{await fn();}
    catch{notice("操作未完成，請重新整理本機紀錄；不要重送不確定的任務。","Action incomplete. Refresh local records; do not replay an uncertain job.",true);}
    finally{
      try{await reload();}catch{notice("本機紀錄讀取失敗，操作可能已完成；請先重新整理。","Could not read local records; action may have completed. Refresh first.",true);}
      busy=false;paint();
    }
  }
  function refresh(){
    if(loading||busy||!visible())return;
    loading=true;message="";error=false;paint();
    void reload().catch(()=>notice("無法載入本機任務紀錄。","Could not read local job records.",true)).finally(()=>{loading=false;paint();});
  }
  function prepare(){
    if(busy||batch||!visible())return;
    try{
      batch=prepareMediaBatch(config,providers);config.rawPrompts="";
      notice("本機批次已建立，尚未送出任何 API 請求。","Local plan prepared; no API request sent.");
    }catch{notice("請檢查供應商、模型、提示詞、長寬比或批次上限。","Check provider, model, prompts, ratio or batch limit.",true);}
    paint();
  }
  function dispatch(){
    if(!batch||!loaded)return;
    const b=batch;
    void action(async()=>{
      const result=await submitNextMediaBatch(b,api,()=>providers,visible);
      if(result.kind==="blocked"){notice(...reasons[result.reason],true);return;}
      if(result.kind==="review"){
        notice("批次已停止：原生確認取消、提交失敗或結果不明。請核對紀錄，勿重送。","Batch held: consent cancelled, submission failed or result uncertain. Reconcile; do not replay.",true);return;
      }
      notice("已取得原生任務狀態；沒有自動送出下一項。","Native job state received; next item was not submitted automatically.");
    });
  }
  function poll(job:MediaJob){
    if(!batch||!loaded)return;
    const b=batch;
    void action(async()=>{
      await reload();
      const member=b.rows.find(r=>r.jobId===job.id);
      const fresh=member?jobForBatchRow(b,member,jobs):undefined;
      if(!visible()||!fresh||!["queued","running"].includes(fresh.state)||!boundMediaProvider(fresh,providers))throw Error("stale job");
      const result=await api.poll(fresh.id);
      // Native enforces wait, status and route constraints.
      notice(result.error?"查詢未成功；請遵守等待時間。":"查詢完成，已更新本機狀態。",
        result.error?"Status check unsuccessful; respect the waiting period.":"Status checked; local job updated.",Boolean(result.error));
    });
  }
  function fileAction(id:string,preview:boolean){
    if(!loaded)return;
    void action(async()=>{
      await reload();
      const entry=collectNativeMediaGallery(jobs,providers).find(j=>j.id===id&&j.available);
      if(!entry||!visible())throw Error("stale gallery entry");
      const result=await (preview?api.preview(id):api.save(id));
      switch(result.action){
        case "saved":notice("已另存為新檔。","Saved as a new file.");break;
        case "previewed":notice("已請求系統檢視器開啟。","Requested system viewer.");break;
        case "cancelled":notice("已取消另存。","Save cancelled.");break;
        case "preview_failed":notice("未能開啟系統檢視器；預覽暫存可能保留。","Viewer could not start; preview cache may remain.",true);break;
      }
    });
  }
  function paint(){
    if(!visible()||!host)return;
    const allowed=providers.filter(eligibleLocalMediaProvider);
    if(!batch&&!allowed.some(p=>p.id===config.providerId)){
      const p=allowed[0];config={...config,providerId:p?.id??"",model:p?.model??"",asyncImages:false,videoContent:false,idempotencyKey:false};
    }
    const root=el("div",undefined,"media-workspace");
    root.append(el("h3",label("API 批次任務","API media batch")),
      el("p",label("每批最多 20 項；逐項人工確認，同一批次只允許前一項成功後再送下一項。僅限已設定的數字 loopback 供應商，不使用帳號輪轉。","Up to 20 items; explicit confirmation per item, next only after previous succeeds. Configured numeric loopback providers only; no account rotation."),"hint-text"),
      el("p",label("本機閘道可能轉送外部 API 並產生費用；以每次原生確認為準。","A local gateway may forward externally and incur charges; review every native confirmation."),"hint-text"));
    if(message){const status=el("p",message,"media-status"+(error?" media-error":""));status.setAttribute("role","status");root.append(status);}
    if(!allowed.length)root.append(el("p",label("請先在 Muse Code 設定本機 API Provider。","Configure a local API provider in Muse Code first."),"hint-text"));
    if(!batch){
      const form=el("div",undefined,"media-form-grid");
      form.append(
        select(label("供應商","Provider"),allowed.map(p=>({value:p.id,text:p.name})),config.providerId,v=>{
          const p=allowed.find(x=>x.id===v);config={...config,providerId:v,model:p?.model??"",asyncImages:false,videoContent:false,idempotencyKey:false};paint();
        }),
        select<MediaBatchOptions["operation"]>(label("媒體操作","Operation"),[{value:"image.generate",text:label("文生圖","Text to image")},{value:"video.generate",text:label("文生影片","Text to video")}] as const,config.operation,v=>{config.operation=v;config.asyncImages=false;config.videoContent=false;paint();}),
        input(label("模型","Model"),config.model,v=>{config.model=v;}),
        select(label("長寬比","Aspect ratio"),MEDIA_RATIOS.map(v=>({value:v,text:v})),config.aspectRatio,v=>{config.aspectRatio=v;}),
        select<MediaBatchOptions["splitMode"]>(label("拆分方式","Split mode"),[{value:"lines",text:label("每行一項","One per line")},{value:"paragraphs",text:label("空行分段","Paragraphs")},{value:"repeat",text:label("重複同一項","Repeat")} ] as const,config.splitMode,v=>{config.splitMode=v;paint();})
      );
      if(config.operation==="video.generate")form.append(input(label("秒數（4–30）","Duration (4–30 seconds)"),String(config.duration),v=>{config.duration=Number(v);}));
      if(config.splitMode==="repeat")form.append(input(label("重複次數（1–20）","Repeat count (1–20)"),String(config.repeatCount),v=>{config.repeatCount=Number(v);}));
      root.append(form,input(label("批次提示詞（最多 20 項）","Batch prompts (max 20 items)"),config.rawPrompts,v=>{config.rawPrompts=v;},false,true));
      const flags=el("div",undefined,"row");
      flags.append(config.operation==="image.generate"?check(label("供應商明確支援非同步圖片","Provider explicitly supports async images"),config.asyncImages,v=>{config.asyncImages=v;}):
        check(label("供應商明確支援影片 content 路徑","Provider explicitly supports video content route"),config.videoContent,v=>{config.videoContent=v;}),
        check(label("供應商明確支援 Idempotency-Key","Provider explicitly supports Idempotency-Key"),config.idempotencyKey,v=>{config.idempotencyKey=v;}));
      root.append(flags,btn(label("建立本機批次（不發送）","Prepare local batch (no requests)"),prepare,!allowed.length,true));
    }else{
      root.append(el("p",batch.providerId+" · "+batch.model+" · "+label(batch.operation==="image.generate"?"文生圖":"文生影片",batch.operation==="image.generate"?"Text to image":"Text to video"),"hint-text"));
      const readiness=batchReadiness(batch,jobs,providers);
      root.append(el("p",loaded?label(...reasons[readiness]):label("需先載入本機紀錄。","Load local records first."),"hint-text"));
      const rows=el("div",undefined,"media-job-list");
      for(const row of batch.rows){
        const j=jobForBatchRow(batch,row,jobs);
        const card=el("div",undefined,"media-job-row"),info=el("div",undefined,"media-job-info");
        const state=j?label(...(statuses[j.state]??["未知","Unknown"])):row.phase==="pending"?label("待確認","Pending confirmation"):row.phase==="attempting"?label("確認中","Confirming"):label("需核對紀錄","Reconcile records");
        info.append(el("strong","#"+row.index+" · "+state));
        if(row.prompt)info.append(el("p",row.prompt.slice(0,160),"hint-text"));
        if(row.jobId)info.append(el("span",row.jobId,"hint-text"));
        card.append(info);
        if(j&&loaded&&["queued","running"].includes(j.state)){
          const waiting=Number.isSafeInteger(j.pollNotBeforeMs)&&j.pollNotBeforeMs!>Date.now();
          card.append(btn(waiting?label("等待查詢時間","Waiting to check"):label("查詢一次","Check once"),()=>poll(j),waiting||!boundMediaProvider(j,providers)));
        }
        rows.append(card);
      }
      root.append(rows);
      const actions=el("div",undefined,"row");
      actions.append(btn(label("確認下一項生成","Confirm next generation"),dispatch,!loaded||readiness!=="ready",true),
        btn(label("捨棄本機批次","Discard local plan"),()=>{
          // Local-only: never cancels, deletes or retries any native job.
          batch=null;notice("已捨棄未送出的本機規劃；原生任務仍保留。","Local plan discarded; native job records retained.");paint();
        }));
      root.append(actions);
    }
    const gallery=el("section",undefined,"media-usage");
    gallery.append(el("h3",label("API 成品畫廊","API media gallery")),
      el("p",label("列出原生成功任務；不預先下載、不顯示供應商 URL。另存與預覽由系統原生介面處理。","Completed native jobs only; no eager fetch or provider URLs. Save/preview uses native system actions."),"hint-text"));
    const actions=el("div",undefined,"row");
    actions.append(btn(label("重新整理 API 任務","Refresh API jobs"),refresh),
      select<"all"|"image"|"video">(label("媒體類型","Media type"),[{value:"all",text:label("全部","All")},{value:"image",text:label("圖片","Images")},{value:"video",text:label("影片","Videos")}] as const,filter,v=>{filter=v;paint();}));
    gallery.append(actions);
    const entries=collectNativeMediaGallery(jobs,providers).filter(g=>filter==="all"||g.kind===filter);
    if(!loaded)gallery.append(el("p",label("尚未取得最新本機紀錄。","Local records are not current."),"hint-text"));
    gallery.append(el("p",label("成品數：","Results: ")+entries.length,"hint-text"));
    for(const entry of entries.slice(0,100)){
      const card=el("div",undefined,"media-job-row"),info=el("div",undefined,"media-job-info");
      info.append(el("strong",(entry.kind==="image"?label("圖片","Image"):label("影片","Video"))+" · "+entry.providerId+" · "+(entry.model??label("未知模型","Unknown model"))),
        el("span",entry.id+" · "+new Date(entry.createdAtMs).toLocaleString(),"hint-text"));
      if(!entry.available)info.append(el("span",label("原供應商無法使用","Original provider unavailable"),"hint-text"));
      card.append(info,btn(label("系統預覽","System preview"),()=>fileAction(entry.id,true),!loaded||!entry.available),
        btn(label("另存新檔","Save new file"),()=>fileAction(entry.id,false),!loaded||!entry.available));
      gallery.append(card);
    }
    if(entries.length>100)gallery.append(el("p",label("僅顯示最近 100 項。","Showing latest 100 results."),"hint-text"));
    root.append(gallery);host.replaceChildren(root);
  }
  return {mount(container:HTMLElement,available:readonly LocalMediaProvider[],translate:Bi,isActive:()=>boolean=()=>true){
    host=container;providers=available;bi=translate;activeView=isActive;paint();
    if(!loaded&&!loading&&!busy)refresh();
  }};
}
