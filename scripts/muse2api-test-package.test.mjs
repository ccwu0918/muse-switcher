import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {checkUi,checkTree,checkMobile,checkFormat,collect,verify,packageNames} from './muse2api-test-package.mjs';
const sha='1234567890abcdef1234567890abcdef12345678';
function workspace(t){
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'muse-package-test-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  return dir;
}
function write(dir,rel,content){
  const p=path.join(dir,rel);fs.mkdirSync(path.dirname(p),{recursive:true});fs.writeFileSync(p,content);return p;
}
function fakeInstallers(dir){
  const deb=Buffer.alloc(256);deb.write('!<arch>\n');
  const img=Buffer.alloc(256);Buffer.from([0x7f,0x45,0x4c,0x46,2,1]).copy(img);img.write('AI',8);img[10]=2;img.writeUInt16LE(0x3e,18);
  return [write(dir,'test.deb',deb),write(dir,'test.AppImage',img)];
}
test('UI markers and mobile assets must be present',t=>{
  const root=workspace(t),ui=path.join(root,'ui'),mobile=path.join(root,'mobile');
  write(ui,'index.html','ui');write(ui,'assets/ui.js','Confirm next generation; API media gallery; Prepare local batch (no requests)');
  write(mobile,'index.html','mobile');write(mobile,'assets/mobile.js','js');write(mobile,'assets/mobile.css','css');
  checkUi(ui,mobile);
  write(ui,'assets/ui.js','old bundle');assert.throws(()=>checkUi(ui,mobile),/Missing API/);
});
test('resource bytes and exact mobile tree checked; duplicate match rejected',async t=>{
  const dir=workspace(t),source=path.join(dir,'source'),unpacked=path.join(dir,'unpacked'),target=path.join(unpacked,'usr/lib/app/mobile');
  write(source,'index.html','html');write(source,'assets/app.js','js');fs.cpSync(source,target,{recursive:true});
  assert.equal(await checkTree(source,target),2);await checkMobile(source,unpacked);
  write(target,'assets/app.js','bad');await assert.rejects(checkTree(source,target),/differs/);await assert.rejects(checkMobile(source,unpacked),/found 0/);
  write(target,'assets/app.js','js');fs.cpSync(source,path.join(unpacked,'duplicate/mobile'),{recursive:true});
  await assert.rejects(checkMobile(source,unpacked),/found 2/);
});
test('resource tree rejects target symlink where supported',async t=>{
  const dir=workspace(t),source=path.join(dir,'source'),target=path.join(dir,'target');
  write(source,'assets/app.js','js');fs.mkdirSync(target);
  try{fs.symlinkSync(path.join(source,'assets'),path.join(target,'assets'),'junction');}catch(e){if(['EPERM','EACCES','ENOSYS'].includes(e.code))return t.skip('symlink not permitted');throw e;}
  await assert.rejects(checkTree(source,target),/ordinary directory/);
});
test('package identity and format checks reject invalid data',t=>{
  const dir=workspace(t),[deb,img]=fakeInstallers(dir);
  assert.equal(checkFormat(deb,'.deb'),256);assert.equal(checkFormat(img,'.AppImage'),256);
  assert.throws(()=>checkFormat(deb,'.AppImage'),/Not a type-2/);
  assert.throws(()=>packageNames('linux','arm64','1.9.13',sha),/Invalid build/);
  assert.throws(()=>packageNames('linux','x64','../bad',sha),/Invalid build/);
  const exe=Buffer.alloc(256);exe.write('MZ');exe.writeUInt32LE(128,60);exe.write('PE\0\0',128);exe.writeUInt16LE(0x14c,132);
  assert.equal(checkFormat(write(dir,'a.exe',exe),'.exe'),256);
  const dmg=Buffer.alloc(1024);dmg.write('koly',512);assert.equal(checkFormat(write(dir,'a.dmg',dmg),'.dmg'),1024);
  const zip=Buffer.alloc(256);zip.write('PK\x03\x04');assert.equal(checkFormat(write(dir,'a.zip',zip),'.zip'),256);
  exe.writeUInt32LE(0xffffffff,60);assert.throws(()=>checkFormat(write(dir,'bad.exe',exe),'.exe'),/Invalid PE/);
});
test('artifact manifest covers exact file set and detects checksum/byte tampering',async t=>{
  const dir=workspace(t),inputFiles=fakeInstallers(dir),outDir=path.join(dir,'out');
  const identity={platform:'linux',arch:'x64',version:'1.9.13',sha,runId:'123',runAttempt:'1',inputFiles,outDir};
  const meta=await collect(identity);assert.equal(meta.kind,'test-only');assert.equal(meta.commit,sha);
  assert.equal((await verify(outDir)).packages.length,2);
  await assert.rejects(collect(identity),/EEXIST/);
  const sums=path.join(outDir,'SHA256SUMS'),original=fs.readFileSync(sums);fs.appendFileSync(sums,'extra');
  await assert.rejects(verify(outDir),/SHA256SUMS mismatch/);fs.writeFileSync(sums,original);
  const file=path.join(outDir,meta.packages[0].file);const data=fs.readFileSync(file);data[100]=1;fs.writeFileSync(file,data);
  await assert.rejects(verify(outDir),/hash\/size mismatch/);
});
test('rejects mismatching extension, wrong count and extra files',async t=>{
  const dir=workspace(t),inputFiles=fakeInstallers(dir),outDir=path.join(dir,'out');
  const identity={platform:'linux',arch:'x64',version:'1.9.13',sha,runId:'123',runAttempt:'1',outDir};
  await assert.rejects(collect({...identity,inputFiles:inputFiles.toReversed()}),/extension\/order/);
  await assert.rejects(collect({...identity,inputFiles:[inputFiles[0]]}),/Wrong number/);
  await collect({...identity,inputFiles});write(outDir,'unexpected','bad');await assert.rejects(verify(outDir),/Unexpected\/missing/);
});
