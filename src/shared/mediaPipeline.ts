/** Session-only API pipeline orchestration. Native owns all provider I/O,
 * approval, route binding, credentials, CAS and persistent job records. */
import { parseBatchPrompts, type PipelineSplitMode } from "./pipeline.js";
import { eligibleLocalMediaProvider, localMediaOrigin, validateMediaComposition,
  type LocalMediaProvider, type DesktopMediaApi, type DesktopMediaOutcome } from "./mediaDesktop.js";
import type { MediaJob, MediaOperation } from "./providerMedia.js";

export const MAX_API_BATCH_ITEMS=20;
const MAX_BATCH_BYTES=128*1024;
const idOk=(s:unknown):s is string=>typeof s==="string"&&/^[A-Za-z0-9_-]{1,128}$/.test(s);
const operations:readonly MediaOperation[]=["image.generate","image.edit","video.generate","video.first_frame"];
const active=(j:MediaJob)=>j.state==="queued"||j.state==="running"||j.state==="polling_stopped";
export type BatchOperation="image.generate"|"video.generate";
export interface MediaBatchOptions {
  providerId:string; operation:BatchOperation; model:string; aspectRatio:string; duration:number;
  asyncImages:boolean; videoContent:boolean; idempotencyKey:boolean;
  rawPrompts:string; splitMode:PipelineSplitMode; repeatCount:number;
}
export interface MediaBatchRow {
  index:number; prompt:string; phase:"pending"|"attempting"|"tracked"|"review";
  jobId?:string;
}
export interface MediaBatch {
  readonly providerId:string; readonly origin:string; readonly operation:BatchOperation;
  readonly model:string; readonly aspectRatio:string; readonly duration:number;
  readonly asyncImages:boolean; readonly videoContent:boolean; readonly idempotencyKey:boolean;
  rows:MediaBatchRow[]; busy:boolean; held:boolean;
}
export function prepareMediaBatch(input:MediaBatchOptions,providers:readonly LocalMediaProvider[]):MediaBatch {
  const p=providers.find(v=>v.id===input.providerId);
  const origin=p&&eligibleLocalMediaProvider(p)?localMediaOrigin(p.baseUrl):null;
  if(!origin||providers.filter(v=>v.id===input.providerId).length!==1)throw Error("provider unavailable");
  if(!["image.generate","video.generate"].includes(input.operation)||
    !["lines","paragraphs","repeat"].includes(input.splitMode)||
    typeof input.rawPrompts!=="string"||new TextEncoder().encode(input.rawPrompts).length>MAX_BATCH_BYTES||
    input.splitMode==="repeat"&&(!Number.isInteger(input.repeatCount)||input.repeatCount<1||input.repeatCount>MAX_API_BATCH_ITEMS))throw Error("invalid batch");
  const prompts=parseBatchPrompts(input.rawPrompts,input.splitMode,input.repeatCount);
  if(!prompts.length||prompts.length>MAX_API_BATCH_ITEMS)throw Error("invalid batch size");
  for(const prompt of prompts)validateMediaComposition(input.operation,input.model,prompt,input.aspectRatio,input.duration,[]);
  return {providerId:input.providerId,origin,operation:input.operation,model:input.model.trim(),aspectRatio:input.aspectRatio,duration:input.duration,
    asyncImages:input.operation==="image.generate"&&input.asyncImages===true,
    videoContent:input.operation==="video.generate"&&input.videoContent===true,idempotencyKey:input.idempotencyKey===true,
    rows:prompts.map((prompt,index)=>({index:index+1,prompt,phase:"pending"})),busy:false,held:false};
}
export function boundMediaProvider(job:Pick<MediaJob,"providerId"|"providerOrigin">,providers:readonly LocalMediaProvider[]):boolean{
  return typeof job.providerOrigin==="string"&&providers.filter(p=>p.id===job.providerId).length===1&&
    providers.some(p=>p.id===job.providerId&&eligibleLocalMediaProvider(p)&&localMediaOrigin(p.baseUrl)===job.providerOrigin);
}
function boundJob(batch:MediaBatch,job:MediaJob):boolean {
  return idOk(job.id)&&job.providerId===batch.providerId&&job.providerOrigin===batch.origin&&job.operation===batch.operation;
}
function uniqueJob(jobs:readonly MediaJob[],id:string|undefined):MediaJob|undefined{
  if(!idOk(id))return undefined;
  const matches=jobs.filter(j=>j.id===id);
  return matches.length===1?matches[0]:undefined;
}
export function jobForBatchRow(batch:MediaBatch,row:MediaBatchRow,jobs:readonly MediaJob[]):MediaJob|undefined{
  const found=uniqueJob(jobs,row.jobId);return found&&boundJob(batch,found)?found:undefined;
}
function safeResult(job:MediaJob):boolean {
  if(job.state!=="succeeded")return false;
  const path=job.resultPath;
  if(path!==undefined)return typeof path==="string"&&/^\/v1\/media\/[A-Za-z0-9_.-]{1,256}$/.test(path)&&!path.endsWith("/.")&&!path.endsWith("/..");
  return job.operation.startsWith("video.")&&idOk(job.remoteId)&&job.contentPath==="/v1/videos/"+job.remoteId+"/content";
}
export type BatchReadiness="ready"|"busy"|"held"|"finished"|"provider"|"wait"|"reconcile"|"rate_limit";
/** Must use freshly read local metadata before any generation attempt. */
export function batchReadiness(batch:MediaBatch,jobs:readonly MediaJob[],providers:readonly LocalMediaProvider[],nowMs=Date.now()):BatchReadiness{
  if(batch.busy)return "busy";
  if(batch.held)return "held";
  if(!batch.rows.some(r=>r.phase==="pending"))return "finished";
  if(!boundMediaProvider({providerId:batch.providerId,providerOrigin:batch.origin},providers))return "provider";
  for(const row of batch.rows){
    if(row.phase==="pending")break;
    if(row.phase!=="tracked")return "reconcile";
    const j=jobForBatchRow(batch,row,jobs);
    if(!j)return "reconcile";
    if(active(j))return "wait";
    if(!safeResult(j))return "reconcile";
  }
  if(jobs.some(j=>j.providerId===batch.providerId&&j.providerOrigin===batch.origin&&
    (j.pollError==="rate_limit"||j.pollError==="retry_after_unrecognized")&&
    Number.isSafeInteger(j.pollNotBeforeMs)&&j.pollNotBeforeMs!>nowMs))return "rate_limit";
  return "ready";
}
type BatchApi=Pick<DesktopMediaApi,"list"|"createDraft"|"submit">;
export type BatchSubmitResult={kind:"blocked";reason:BatchReadiness|"closed"}|{kind:"submitted";outcome:DesktopMediaOutcome}|{kind:"review"};
/** Exactly one draft/submit attempt per explicit invocation. No loop, retry,
 * automatic approval, account switching or background POST. On ambiguity the
 * whole plan is held; native job records remain the authority. */
