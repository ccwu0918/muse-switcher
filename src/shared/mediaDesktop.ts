/** Types and pure validation for the experimental desktop media panel.
 * Native code independently validates and owns consent, CAS and HTTP.
 */
import type { MediaJob, MediaOperation } from "./providerMedia";
export interface LocalMediaProvider {
  id: string;
  name: string;
  baseUrl: string;
  model: string;
  authMode: string;
  hasCredential: boolean;
}
export interface DesktopMediaReference { mime: string; base64: string }
export interface DesktopMediaDraft { providerId: string; operation: MediaOperation }
export interface DesktopMediaSubmit {
  id: string;
  model: string;
  prompt: string;
  aspectRatio: string;
  duration?: number;
  references: DesktopMediaReference[];
  asyncImages: boolean;
  videoContent: boolean;
  idempotencyKey: boolean;
}
export interface DesktopMediaOutcome {
  job: MediaJob;
  status?: number | null;
  retryAfterSeconds?: number | null;
  error?: "transport" | "http" | "bad_response" | null;
}
export interface DesktopMediaFileOutcome {
  action: "saved" | "previewed" | "cancelled" | "preview_failed";
  mime: string;
  byteCount: number;
}
export interface DesktopMediaCacheOutcome { removed: number; remaining: number }
export interface DesktopMediaApi {
  list(): Promise<MediaJob[]>;
  usage():Promise<MediaUsageSnapshot>;
  get(id: string): Promise<MediaJob>;
  pause(id: string): Promise<MediaJob>;
  resume(id: string): Promise<MediaJob>;
  createDraft(input: DesktopMediaDraft): Promise<MediaJob>;
  submit(input: DesktopMediaSubmit): Promise<DesktopMediaOutcome>;
  poll(id: string): Promise<DesktopMediaOutcome>;
  autoStart(id:string):Promise<MediaJob>;
  autoStop(id:string):Promise<MediaJob>;
  pollDue():Promise<DesktopMediaOutcome|null>;
  save(id: string): Promise<DesktopMediaFileOutcome>;
  preview(id: string): Promise<DesktopMediaFileOutcome>;
  clearPreviewCache(): Promise<DesktopMediaCacheOutcome>;
}
export const MEDIA_RATIOS = ["21:9","16:9","4:3","1:1","3:4","9:16"] as const;
export const MEDIA_MIB=1024*1024;
export function localMediaOrigin(raw: string): string | null {
  try {
    const u=new URL(raw);
    if (u.protocol!=="http:" || !["127.0.0.1","[::1]"].includes(u.hostname) ||
        u.username || u.password || u.search || u.hash || u.port==="0" ||
        !["/","/v1","/v1/"].includes(u.pathname)) return null;
    return u.origin;
  } catch { return null; }
}
export function eligibleLocalMediaProvider(p:LocalMediaProvider):boolean {
  return /^[A-Za-z0-9_-]{1,128}$/.test(p.id) && p.id!=="official" && localMediaOrigin(p.baseUrl)!==null &&
    (p.authMode==="none" || p.authMode==="bearer" && p.hasCredential);
}
export const isVideoOperation=(op:MediaOperation)=>op.startsWith("video.");
export function validateMediaComposition(op:MediaOperation,model:string,prompt:string,ratio:string,duration:number,refs:readonly {type:string;size:number}[]):void {
  if (!model.trim() || new TextEncoder().encode(model).length>128 || /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/u.test(model) ||
      !prompt.trim() || new TextEncoder().encode(prompt).length>16384 || !(MEDIA_RATIOS as readonly string[]).includes(ratio)) throw Error("invalid media composition");
  const count=refs.length;
  if (op==="image.edit" ? count<1 || count>4 : op==="video.first_frame" ? count!==1 : count!==0) throw Error("invalid reference count");
  if (isVideoOperation(op) && (!Number.isInteger(duration)||duration<4||duration>30)) throw Error("invalid video duration");
  if (refs.some(r=>!["image/png","image/jpeg","image/webp"].includes(r.type)||!Number.isSafeInteger(r.size)||r.size<=0||r.size>8*MEDIA_MIB) ||
      refs.reduce((sum,r)=>sum+r.size,0)>16*MEDIA_MIB) throw Error("invalid reference type or size");
}
/** Convert bounded browser-selected files only; no paths, URL fetch or persistence. */
export async function encodeMediaReferences(files:readonly File[]):Promise<DesktopMediaReference[]> {
  if(files.length>4 || files.some(f=>!["image/png","image/jpeg","image/webp"].includes(f.type)||f.size<=0||f.size>8*MEDIA_MIB) ||
    files.reduce((sum,f)=>sum+f.size,0)>16*MEDIA_MIB)throw Error("invalid reference type or size");
  const refs:DesktopMediaReference[]=[];
  for(const file of files) {
    const bytes=new Uint8Array(await file.arrayBuffer());
    if(bytes.length!==file.size)throw Error("reference changed");
    let data="";
    for(let i=0;i<bytes.length;i+=8192)data+=String.fromCharCode(...bytes.subarray(i,i+8192));
    refs.push({mime:file.type,base64:btoa(data)});
  }
  return refs;
}

