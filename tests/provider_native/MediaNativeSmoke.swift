import Foundation

private struct SmokeError: Error {}
private func requireMedia(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  guard condition() else { print("FAIL "+message); throw SmokeError() }
}
private func draft(_ id:String,_ op:String) -> NativeMediaJob {
  NativeMediaJob(id:id,providerId:"fixture-provider",operation:op,state:"draft",createdAtMs:1234)
}
private func submitting(_ draft:NativeMediaJob,_ base:String)->NativeMediaJob{
  var s=draft;s.state="submitting";s.providerOrigin=base;return s
}
private func post(_ job:NativeMediaJob,_ path:String)->NativeMediaRequest{
  NativeMediaRequest(method:"POST",path:path,contentType:"application/json",body:Data("{\"model\":\"fixture\",\"prompt\":\"local fixture\"}".utf8),idempotencyKey:job.id)
}
private func get(_ path:String)->NativeMediaRequest{NativeMediaRequest(method:"GET",path:path)}
private func rejecting<T>(_ work: () throws -> T) -> Bool {
  do { _ = try work(); return false } catch { return true }
}
private func rejectingAsync<T>(_ work: () async throws -> T) async -> Bool {
  do { _ = try await work(); return false } catch { return true }
}

@main struct MediaNativeSmoke {
  static func main() async throws {
    let args=CommandLine.arguments
    try requireMedia(args.count==2 && args[1].hasPrefix("http://127.0.0.1:"),"loopback fixture only")
    let base=args[1]
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("muse-media-"+UUID().uuidString,isDirectory:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let store=try NativeMediaJobStore(root:root)
    let usageRoot=root.appendingPathComponent("usage",isDirectory:true)
    let mediaUsage=NativeMediaUsageTracker(root:usageRoot)
    let native=try NativeMediaTransport(providerId:"fixture-provider",base:base,key:"fixture-not-a-real-key",usage:mediaUsage)
    let d=draft("swift-video","video.generate")
    try store.create(d)
    let sub=submitting(d,base)
    try requireMedia(rejecting{try store.load("../bad")},"unsafe job id")
    let denied=await rejectingAsync{try await native.submitOnce(store:store,draft:d,submitting:sub,request:post(d,"/v1/chat/completions"))}
    try requireMedia(denied,"unknown route rejected")
    var wrong=sub;wrong.providerOrigin="https://different.example"
    let wrongBinding=await rejectingAsync{try await native.submitOnce(store:store,draft:d,submitting:wrong,request:post(d,"/v1/videos"))}
    try requireMedia(wrongBinding,"wrong provider binding")
    let before=try store.load(d.id);try requireMedia(before==d,"preflight failure leaves draft")
    async let first = native.submitOnce(store:store,draft:d,submitting:sub,request:post(d,"/v1/videos"))
    // Swift's async let error can cancel siblings; use a captured independent task for duplicate.
    let duplicate = Task {
      do { return try await native.submitOnce(store:store,draft:d,submitting:sub,request:post(d,"/v1/videos")).status == 200 }
      catch { return false }
    }
    // Either caller can win the lock: count outcomes instead of assuming order.
    let firstOk:Bool
    do {let r=try await first; firstOk=r.status==200} catch {firstOk=false}
    let secondOk=await duplicate.value
    try requireMedia(firstOk != secondOk,"exactly one submit result")
    let reopened=try NativeMediaJobStore(root:root)
    let stored=try reopened.load(d.id);try requireMedia(stored==sub,"submitting persisted across reopen")
    try requireMedia(rejecting{try reopened.compareAndSet(d,sub)},"stale draft rejected")
    print("PASS Swift native atomic CAS and provider binding")

    var queued=sub;queued.state="queued";queued.remoteId="remote";queued.pollPath="/v1/videos/remote";queued.contentPath="/v1/videos/remote/content"
    try store.compareAndSet(sub,queued)
    var changed=queued;changed.remoteId="other";changed.pollPath="/v1/videos/other";changed.contentPath="/v1/videos/other/content"
    try requireMedia(rejecting{try store.compareAndSet(queued,changed)},"remote ID immutable")
    let lock=root.appendingPathComponent(d.id+".lock")
    try Data("stale".utf8).write(to:lock)
    var running=queued;running.state="running"
    try requireMedia(rejecting{try store.compareAndSet(queued,running)},"stale lock fails closed")
    try FileManager.default.removeItem(at:lock)
    let poll=try await native.read(store:store,job:queued,request:get("/v1/videos/remote"))
    try requireMedia(poll.status==429 && poll.retryAfter=="7200" && poll.body.isEmpty,"429 without raw body")
    print("PASS Swift native remote identity and rate-limit response")

    let red=draft("swift-redirect","video.generate");try store.create(red);let redSub=submitting(red,base)
    let redirected=try await native.submitOnce(store:store,draft:red,submitting:redSub,request:post(red,"/v1/videos"))
    try requireMedia(redirected.status==302 && redirected.body.isEmpty,"redirect not followed")
    print("PASS Swift native no redirects")

    let im=draft("swift-image","image.generate");try store.create(im);let imSub=submitting(im,base)
    let image=try await native.submitOnce(store:store,draft:im,submitting:imSub,request:post(im,"/v1/images/generations"))
    try requireMedia(image.status==200,"image create")
    var done=imSub;done.state="succeeded";done.resultPath="/v1/media/fixture.png";try store.compareAndSet(imSub,done)
    let bad=await rejectingAsync{try await native.read(store:store,job:done,request:get("/v1/media/other.png"))}
    try requireMedia(bad,"unknown media result rejected")
    let bytes=try await native.read(store:store,job:done,request:get("/v1/media/fixture.png"))
    try requireMedia(bytes.contentType=="image/png" && bytes.body.starts(with:[137,80,78,71,13,10,26,10]),"synthetic image signature")
    print("PASS Swift native bounded same-origin media read")
    try requireMedia(rejecting{try NativeMediaTransport(providerId:"fixture-provider",base:"http://192.168.1.1/v1",key:nil)},"unsafe HTTP denied")
    let caps=NativeMediaCapabilities(enabled:["image.generate","image.edit","video.generate","video.first_frame"],videoContent:true,idempotencyKey:true)
    var asyncCaps=caps;asyncCaps.asyncImages=true
    let input=NativeMediaInput(model:"fixture",prompt:"local fixture",aspectRatio:"16:9")
    let ref=NativeMediaReference(mime:"image/png",bytes:Data([137,80,78,71,13,10,26,10,0]))
    let seeded=try native.createDraft(store:store,operation:"image.generate",caps:caps)
    try requireMedia(seeded.providerOrigin==base && seeded.state=="draft","native draft binding")
    try requireMedia(rejecting{try native.createDraft(store:store,operation:"invalid",caps:caps)},"unapproved capability refused")
    let invalid=await rejectingAsync{try await native.submitJob(store:store,id:seeded.id,caps:NativeMediaCapabilities(enabled:[]),input:input)}
    try requireMedia(invalid,"unapproved submit refused")
    let im2=draft("coord-image","image.generate");try store.create(im2)
    let result=try await native.submitJob(store:store,id:im2.id,caps:caps,input:input)
    try requireMedia(result.job.state=="succeeded" && result.job.resultPath=="/v1/media/fixture.png","sync image parse")
    let replay=await rejectingAsync{try await native.submitJob(store:store,id:im2.id,caps:caps,input:input)}
    try requireMedia(replay,"coordinator refuses replay")
    let persisted=try Data(contentsOf:root.appendingPathComponent(im2.id+".json"))
    try requireMedia(!String(decoding:persisted,as:UTF8.self).contains("local fixture"),"prompt not persisted")
    let downloaded=try await native.downloadJob(store:store,id:im2.id)
    try requireMedia(downloaded.contentType=="image/png","coordinator image content")
    let edit=draft("coord-edit","image.edit");try store.create(edit)
    let missingRef=await rejectingAsync{try await native.submitJob(store:store,id:edit.id,caps:asyncCaps,input:input)}
    try requireMedia(missingRef,"edit requires image")
    var editInput=input;editInput.references=[ref]
    let editResult=try await native.submitJob(store:store,id:edit.id,caps:asyncCaps,input:editInput)
    try requireMedia(editResult.job.state=="queued" && editResult.job.pollPath=="/v1/images/tasks/edit-remote","async edit remote binding")
    let editDone=try await native.pollJob(store:store,id:edit.id)
    try requireMedia(editDone.job.state=="succeeded","async image completion")
    let asyncImage=draft("coord-async","image.generate");try store.create(asyncImage)
    let asyncResult=try await native.submitJob(store:store,id:asyncImage.id,caps:asyncCaps,input:input)
    try requireMedia(asyncResult.job.state=="queued" && asyncResult.job.remoteId=="async-remote","async image generation")
    let video=draft("coord-video","video.generate");try store.create(video)
    var videoInput=input;videoInput.duration=6
    let videoResult=try await native.submitJob(store:store,id:video.id,caps:caps,input:videoInput)
    try requireMedia(videoResult.job.state=="queued","video generation")
    let stopped=try store.setPolling(video.id,enabled:false)
    try requireMedia(stopped.state=="polling_stopped","local pause")
    let blocked=await rejectingAsync{try await native.pollJob(store:store,id:video.id)}
    try requireMedia(blocked,"paused job never polls")
    let restarted=try NativeMediaJobStore(root:root)
    let list=try restarted.list()
    try requireMedia(list.contains(stopped),"pause persists on reopen")
    let resumed=try restarted.setPolling(video.id,enabled:true)
    try requireMedia(resumed.state=="queued","local resume")
    let pollNow:UInt64=1_700_000_000_000
    let initiallyDue=try restarted.dueJobs(now:pollNow)
    try requireMedia(initiallyDue.isEmpty,"no auto polling without opt-in")
    let opted=try restarted.setAutoPoll(resumed,enabled:true)
    let consentDue=try restarted.dueJobs(now:pollNow)
    try requireMedia(consentDue==[opted],"explicit opt-in due")
    let throttled=try await native.pollJob(store:restarted,id:video.id,automatic:true,clock:{pollNow})
    try requireMedia(throttled.status==429 && throttled.retryAfterSeconds==7200 && throttled.job.remoteId==resumed.remoteId && throttled.job.pollNotBeforeMs==pollNow+7_200_000,"rate limit preserves identity and deadline")
    let scheduleReopened=try NativeMediaJobStore(root:root)
    let persistedSchedule=try scheduleReopened.load(video.id),earlyDue=try scheduleReopened.dueJobs(now:pollNow+7_199_999)
    try requireMedia(persistedSchedule==throttled.job && earlyDue.isEmpty,"cooldown persists after restart")
    let early=await rejectingAsync{try await native.pollJob(store:scheduleReopened,id:video.id,clock:{pollNow+1})}
    try requireMedia(early,"manual poll cannot bypass persistent Retry-After")
    let pausedAgain=try scheduleReopened.setPolling(video.id,enabled:false)
    let pausedDue=try scheduleReopened.dueJobs(now:pollNow+7_200_000)
    try requireMedia(pausedAgain.autoPoll==true && pausedDue.isEmpty,"pause excludes opted-in job")
    let resumedAgain=try scheduleReopened.setPolling(video.id,enabled:true)
    let resumedDue=try scheduleReopened.dueJobs(now:pollNow+7_200_000)
    try requireMedia(resumedAgain.pollNotBeforeMs==throttled.job.pollNotBeforeMs && resumedDue==[resumedAgain],"resume preserves cooldown")
    let videoDone=try await native.pollJob(store:scheduleReopened,id:video.id,automatic:true,clock:{pollNow+7_200_000})
    let completedDue=try scheduleReopened.dueJobs(now:pollNow+7_300_000)
    try requireMedia(videoDone.job.autoPoll==nil && videoDone.job.pollNotBeforeMs==nil && completedDue.isEmpty,"completed job cannot auto poll")
    print("PASS Swift persisted consent, rate limit, restart, pause and no early GET")
    try requireMedia(videoDone.job.state=="succeeded" && videoDone.job.contentPath=="/v1/videos/coord-video-remote/content","video content fallback")
    let videoBytes=try await native.downloadJob(store:restarted,id:video.id)
    try requireMedia(videoBytes.contentType=="video/mp4","coordinator video content")
    let frame=draft("coord-frame","video.first_frame");try store.create(frame)
    var frameInput=videoInput;frameInput.references=[ref]
    let frameResult=try await native.submitJob(store:store,id:frame.id,caps:caps,input:frameInput)
    try requireMedia(frameResult.job.state=="succeeded" && frameResult.job.resultPath=="/v1/media/fixture.mp4","first-frame video")
    let uncertain=draft("coord-uncertain","video.generate");try store.create(uncertain)
    let failed=try await native.submitJob(store:store,id:uncertain.id,caps:caps,input:videoInput)
    try requireMedia(failed.job.state=="uncertain" && failed.retryAfterSeconds==7200,"ambiguous POST never retry")
    let uncertainReplay=await rejectingAsync{try await native.submitJob(store:store,id:uncertain.id,caps:caps,input:videoInput)}
    try requireMedia(uncertainReplay,"uncertain submit cannot replay")
    print("PASS Swift typed coordinator four media operations, async submit, pause/reopen/resume, sanitized rate limit and no replay")

    let jobList=try dispatchNativeMediaMetadata(root:root,method:"mediaJobList",args:[]) as? [[String:Any]]
    try requireMedia(jobList?.contains(where:{$0["id"] as? String == asyncImage.id})==true,"local metadata list")
    let metaPaused=try dispatchNativeMediaMetadata(root:root,method:"mediaJobPause",args:[asyncImage.id]) as? [String:Any]
    try requireMedia(metaPaused?["state"] as? String=="polling_stopped","local metadata pause")
    let metaResumed=try dispatchNativeMediaMetadata(root:root,method:"mediaJobResume",args:[asyncImage.id]) as? [String:Any]
    try requireMedia(metaResumed?["state"] as? String=="queued","local metadata resume")
    try requireMedia(rejecting{try dispatchNativeMediaMetadata(root:root,method:"mediaJobSubmit",args:[asyncImage.id])},"no generation RPC")
    try requireMedia(rejecting{try dispatchNativeMediaMetadata(root:root,method:"mediaJobGet",args:["../bad"])},"unsafe id refused")
    try requireMedia(rejecting{try dispatchNativeMediaMetadata(root:root,method:"mediaJobList",args:[asyncImage.id])},"unexpected arguments refused")
    print("PASS Swift typed manager metadata router")
    try requireMedia(rejecting{try NativeMediaTransport.localProvider(id:"fixture-provider",base:"https://external.example/v1",auth:"none",key:"")},"external provider blocked")
    try requireMedia(rejecting{try NativeMediaTransport.localProvider(id:"fixture-provider",base:base,auth:"bearer",key:"")},"missing configured key blocked")
    try requireMedia(rejecting{try nativeMediaBridgeDraft([["providerId":"fixture-provider","operation":"image.generate","baseUrl":base]])},"renderer URL refused")
    let local=try NativeMediaTransport.localProvider(id:"fixture-provider",base:base,auth:"bearer",key:"fixture-not-a-real-key",usage:mediaUsage)
    let nativeDraft=try local.bridgeCreateDraft(store:store,args:nativeMediaBridgeDraft([["providerId":"fixture-provider","operation":"image.generate"]]))
    try requireMedia(nativeDraft.state=="draft" && nativeDraft.providerOrigin==base,"local draft provider binding")
    var hostDraft=draft("coord-host","image.generate");hostDraft.providerOrigin=base;try store.create(hostDraft)
    let submitArgs:[String:Any]=["id":hostDraft.id,"model":"fixture","prompt":"local fixture","aspectRatio":"16:9","references":[],"asyncImages":false,"videoContent":false,"idempotencyKey":true]
    var badArgs=submitArgs;badArgs["apiKey"]="bad"
    try requireMedia(rejecting{try nativeMediaBridgeSubmit([badArgs])},"raw credential field refused")
    badArgs=submitArgs;badArgs["videoContent"]=true
    try requireMedia(rejecting{try local.bridgePrepareSubmit(store:store,args:nativeMediaBridgeSubmit([badArgs]))},"wrong capability refused")
    let prepared=try local.bridgePrepareSubmit(store:store,args:nativeMediaBridgeSubmit([submitArgs]))
    let prior=try store.load(hostDraft.id)
    try requireMedia(prior==hostDraft && prepared.2.contains("one generation submission"),"preflight no write or request")
    // Isolated native fixture models an approved action; no UI dialog automation.
    let hostResult=try await local.submitJob(store:store,id:hostDraft.id,caps:prepared.1,input:prepared.0)
    try requireMedia(hostResult.job.state=="succeeded","configured loopback submission")
    try requireMedia(rejecting{try local.bridgePrepareSubmit(store:store,args:nativeMediaBridgeSubmit([submitArgs]))},"cannot replay approved job")
    print("PASS Swift local configured provider, strict arguments, preflight and single fixture POST")
    let resultFile=try await local.downloadResultFile(store:store,id:hostDraft.id)
    try requireMedia(resultFile.isDiskBacked && resultFile.fileExtension=="png" && resultFile.byteCount==69,"disk-backed bound result downloaded")
    let saveTarget=root.appendingPathComponent("saved-result.png")
    try resultFile.saveNew(to:saveTarget)
    let saved=try Data(contentsOf:saveTarget)
    try requireMedia(saved==Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6bsPAAJrAZJVXzQ1AAAAAElFTkSuQmCC")!,"saved bytes")
    try requireMedia(rejecting{try resultFile.saveNew(to:saveTarget)},"no overwrite")
    try requireMedia(rejecting{try resultFile.saveNew(to:root.appendingPathComponent("wrong.exe"))},"wrong extension rejected")
    let existing=root.appendingPathComponent("existing.png")
    try Data("keep".utf8).write(to:existing)
    try requireMedia(rejecting{try resultFile.saveNew(to:existing)},"existing file rejected")
    let unchanged=try Data(contentsOf:existing)
    try requireMedia(unchanged==Data("keep".utf8),"existing bytes preserved")
    let alias=root.appendingPathComponent("alias.png")
    try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:existing)
    try requireMedia(rejecting{try resultFile.saveNew(to:alias)},"symlink overwrite refused")
    let partial=NativeMediaResponse(status:206,contentType:"image/png",retryAfter:nil,body:saved)
    try requireMedia(rejecting{try NativeMediaResultFile(job:hostResult.job,response:partial)},"partial content rejected")
    let invalidFileResponse=NativeMediaResponse(status:200,contentType:"text/html",retryAfter:nil,body:saved)
    try requireMedia(rejecting{try NativeMediaResultFile(job:hostResult.job,response:invalidFileResponse)},"non-media MIME rejected")
    let videoFile=try await local.downloadResultFile(store:restarted,id:video.id)
    let videoTarget=root.appendingPathComponent("saved-result.mp4")
    try videoFile.saveNew(to:videoTarget)
    let videoSaved=try Data(contentsOf:videoTarget)
    try requireMedia(videoFile.isDiskBacked && videoFile.fileExtension=="mp4" && videoFile.byteCount>100 && videoSaved==videoBytes.body,"disk-backed video bytes saved")
    let previews=root.appendingPathComponent("preview-fixture",isDirectory:true)
    let cache=try NativeMediaPreviewCache(root:previews)
    let unrelated=previews.appendingPathComponent("notes.txt")
    try Data("keep".utf8).write(to:unrelated)
    for _ in 0..<8 {
      let cached=try cache.store(resultFile)
      let data=try Data(contentsOf:cached)
      try requireMedia(data==saved,"preview bytes preserved")
    }
    try requireMedia(rejecting{try cache.store(resultFile)},"preview quota")
    let cleared=try cache.clear()
    try requireMedia(cleared.removed==8 && cleared.remaining==0,"preview cache cleared")
    let kept=try Data(contentsOf:unrelated)
    let savedAgain=try Data(contentsOf:saveTarget)
    try requireMedia(kept==Data("keep".utf8) && savedAgain==saved,"unrelated file and saved copy untouched")
    try requireMedia(rejecting{try nativeMediaBridgeId([["id":hostDraft.id,"path":"/tmp/result.png"]])},"renderer path refused")
    try requireMedia(rejecting{try dispatchNativeMediaMetadata(root:root,method:"mediaJobSave",args:[hostDraft.id])},"metadata router no result RPC")
    print("PASS Swift bound result GET, safe new-file save and bounded selective preview cache")
    // All four rejected result GETs are issued once. A syntactically valid PNG prefix
    // must not cause partial or truncated wire responses to enter the 2xx ledger.
    for name in ["partial","range","truncated","oversized"] {
      let d=draft("integrity-"+name,"image.generate");try store.create(d)
      let sub=submitting(d,base);try store.compareAndSet(d,sub)
      var completed=sub;completed.state="succeeded";completed.resultPath="/v1/media/"+name+".png"
      try store.compareAndSet(sub,completed)
      let rejected=await rejectingAsync{try await native.downloadResultFile(store:store,id:d.id)}
      try requireMedia(rejected,"incomplete wire result rejected: "+name)
      let unchanged=try store.load(d.id)
      try requireMedia(unchanged==completed,"download failure does not change generation state")
    }
    // Multi-chunk transport-only MP4 fixture (padded for size, not playable).
    let largeCount=4*1024*1024
    let largeDraft=draft("large-result","video.generate");try store.create(largeDraft)
    let largeSub=submitting(largeDraft,base);try store.compareAndSet(largeDraft,largeSub)
    var largeDone=largeSub;largeDone.state="succeeded";largeDone.resultPath="/v1/media/large.mp4"
    try store.compareAndSet(largeSub,largeDone)
    do{
      let largeFile=try await native.downloadResultFile(store:store,id:largeDone.id)
      try requireMedia(largeFile.isDiskBacked && largeFile.byteCount==largeCount,"large disk-backed result")
      for name in ["large-a.mp4","large-b.mp4"]{
        let target=root.appendingPathComponent(name)
        try largeFile.saveNew(to:target)
        let data=try Data(contentsOf:target) // test only
        try requireMedia(data.count==largeCount && data.prefix(videoSaved.count)==videoSaved && data.dropFirst(videoSaved.count).allSatisfy{$0==0xa5},"large staged result preserved exactly")
      }
      let visible=try FileManager.default.contentsOfDirectory(atPath:root.appendingPathComponent("download-staging").path)
      try requireMedia(visible.isEmpty,"no named staging data while handle active")
    }
    let visible=try FileManager.default.contentsOfDirectory(atPath:root.appendingPathComponent("download-staging").path)
    try requireMedia(visible.isEmpty,"no named staging data after success or failure")
    print("PASS Swift disk-backed multi-chunk media, repeat save and unlinked staging")
    let observations=NativeMediaUsageTracker(root:usageRoot).snapshot()
    let generated=observations.rows.reduce(UInt64(0)){$0+$1.generation.attempts}
    let polled=observations.rows.reduce(UInt64(0)){$0+$1.poll.attempts}
    let downloadedCount=observations.rows.reduce(UInt64(0)){$0+$1.download.attempts}
    let limited=observations.rows.reduce(UInt64(0)){$0+$1.generation.rateLimited+$1.poll.rateLimited+$1.download.rateLimited}
    let rejectedDownloads=observations.rows.reduce(UInt64(0)){$0+$1.download.unconfirmed}
    let acceptedDownloads=observations.rows.reduce(UInt64(0)){$0+$1.download.validated2xx}
    let acceptedBytes=observations.rows.reduce(UInt64(0)){$0+$1.download.receivedBytes}
    try requireMedia(observations.available && generated==10 && polled==4 && downloadedCount==10 && limited==3,"exact observed request counts separated by operation")
    try requireMedia(rejectedDownloads==4 && acceptedDownloads==6 && acceptedBytes==UInt64(saved.count*3+videoSaved.count*2+largeCount),"only validated media contributes accepted bytes")
    try requireMedia(observations.rows.contains(where:{$0.model=="fixture"}) && observations.rows.contains(where:{$0.model==nil}),"model provenance and legacy unknown")
    let usageFile=usageRoot.appendingPathComponent("media-usage-ledger.json")
    let usageRaw=try String(contentsOf:usageFile,encoding:.utf8)
    try requireMedia(!usageRaw.contains("fixture-not-a-real-key") && !usageRaw.contains("local fixture") && !usageRaw.contains(base),"no secrets, prompts or URLs in ledger")
    try Data("corrupt".utf8).write(to:usageFile)
    let brokenUsage=NativeMediaUsageTracker(root:usageRoot)
    try requireMedia(!brokenUsage.snapshot().available,"corrupt ledger fails closed")
    brokenUsage.record(NativeMediaUsageObservation(providerId:"fixture-provider",model:"fixture",operation:"video.generate",kind:.generation,observedAtMs:1,elapsedMs:10,status:200,receivedBytes:0))
    let stillCorrupt=try Data(contentsOf:usageFile)
    try requireMedia(stillCorrupt==Data("corrupt".utf8),"corrupt ledger not overwritten")
    print("PASS Swift media usage exact counts, reload, privacy and corrupt ledger")
    print("PASS Swift media native smoke")
  }
}
