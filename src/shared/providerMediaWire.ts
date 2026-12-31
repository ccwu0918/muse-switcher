import {
  acceptRemoteTask, acceptSyncImage, applyRemoteStatus, beginMediaCreate,
  markSubmissionUncertain, mediaContent, pollMedia, safeMuseMediaResult,
  type MediaCapabilities, type MediaJob,
} from "./providerMedia";

/** Adapter contract only: desktop must provide a native, same-origin, no-redirect
 * transport with secure credentials. No global fetch, live endpoint, or retry here. */
export type MediaTransport = (path: string, options: RequestInit) => Promise<Response>;
/** Atomic compare-and-set of the expected current record. Reject stale/duplicate callers.
 * A production implementation must persist this to durable storage BEFORE resolving. */
export type SaveMediaJob = (expected: MediaJob, next: MediaJob) => Promise<void>;
export type ImageMime = "image/png" | "image/jpeg" | "image/webp";
export interface ImageReference { mime: ImageMime; bytes: Uint8Array; }
export interface MediaInput {
  model: string; prompt: string; aspectRatio: string; duration?: number;
  references?: readonly ImageReference[];
}
export interface MediaWireResult {
  job: MediaJob;
  asset?: string;
  status?: number;
  retryAfterMs?: number;
  error?: "transport" | "bad_response" | "http";
}
const MiB = 1024 * 1024;
const ratios = ["21:9", "16:9", "4:3", "1:1", "3:4", "9:16"];
const textBytes = new TextEncoder();
const record = (v: unknown): Record<string, unknown> =>
  v && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : {};