// Native media observations; not provider billing data or asset counts.
export interface MediaUsageCounts {
  attempts:number; validated2xx:number; httpErrors:number; unconfirmed:number;
  rateLimited:number; elapsedMs:number; receivedBytes:number;
}
export interface MediaUsageRow {
  dayStartMs:number; providerId:string; model?:string|null; operation:MediaOperation;
  generation:MediaUsageCounts; poll:MediaUsageCounts; download:MediaUsageCounts;
}
export interface MediaUsageSnapshot { available:boolean; updatedAtMs:number; droppedEvents:number; rows:MediaUsageRow[] }
export type MediaUsagePeriod=1|7|30;
const DAY=86_400_000;
const blankCounts=():MediaUsageCounts=>({attempts:0,validated2xx:0,httpErrors:0,unconfirmed:0,rateLimited:0,elapsedMs:0,receivedBytes:0});
const metrics=["attempts","validated2xx","httpErrors","unconfirmed","rateLimited","elapsedMs","receivedBytes"] as const;
const addCounts=(a:MediaUsageCounts,b:MediaUsageCounts)=>{
  for(const k of metrics)if(Number.isSafeInteger(b[k])&&b[k]>=0)a[k]=Math.min(Number.MAX_SAFE_INTEGER,a[k]+b[k]);
};
const actions=["generation","poll","download"] as const;
export interface MediaUsageTotals {generation:MediaUsageCounts;poll:MediaUsageCounts;download:MediaUsageCounts}
const blankTotals=():MediaUsageTotals=>({generation:blankCounts(),poll:blankCounts(),download:blankCounts()});
const addTotals=(a:MediaUsageTotals,b:MediaUsageTotals)=>{for(const k of actions)addCounts(a[k],b[k]);};
export function combineMediaUsage(t:MediaUsageTotals):MediaUsageCounts{const out=blankCounts();for(const k of actions)addCounts(out,t[k]);return out;}
export interface MediaUsageGroup extends MediaUsageTotals{providerId:string;model:string|null;operation:MediaOperation}
export interface MediaUsageDay extends MediaUsageTotals{dayStartMs:number}
export function summarizeMediaUsage(snapshot:MediaUsageSnapshot,days:MediaUsagePeriod,nowMs:number){
  const today=Math.floor(nowMs/DAY)*DAY,first=today-(days-1)*DAY;
  const totals=blankTotals(),groups=new Map<string,MediaUsageGroup>(),daily:Array<MediaUsageDay>=[];
  for(let day=first;day<=today;day+=DAY)daily.push({...blankTotals(),dayStartMs:day});
  for(const row of snapshot.rows){
    if(!Number.isSafeInteger(row.dayStartMs)||row.dayStartMs<first||row.dayStartMs>today||row.dayStartMs%DAY!==0)continue;
    const day=daily[(row.dayStartMs-first)/DAY];if(!day)continue;
    addTotals(totals,row);addTotals(day,row);
    const key=JSON.stringify([row.providerId,row.model??null,row.operation]);
    let group=groups.get(key);
    if(!group){group={...blankTotals(),providerId:row.providerId,model:row.model??null,operation:row.operation};groups.set(key,group);}
    addTotals(group,row);
  }
  return {totals,daily,groups:[...groups.values()].sort((a,b)=>combineMediaUsage(b).attempts-combineMediaUsage(a).attempts||a.providerId.localeCompare(b.providerId))};
}
