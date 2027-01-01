import test from "node:test";
import assert from "node:assert/strict";
import type {DesktopMediaSubmit} from "../shared/mediaDesktop";

test("typed media bridge forwards fourteen narrow methods to the bundled manager only",async()=>{
  const calls:unknown[]=[],mac:unknown[]=[];
  const fake:Record<string,unknown>={__TAURI_INTERNALS__:{invoke:async (command:string,payload:unknown)=>{calls.push([command,payload]);return {};}}};
  Object.defineProperty(globalThis,"window",{value:fake,configurable:true});
  try{
    const {createNativeMediaJobApi}=await import("../renderer/bridge");
    const api=createNativeMediaJobApi();
    const input:DesktopMediaSubmit={id:"job-1",model:"fixture",prompt:"fixture",aspectRatio:"16:9",references:[],asyncImages:false,videoContent:false,idempotencyKey:false};
    const draft={providerId:"provider-1",operation:"image.generate" as const};
    await api.list();await api.usage();await api.get("job-1");await api.pause("job-1");await api.resume("job-1");
    await api.createDraft(draft);await api.submit(input);await api.poll("job-1");await api.autoStart("job-1");await api.autoStop("job-1");await api.pollDue();await api.save("job-1");await api.preview("job-1");await api.clearPreviewCache();
    const expected=[{method:"mediaJobList",args:[]},{method:"mediaJobUsage",args:[]},{method:"mediaJobGet",args:["job-1"]},{method:"mediaJobPause",args:["job-1"]},
      {method:"mediaJobResume",args:["job-1"]},{method:"mediaJobCreateDraft",args:[draft]},{method:"mediaJobSubmit",args:[input]},
      {method:"mediaJobPoll",args:["job-1"]},{method:"mediaJobAutoStart",args:["job-1"]},{method:"mediaJobAutoStop",args:["job-1"]},{method:"mediaJobPollDue",args:[]},{method:"mediaJobSave",args:["job-1"]},{method:"mediaJobPreview",args:["job-1"]},{method:"mediaJobClearPreviewCache",args:[]}];
    assert.deepEqual(calls,expected.map(p=>["muse_dispatch",p]));
    fake.webkit={messageHandlers:{museBridge:{postMessage:async(payload:unknown)=>{mac.push(payload);return {};}}}};
    await api.list();await api.usage();await api.get("job-1");await api.pause("job-1");await api.resume("job-1");
    await api.createDraft(draft);await api.submit(input);await api.poll("job-1");await api.autoStart("job-1");await api.autoStop("job-1");await api.pollDue();await api.save("job-1");await api.preview("job-1");await api.clearPreviewCache();
    assert.deepEqual(mac,expected);assert.equal(calls.length,14);
    assert.deepEqual(Object.keys(api).sort(),["autoStart","autoStop","clearPreviewCache","createDraft","get","list","pause","poll","pollDue","preview","resume","save","submit","usage"]);
  }finally{Reflect.deleteProperty(globalThis,"window");}
});