export async function submitNextMediaBatch(batch:MediaBatch,api:BatchApi,currentProviders:()=>readonly LocalMediaProvider[],isActive:()=>boolean):Promise<BatchSubmitResult>{
  if(batch.busy)return {kind:"blocked",reason:"busy"};
  batch.busy=true;
  let row:MediaBatchRow|undefined;
  try{
    const jobs=await api.list(); // metadata only
    if(!isActive())return {kind:"blocked",reason:"closed"};
    const readiness=batchReadiness({...batch,busy:false},jobs,currentProviders());
    if(readiness!=="ready")return {kind:"blocked",reason:readiness};
    row=batch.rows.find(r=>r.phase==="pending")!;
    row.phase="attempting";
    const draft=await api.createDraft({providerId:batch.providerId,operation:batch.operation});
    if(!boundJob(batch,draft)||draft.state!=="draft"||jobs.some(j=>j.id===draft.id))throw Error("draft mismatch");
    row.jobId=draft.id;
    if(!isActive()||!boundMediaProvider(draft,currentProviders()))throw Error("provider changed or panel closed");
    // Native displays a per-job explicit consent dialog before the POST.
    const result=await api.submit({id:draft.id,model:batch.model,prompt:row.prompt,aspectRatio:batch.aspectRatio,
      duration:batch.operation==="video.generate"?batch.duration:undefined,references:[],asyncImages:batch.asyncImages,
      videoContent:batch.videoContent,idempotencyKey:batch.idempotencyKey});
    if(!boundJob(batch,result.job)||result.job.id!==draft.id)throw Error("result mismatch");
    row.phase="tracked";
    if(result.error||result.status!=null&&!(result.status>=200&&result.status<300)||
      !(active(result.job)||safeResult(result.job))){
      batch.held=true;row.phase="review";return {kind:"review"};
    }
    return {kind:"submitted",outcome:result};
  }catch{
    if(!row)throw Error("cannot read local job metadata");
    row.phase="review";batch.held=true;return {kind:"review"};
  }finally{
    // Once the local attempt starts, never retain text for a silent replay.
    if(row)row.prompt="";
    batch.busy=false;
  }
}
export interface NativeMediaGalleryEntry {
  id:string;kind:"image"|"video";providerId:string;model:string|null;
  operation:MediaOperation;createdAtMs:number;available:boolean;
}
/** A distinct gallery entry type: no URL, prompt, remote id, bearer, path or
 * provider origin crosses into this view model. Provider binding is checked
 * again against fresh native metadata when the user clicks save/preview. */
export function collectNativeMediaGallery(jobs:readonly MediaJob[],providers:readonly LocalMediaProvider[]):NativeMediaGalleryEntry[]{
  const seen=new Map<string,number>();
  for(const j of jobs)if(idOk(j.id))seen.set(j.id,(seen.get(j.id)??0)+1);
  return jobs.filter(j=>idOk(j.id)&&seen.get(j.id)===1&&idOk(j.providerId)&&operations.includes(j.operation)&&
    Number.isSafeInteger(j.createdAtMs)&&j.createdAtMs>=0&&safeResult(j)).map(j=>({
    id:j.id,kind:j.operation.startsWith("video.")?"video" as const:"image" as const,
    providerId:j.providerId,model:typeof j.model==="string"&&/^[A-Za-z0-9_.:/-]{1,128}$/.test(j.model)&&!j.model.includes("://")?j.model:null,
    operation:j.operation,createdAtMs:j.createdAtMs,available:boundMediaProvider(j,providers),
  })).sort((a,b)=>b.createdAtMs-a.createdAtMs||a.id.localeCompare(b.id));
}