function matches(bytes: Uint8Array, offset: number, seq: number[]): boolean {
  return seq.every((b,i) => bytes[offset+i] === b);
}
function hasMagic(bytes: Uint8Array, mime: string): boolean {
  if (mime === "image/png") return matches(bytes,0,[137,80,78,71,13,10,26,10]);
  if (mime === "image/jpeg") return matches(bytes,0,[255,216,255]);
  if (mime === "image/webp") return matches(bytes,0,[82,73,70,70]) && matches(bytes,8,[87,69,66,80]);
  if (mime === "video/mp4") return matches(bytes,4,[102,116,121,112]);
  return false;
}
function validateInput(job: MediaJob, input: MediaInput): void {
  if (!input.model.trim() || input.model.length > 128 || !input.prompt.trim() ||
      textBytes.encode(input.prompt).length > 16_384 || !ratios.includes(input.aspectRatio)) throw new Error("invalid media input");
  const refs = input.references || [];
  const expected = job.operation === "image.edit" ? refs.length >= 1 && refs.length <= 4
    : job.operation === "video.first_frame" ? refs.length === 1 : refs.length === 0;
  if (!expected || refs.reduce((n,r)=>n+r.bytes.byteLength,0) > 16 * MiB) throw new Error("invalid image reference count or size");
  for (const ref of refs) if (ref.bytes.byteLength > 8*MiB || !hasMagic(ref.bytes,ref.mime) || !ref.mime.startsWith("image/")) throw new Error("unsupported image bytes");
  if (job.operation.startsWith("video.") && (!Number.isInteger(input.duration) || input.duration! < 4 || input.duration! > 30)) throw new Error("video duration must be 4–30 seconds");
}
function dataUrl(ref: ImageReference): string {
  let text = "";
  for (let i=0;i<ref.bytes.length;i+=8192) text += String.fromCharCode(...ref.bytes.subarray(i,i+8192));
  return "data:" + ref.mime + ";base64," + btoa(text);
}
function buildBody(job: MediaJob, input: MediaInput, caps: MediaCapabilities): {body: BodyInit; headers: Record<string,string>} {
  const fields = {model:input.model.trim(),prompt:input.prompt};
  if(job.operation === "image.edit") {
    const body = new FormData();
    body.append("model", fields.model); body.append("prompt", fields.prompt);
    body.append("size", input.aspectRatio); body.append("response_format","url");
    if(caps.asyncImageTasks) body.append("async","true");
    for(const [i,ref] of (input.references || []).entries()){
      const ext = ref.mime === "image/jpeg" ? "jpg" : ref.mime.split("/")[1];
      body.append("image",new Blob([Uint8Array.from(ref.bytes).buffer],{type:ref.mime}),"reference-"+(i+1)+"."+ext);
    }
    return {body,headers:{}};
  }
  const value = job.operation.startsWith("video.") ?
    {...fields,duration:input.duration,aspect_ratio:input.aspectRatio,
      ...(job.operation === "video.first_frame" ? {images:(input.references || []).map(r=>({url:dataUrl(r)}))} : {})}
    : {...fields,size:input.aspectRatio,response_format:"url"};
  return {body:JSON.stringify(value),headers:{"Content-Type":"application/json"}};
}
async function boundedBytes(response: Response, max: number): Promise<Uint8Array> {
  const len = response.headers.get("content-length");
  if(len !== null && Number(len) > max) { await response.body?.cancel(); throw new Error("response too large"); }
  if (!response.body) throw new Error("missing body");
  const reader = response.body.getReader(); const parts: Uint8Array[]=[]; let size=0;
  try {
    for(;;) {
      const {done,value}=await reader.read();
      if(done) break;
      size+=value.byteLength;
      if(size>max) {await reader.cancel(); throw new Error("response too large");}
      parts.push(value);
    }
  } finally {reader.releaseLock();}
  const output=new Uint8Array(size);
  let offset=0; for(const part of parts){output.set(part,offset);offset+=part.byteLength;}
  return output;
}
const mediaType = (r:Response) => (r.headers.get("content-type") || "").split(";")[0].trim().toLowerCase();
async function readJson(r:Response):Promise<Record<string,unknown>>{
  if(mediaType(r)!=="application/json") {await r.body?.cancel();throw new Error("unexpected JSON MIME");}
  return record(JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(await boundedBytes(r,MiB))));
}
function assetUrl(base:string,body:Record<string,unknown>):string|undefined {
  const raw=[body.url,record(body.result).url,Array.isArray(body.data)?record(body.data[0]).url:undefined].find(v=>typeof v==="string");
  return typeof raw==="string" ? safeMuseMediaResult(base,raw) || undefined : undefined;
}
function retryAfter(response:Response):number|undefined {
  const raw=response.headers.get("retry-after");
  if(!raw)return undefined;
  const ms=/^\d+$/.test(raw)?Number(raw)*1000:Date.parse(raw)-Date.now();
  return Number.isSafeInteger(ms)?Math.max(0,ms):undefined;
}
function checkBase(base:string, job?: MediaJob):string{
  if(!safeMuseMediaResult(base,"/v1/media/probe.png"))throw new Error("invalid provider origin");
  const url=new URL(base);
  if (!["/","/v1","/v1/"].includes(url.pathname)) throw new Error("unsupported provider base path");
  if(job && job.providerOrigin!==url.origin)throw new Error("provider origin changed or missing");
  return url.origin;
}
function responseMatches(response:Response,origin:string,path:string):boolean {
  // Real fetch responses must also have the expected origin/path. Native/test
  // implementations may return a synthetic Response with an empty url.
  return !response.redirected && (!response.url || response.url === new URL(path,origin).href);
}
function recordAsset(job:MediaJob,asset:string|undefined):MediaJob {
  return job.state==="succeeded" && asset ? {...job,resultPath:new URL(asset).pathname} : job;
}

/** Persist the submitting state before network I/O. Any ambiguous result stays
 * uncertain, which cannot be automatically re-created. */
