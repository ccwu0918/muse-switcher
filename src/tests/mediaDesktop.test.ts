import test from "node:test";
import assert from "node:assert/strict";
import {eligibleLocalMediaProvider,localMediaOrigin,validateMediaComposition,encodeMediaReferences,MEDIA_MIB} from "../shared/mediaDesktop";
const p={id:"local-1",name:"Mock",baseUrl:"http://127.0.0.1:8000/v1",model:"fixture",authMode:"bearer",hasCredential:true};

test("desktop media only lists configured numeric HTTP loopback providers",()=>{
  assert.equal(localMediaOrigin(p.baseUrl),"http://127.0.0.1:8000");
  assert.equal(localMediaOrigin("http://[::1]:8000/v1/"),"http://[::1]:8000");
  assert(eligibleLocalMediaProvider(p));
  assert(!eligibleLocalMediaProvider({...p,id:"official"}));
  assert(!eligibleLocalMediaProvider({...p,hasCredential:false}));
  assert(eligibleLocalMediaProvider({...p,authMode:"none",hasCredential:false}));
  for(const baseUrl of ["https://example.com/v1","http://localhost:8000/v1","http://192.168.1.1/v1","http://127.0.0.1:8000/other","http://127.0.0.1:8000/v1?key=x","http://user@127.0.0.1:8000/v1"]){
    assert(!eligibleLocalMediaProvider({...p,baseUrl}));
  }
});
test("media composition validates operation-specific references and input bounds",()=>{
  const ref={type:"image/png",size:100};
  validateMediaComposition("image.generate","fixture","prompt","16:9",6,[]);
  validateMediaComposition("video.generate","fixture","prompt","16:9",6,[]);
  validateMediaComposition("image.edit","fixture","prompt","16:9",6,[ref,ref]);
  validateMediaComposition("video.first_frame","fixture","prompt","16:9",6,[ref]);
  assert.throws(()=>validateMediaComposition("image.generate","fixture","prompt","16:9",6,[ref]));
  assert.throws(()=>validateMediaComposition("image.edit","fixture","prompt","16:9",6,[]));
  assert.throws(()=>validateMediaComposition("video.first_frame","fixture","prompt","16:9",6,[ref,ref]));
  assert.throws(()=>validateMediaComposition("video.generate","fixture","prompt","16:9",31,[]));
  assert.throws(()=>validateMediaComposition("image.generate","fixture","😀".repeat(5000),"16:9",6,[]));
  assert.throws(()=>validateMediaComposition("image.generate","bad\nmodel","prompt","16:9",6,[]));
  assert.throws(()=>validateMediaComposition("image.edit","fixture","prompt","16:9",6,[{type:"image/png",size:8*MEDIA_MIB+1}]));
  assert.throws(()=>validateMediaComposition("image.edit","fixture","prompt","16:9",6,[1,2,3].map(()=>({type:"image/png",size:8*MEDIA_MIB}))));
});
test("reference encoder sends bytes and MIME only, not names or paths",async()=>{
  const file=new File([new Uint8Array([137,80,78,71,13,10,26,10,0])],"private-local.png",{type:"image/png"});
  assert.deepEqual(await encodeMediaReferences([file]),[{mime:"image/png",base64:"iVBORw0KGgoA"}]);
  await assert.rejects(encodeMediaReferences([new File(["test"],"test.txt",{type:"text/plain"})]));
});
