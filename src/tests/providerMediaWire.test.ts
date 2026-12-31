import test from "node:test";
import assert from "node:assert/strict";
import {createServer, type IncomingMessage, type ServerResponse} from "node:http";
import {mkdtempSync, readFileSync, writeFileSync, renameSync, rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {makeMediaJob, type MediaJob, type MediaCapabilities, type MediaOperation} from "../shared/providerMedia";
import {submitMediaJob,pollMediaJob,downloadMediaBytes,type MediaInput,type MediaTransport,type SaveMediaJob} from "../shared/providerMediaWire";

// Synthetic fixtures: a tiny PNG and an MP4 signature; no generated or protected media.
const png = Uint8Array.from(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jf2sAAAAASUVORK5CYII=","base64"));
const mp4 = Uint8Array.from([0,0,0,16,102,116,121,112,105,115,111,109,0,0,0,0]);
const caps:MediaCapabilities={enabled:["image.generate","image.edit","video.generate","video.first_frame"],asyncImageTasks:false,videoContent:true,idempotencyKey:true};
const input:MediaInput={model:"fixture",prompt:"本機模擬測試",aspectRatio:"16:9"};
const draft=(operation:MediaOperation,id="job1")=>makeMediaJob(id,"local-provider",operation,1234);
const json=(res:ServerResponse,obj:unknown,status=200)=>{res.writeHead(status,{"Content-Type":"application/json"});res.end(JSON.stringify(obj));};
async function readBody(req:IncomingMessage):Promise<Buffer>{const parts:Buffer[]=[];for await(const chunk of req)parts.push(Buffer.isBuffer(chunk)?chunk:Buffer.from(chunk));return Buffer.concat(parts);}
type Handler=(req:IncomingMessage,res:ServerResponse,body:Buffer,origin:string)=>void|Promise<void>;
async function fixture(handler:Handler,run:(origin:string,transport:MediaTransport,calls:{method:string;path:string}[])=>Promise<void>){
  const calls:{method:string;path:string}[]=[];
  const failures:unknown[]=[];
  let origin="";
  const server=createServer(async(req,res)=>{
    try{
      assert.ok(req.url?.startsWith("/v1/"));
      assert.equal(req.headers.authorization,undefined);
      calls.push({method:req.method!,path:req.url!});
      await handler(req,res,await readBody(req),origin);
    }catch(e){failures.push(e);if(!res.headersSent)res.writeHead(500);res.end();}
  });
  await new Promise<void>((resolve,reject)=>{server.once("error",reject);server.listen(0,"127.0.0.1",resolve);});
  const addr=server.address();assert.ok(addr && typeof addr!=="string");origin="http://127.0.0.1:"+addr.port;
  const transport:MediaTransport=(path,opts)=>{
    assert.ok(path.startsWith("/v1/"));
    assert.equal(opts.redirect,"error");
    assert.equal(opts.cache,"no-store");
    return fetch(origin+path,{...opts,signal:AbortSignal.timeout(3000)});
  };
  try{await run(origin,transport,calls);assert.deepEqual(failures,[]);}
  finally{server.closeAllConnections();await new Promise<void>(resolve=>server.close(()=>resolve()));}
}
async function store(job:MediaJob,run:(save:SaveMediaJob,load:()=>MediaJob,history:MediaJob[])=>Promise<void>){
  const dir=mkdtempSync(join(tmpdir(),"muse-media-fixture-"));
  const path=join(dir,"job.json");
  writeFileSync(path,JSON.stringify(job));
  const load=():MediaJob=>JSON.parse(readFileSync(path,"utf8"));
  const history:MediaJob[]=[];
  const save:SaveMediaJob=async(previous,next)=>{
    // Same-process fixture CAS with atomic file replacement; production needs
    // a transaction/lease protecting concurrent processes and callers.
    assert.deepEqual(load(),previous,"stale media job state");
    writeFileSync(path+".tmp",JSON.stringify(next));
    renameSync(path+".tmp",path);
    history.push(structuredClone(next));
  };
  try{await run(save,load,history);}finally{rmSync(dir,{recursive:true,force:true});}
}

test("sync image POST sends JSON once; durable same-origin result download after reload",async()=>{
  await fixture((req,res,body,origin)=>{
    if(req.method==="POST"){
      assert.equal(req.url,"/v1/images/generations");
      assert.equal(req.headers["idempotency-key"],"job1");
      assert.equal(req.headers["content-type"],"application/json");
      assert.deepEqual(JSON.parse(body.toString()),{model:input.model,prompt:input.prompt,size:"16:9",response_format:"url"});
      json(res,{data:[{url:origin+"/v1/media/result.png"}]});
    }else{
      assert.equal(req.url,"/v1/media/result.png");
      res.writeHead(200,{"Content-Type":"image/png"});res.end(png);
    }
  },async(base,transport,calls)=>{
    await store(draft("image.generate"),async(save,load,history)=>{
      const original=load();
      const result=await submitMediaJob(original,caps,input,base,transport,save);
      assert.equal(result.job.state,"succeeded");
      assert.deepEqual(history.map(j=>j.state),["submitting","succeeded"]);
      assert.equal(load().resultPath,"/v1/media/result.png");
      const downloaded=await downloadMediaBytes(load(),base,undefined,transport);
      assert.equal(downloaded.mime,"image/png");assert.deepEqual(downloaded.bytes,png);
      await assert.rejects(submitMediaJob(original,caps,input,base,transport,save),/stale media job/);
      await assert.rejects(downloadMediaBytes(load(),base,base+"/v1/media/another.png",transport),/unrecognized/);
      await assert.rejects(downloadMediaBytes(load(),"https://different.example",undefined,transport),/origin changed/);
      assert.deepEqual(calls,[{method:"POST",path:"/v1/images/generations"},{method:"GET",path:"/v1/media/result.png"}]);
    });
  });
});

test("async image task retains remote ID across 429, then fetches completed result without POST retry",async()=>{
  let polls=0;
  await fixture((req,res,body)=>{
    if(req.method==="POST"){
      assert.equal(req.url,"/v1/images/tasks");
      assert.equal(JSON.parse(body.toString()).size,"16:9");
      json(res,{id:"image-42",status:"queued"},202);
    }else{
      assert.equal(req.url,"/v1/images/tasks/image-42");
      if(++polls===1){res.writeHead(429,{"Retry-After":"7200"});res.end();}
      else json(res,{id:"image-42",status:"completed",url:"/v1/media/image42.png"});
    }
  },async(base,transport,calls)=>{
    await store(draft("image.generate"),async(save,load)=>{
      const first=await submitMediaJob(load(),{...caps,asyncImageTasks:true},input,base,transport,save);
      assert.equal(first.job.state,"queued");assert.equal(first.job.remoteId,"image-42");
      const limited=await pollMediaJob(load(),base,transport,save);
      assert.equal(limited.status,429);assert.equal(limited.retryAfterMs,7_200_000);assert.equal(load().state,"queued");
      const done=await pollMediaJob(load(),base,transport,save);
      assert.equal(done.job.state,"succeeded");assert.equal(load().resultPath,"/v1/media/image42.png");
      assert.equal(calls.filter(x=>x.method==="POST").length,1);
    });
  });
});

test("image edit sends multipart reference with explicit async mode and filename",async()=>{
  await fixture((req,res,body)=>{
    assert.equal(req.method,"POST");assert.equal(req.url,"/v1/images/edits");
    assert.match(req.headers["content-type"]!,/^multipart\/form-data; boundary=/);
    const raw=body.toString("latin1");
    assert.match(raw,/name="async"\r\n\r\ntrue/);
    assert.match(raw,/name="image"; filename="reference-1.png"/);
    assert.match(raw,/Content-Type: image\/png/i);
    assert.ok(body.includes(Buffer.from(png)));
    json(res,{id:"edit1",status:"queued"},202);
  },async(base,transport,calls)=>{
    await store(draft("image.edit"),async(save,load)=>{
      const result=await submitMediaJob(load(),{...caps,asyncImageTasks:true},{...input,references:[{mime:"image/png",bytes:png}]},base,transport,save);
      assert.equal(result.job.pollPath,"/v1/images/tasks/edit1");assert.equal(calls.length,1);
    });
  });
});

for(const op of ["video.generate","video.first_frame"] as const) {
  test(op+" sends correct duration/aspect ratio and gets video content once task succeeds",async()=>{
    let poll=0;
    await fixture((req,res,body)=>{
      if(req.method==="POST"){
        assert.equal(req.url,"/v1/videos");
        const payload=JSON.parse(body.toString());
        assert.equal(payload.duration,6);assert.equal(payload.aspect_ratio,"16:9");
        if(op==="video.first_frame"){
          assert.deepEqual(payload.images,[{url:"data:image/png;base64,"+Buffer.from(png).toString("base64")}]);
        }else assert.equal(payload.images,undefined);
        json(res,{id:"v42",status:"queued"});
      }else if(req.url==="/v1/videos/v42")json(res,{id:"v42",status:++poll===1?"running":"succeeded"});
      else{assert.equal(req.url,"/v1/videos/v42/content");res.writeHead(200,{"Content-Type":"video/mp4"});res.end(mp4);}
    },async(base,transport,calls)=>{
      await store(draft(op),async(save,load)=>{
        const videoInput:MediaInput={...input,duration:6,...(op==="video.first_frame"?{references:[{mime:"image/png",bytes:png}]}:{})};
        await submitMediaJob(load(),caps,videoInput,base,transport,save);
        assert.equal((await pollMediaJob(load(),base,transport,save)).job.state,"running");
        assert.equal((await pollMediaJob(load(),base,transport,save)).job.state,"succeeded");
        const downloaded=await downloadMediaBytes(load(),base,undefined,transport);
        assert.deepEqual(downloaded.bytes,mp4);assert.equal(downloaded.mime,"video/mp4");
        assert.equal(calls.filter(x=>x.method==="POST").length,1);
      });
    });
  });
}

test("concurrent stale draft and lost POST response never cause a second generation POST",async()=>{
  await fixture((req,res)=>{assert.equal(req.method,"POST");res.destroy();},async(base,transport,calls)=>{
    await store(draft("image.generate"),async(save,load)=>{
      const original=load();
      const a=submitMediaJob(original,caps,input,base,transport,save);
      const b=submitMediaJob(original,caps,input,base,transport,save);
      const both=await Promise.allSettled([a,b]);
      assert.equal(both.filter(x=>x.status==="fulfilled").length,1);
      assert.equal(load().state,"uncertain");assert.equal(calls.length,1);
      await assert.rejects(submitMediaJob(load(),caps,input,base,transport,save),/already started/);
      assert.equal(calls.length,1);
    });
  });
});

test("reject invalid references, duration, unauthorized operation, and unsupported base before network",async()=>{
  await fixture((_req,_res)=>{throw Error("unexpected HTTP request");},async(base,transport,calls)=>{
    const noop:SaveMediaJob=async()=>{throw Error("unexpected save");};
    await assert.rejects(submitMediaJob(draft("image.edit"),caps,{...input,references:[{mime:"image/png",bytes:new Uint8Array([1,2])}]},base,transport,noop),/unsupported image/);
    await assert.rejects(submitMediaJob(draft("video.generate"),caps,{...input,duration:31},base,transport,noop),/duration/);
    await assert.rejects(submitMediaJob(draft("image.generate"),{...caps,enabled:[]},input,base,transport,noop),/not authorized/);
    await assert.rejects(submitMediaJob(draft("image.generate"),caps,input,base+"/wrong",transport,noop),/base path/);
    assert.equal(calls.length,0);
  });
});

test("mismatched remote ID, cross-origin result, malformed JSON and redirected POST cannot become success",async()=>{
  for(const mode of ["mismatch","external","malformed","redirect"]){
    await fixture((req,res)=>{
      if(mode==="mismatch"){
        if(req.method==="POST")json(res,{id:"known",status:"queued"},202);
        else json(res,{id:"other",status:"completed",url:"/v1/media/no.png"});
      }else if(mode==="external")json(res,{data:[{url:"https://example.invalid/v1/media/no.png"}]});
      else if(mode==="malformed"){res.writeHead(200,{"Content-Type":"text/html"});res.end("<html>bad</html>");}
      else{res.writeHead(302,{Location:"/v1/images/generations"});res.end();}
    },async(base,transport,calls)=>{
      await store(draft("image.generate"),async(save,load)=>{
        await submitMediaJob(load(),{...caps,asyncImageTasks:mode==="mismatch"},input,base,transport,save);
        if(mode==="mismatch")await pollMediaJob(load(),base,transport,save);
        assert.equal(load().state,"uncertain");
        assert.equal(calls.filter(x=>x.method==="POST").length,1);
        await assert.rejects(downloadMediaBytes(load(),base,undefined,transport),/media not completed/);
      });
    });
  }
});

test("reject download MIME mismatch and oversized body; don't retry creation",async()=>{
  for(const mode of ["mime","magic","size"]){
    await fixture((req,res)=>{
      if(req.method==="POST")json(res,{data:[{url:"/v1/media/bad.png"}]});
      else{
        const headers:Record<string,string>={"Content-Type":mode==="mime"?"text/html":"image/png"};
        if(mode==="size")headers["Content-Length"]=String(17*1024*1024);
        res.writeHead(200,headers);res.end("not a PNG");
      }
    },async(base,transport,calls)=>{
      await store(draft("image.generate"),async(save,load)=>{
        await submitMediaJob(load(),caps,input,base,transport,save);
        await assert.rejects(downloadMediaBytes(load(),base,undefined,transport),mode==="mime"?/unexpected media/:mode==="magic"?/signature mismatch/:/too large/);
        assert.equal(calls.filter(x=>x.method==="POST").length,1);
      });
    });
  }
});

test("oversized chunked JSON and failure to save submitting state stop without replay",async()=>{
  await fixture((_req,res)=>{
    res.writeHead(200,{"Content-Type":"application/json"});
    // No Content-Length: the streaming byte limit must apply as well.
    res.write("{\"data\":\"");res.end("x".repeat(1024*1024+1)+"\"}");
  },async(base,transport,calls)=>{
    await store(draft("image.generate"),async(save,load)=>{
      const original=load();
      await assert.rejects(submitMediaJob(original,caps,input,base,transport,async()=>{throw Error("disk failure");}),/disk failure/);
      assert.equal(calls.length,0);
      const result=await submitMediaJob(original,caps,input,base,transport,save);
      assert.equal(result.job.state,"uncertain");assert.equal(calls.length,1);
    });
  });
});

test("poll transport failure preserves task identity; explicit remote failure is terminal",async()=>{
  let reads=0;
  await fixture((req,res)=>{
    if(req.method==="POST")json(res,{id:"v-fail",status:"queued"});
    else{
      assert.equal(req.url,"/v1/videos/v-fail");
      if(++reads===1)res.destroy();
      else json(res,{id:"v-fail",status:"failed"});
    }
  },async(base,transport,calls)=>{
    await store(draft("video.generate"),async(save,load)=>{
      await submitMediaJob(load(),caps,{...input,duration:6},base,transport,save);
      const interrupted=await pollMediaJob(load(),base,transport,save);
      assert.equal(interrupted.error,"transport");assert.equal(interrupted.job.remoteId,"v-fail");
      assert.equal(load().state,"queued");
      const terminal=await pollMediaJob(load(),base,transport,save);
      assert.equal(terminal.job.state,"failed");
      await assert.rejects(pollMediaJob(load(),base,transport,save),/cannot poll/);
      assert.equal(calls.filter(x=>x.method==="POST").length,1);
    });
  });
});