export async function submitMediaJob(job:MediaJob,caps:MediaCapabilities,input:MediaInput,base:string,
  transport:MediaTransport,save:SaveMediaJob):Promise<MediaWireResult>{
  const origin=checkBase(base);validateInput(job,input);
  if(job.providerOrigin && job.providerOrigin!==origin)throw new Error("provider origin changed");
  const begun=beginMediaCreate(job,caps);
  const submitting={...begun.job,providerOrigin:origin};
  const command=begun.command;
  const body=buildBody(job,input,caps);
  const headers:Record<string,string>={...body.headers,Accept:"application/json"};
  if(command.idempotencyKey)headers["Idempotency-Key"]=command.idempotencyKey;
  await save(job,submitting);
  let result:MediaWireResult;
  try {
    const response=await transport(command.path,{method:"POST",headers,body:body.body,redirect:"error",cache:"no-store"});
    if(!responseMatches(response,origin,command.path) || !response.ok) {
      await response.body?.cancel();
      result={job:markSubmissionUncertain(submitting),status:response.status,error:"http",retryAfterMs:retryAfter(response)};
    } else {
      const payload=await readJson(response);
      const asset=assetUrl(base,payload);
      if(typeof payload.id==="string"){
        let accepted=acceptRemoteTask(submitting,payload.id,caps);
        if(payload.status!==undefined) accepted=applyRemoteStatus(accepted,payload.status);
        if(accepted.state==="succeeded" && !asset && !accepted.contentPath) accepted={...accepted,state:"uncertain"};
        result={job:recordAsset(accepted,asset),asset:accepted.state==="succeeded"?asset:undefined,status:response.status};
      }else if(asset && job.operation.startsWith("image.")){
        result={job:recordAsset(acceptSyncImage(submitting),asset),asset,status:response.status};
      }else{
        result={job:markSubmissionUncertain(submitting),status:response.status,error:"bad_response"};
      }
    }
  }catch{
    result={job:markSubmissionUncertain(submitting),error:"transport"};
  }
  // Do not mask persistence failure; previously saved submitting blocks replay.
  await save(submitting,result.job); return result;
}

/** One explicit GET. A transient failure keeps the known remote ID; never POSTs. */
export async function pollMediaJob(job:MediaJob,base:string,transport:MediaTransport,save:SaveMediaJob):Promise<MediaWireResult>{
  const origin=checkBase(base,job);const command=pollMedia(job);
  let result:MediaWireResult;
  try{
    const response=await transport(command.path,{method:"GET",headers:{Accept:"application/json"},redirect:"error",cache:"no-store"});
    if(!responseMatches(response,origin,command.path) || !response.ok) {
      await response.body?.cancel();
      return {job,status:response.status,error:"http",retryAfterMs:retryAfter(response)};
    }
    const payload=await readJson(response);
    if(payload.id!==undefined && payload.id!==job.remoteId) {
      result={job:{...job,state:"uncertain"},status:response.status,error:"bad_response"};
    } else {
      let next=applyRemoteStatus(job,payload.status);
      const asset=assetUrl(base,payload);
      if(next.state==="succeeded" && !asset && !next.contentPath)next={...next,state:"uncertain"};
      result={job:recordAsset(next,asset),asset:next.state==="succeeded"?asset:undefined,status:response.status};
    }
  }catch{return {job,error:"transport"};}
  await save(job,result.job);return result;
}

/** Fetch only an allowlisted same-origin result or the explicit video content path.
 * MIME and magic checks are preliminary, not complete image/video decoding. */
export async function downloadMediaBytes(job:MediaJob,base:string,asset:string|undefined,transport:MediaTransport):Promise<{mime:string;bytes:Uint8Array}>{
  const origin=checkBase(base,job);if(job.state!=="succeeded")throw new Error("media not completed");
  const isVideo=job.operation.startsWith("video.");
  const saved=job.resultPath ? safeMuseMediaResult(base,job.resultPath) : undefined;
  if(job.resultPath && !saved)throw new Error("unsafe stored media asset");
  if(asset!==undefined && (!saved || safeMuseMediaResult(base,asset)!==saved))throw new Error("unrecognized media asset");
  const path=saved ? new URL(saved).pathname : mediaContent(job).path;
  const response=await transport(path,{method:"GET",redirect:"error",cache:"no-store"});
  const mime=mediaType(response);
  if(!responseMatches(response,origin,path) || !response.ok || (isVideo?mime!=="video/mp4":!["image/png","image/jpeg","image/webp"].includes(mime))){
    await response.body?.cancel();throw new Error("unexpected media response");
  }
  const bytes=await boundedBytes(response,isVideo?64*MiB:16*MiB);
  if(!hasMagic(bytes,mime))throw new Error("media signature mismatch");
  return {mime,bytes};
}
