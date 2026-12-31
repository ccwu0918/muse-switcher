import assert from "node:assert/strict";
import test from "node:test";
import { makeMediaJob, beginMediaCreate, markSubmissionUncertain, acceptRemoteTask, acceptSyncImage, pollMedia, applyRemoteStatus, stopMediaPolling, resumeMediaPolling, mediaContent, safeMuseMediaResult } from "../shared/providerMedia";
import type { MediaCapabilities } from "../shared/providerMedia";
const caps: MediaCapabilities = {enabled:["image.generate","image.edit","video.generate","video.first_frame"],asyncImageTasks:true,videoContent:true,idempotencyKey:true};
test("explicit capability and one create command; uncertain submission cannot replay", () => {
  const job=makeMediaJob("local-1","provider-1","video.generate",0);
  assert.throws(()=>beginMediaCreate(job,{...caps,enabled:[]}));
  const {job:pending,command}=beginMediaCreate(job,caps);
  assert.deepEqual(command,{kind:"create",method:"POST",path:"/v1/videos",encoding:"json",idempotencyKey:"local-1"});
  assert.throws(()=>beginMediaCreate(pending,caps));
  const uncertain=markSubmissionUncertain(pending);
  assert.throws(()=>beginMediaCreate(uncertain,caps));
});
test("sync image, multipart edit, and separately enabled async image route", () => {
  const sync=beginMediaCreate(makeMediaJob("a","p","image.generate",0),{...caps,asyncImageTasks:false,idempotencyKey:false});
  assert.equal(sync.command.path,"/v1/images/generations");
  assert.equal(sync.command.idempotencyKey,undefined);
  assert.equal(acceptSyncImage(sync.job).state,"succeeded");
  const edit=beginMediaCreate(makeMediaJob("b","p","image.edit",0),caps);
  assert.equal(edit.command.path,"/v1/images/edits");assert.equal(edit.command.encoding,"multipart");
  const async=beginMediaCreate(makeMediaJob("c","p","image.generate",0),caps);
  assert.equal(async.command.path,"/v1/images/tasks");
  assert.equal(pollMedia(acceptRemoteTask(async.job,"image_1",caps)).path,"/v1/images/tasks/image_1");
});
test("video polling is GET only; preserve remote ID through stop, resume and completion", () => {
  const initial=beginMediaCreate(makeMediaJob("id","p","video.first_frame",0),caps);
  let job=acceptRemoteTask(initial.job,"task_1",caps);
  assert.deepEqual(pollMedia(job),{kind:"poll",method:"GET",path:"/v1/videos/task_1"});
  job=applyRemoteStatus(job,"processing");
  const stopped=stopMediaPolling(job);
  assert.equal(stopped.remoteId,"task_1"); assert.throws(()=>pollMedia(stopped));
  job=resumeMediaPolling(stopped);assert.equal(job.state,"running");
  job=applyRemoteStatus(job,"succeeded");
  assert.deepEqual(mediaContent(job),{kind:"content",method:"GET",path:"/v1/videos/task_1/content"});
  assert.throws(()=>pollMedia(job));assert.throws(()=>beginMediaCreate(job,caps));
});
test("unknown state and wrong remote ID require reconciliation; no unsafe route", () => {
  const pending=beginMediaCreate(makeMediaJob("a","p","video.generate",0),caps).job;
  assert.throws(()=>acceptRemoteTask(pending,"../admin",caps));
  const remote=acceptRemoteTask(pending,"correct",caps);
  const uncertain=applyRemoteStatus(remote,"unrecognized");
  assert.equal(uncertain.state,"uncertain");
  assert.throws(()=>acceptRemoteTask(uncertain,"wrong",caps));
  assert.throws(()=>pollMedia({...remote,pollPath:"/admin/status"}));
  assert.equal(acceptRemoteTask(uncertain,"correct",caps).remoteId,"correct");
});
test("media result must be same-origin and within the explicit media route", () => {
  const base="http://127.0.0.1:18610/v1";
  assert.equal(safeMuseMediaResult(base,"/v1/media/sample.webp"),"http://127.0.0.1:18610/v1/media/sample.webp");
  for (const raw of ["https://example.invalid/v1/media/a.webp","/admin/status","/v1/media/a.webp?key=fixture","/v1/media/../admin","/v1/media/a.webp#fragment","http://user@127.0.0.1:18610/v1/media/a.webp"]) {
    assert.equal(safeMuseMediaResult(base,raw),null,raw);
  }
  assert.equal(safeMuseMediaResult("http://example.invalid/v1","/v1/media/a.webp"),null);
});
