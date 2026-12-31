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
    let native=try NativeMediaTransport(providerId:"fixture-provider",base:base,key:"fixture-not-a-real-key")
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
    print("PASS Swift media native smoke")
  }
}
