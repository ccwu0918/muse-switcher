import Foundation
import Darwin

// Private native boundary. Do not expose as generic renderer/relay RPC.
private struct MediaNativeError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

private let mediaMiB = 1024 * 1024
private let mediaRecordLimit = 16 * 1024
private let mediaMaxSafeMs:UInt64=9_007_199_254_740_991
private let mediaPollIntervalMs:UInt64=15_000
private let mediaPollLeaseMs:UInt64=150_000
private let mediaPollFailureLimit:UInt8=8
func nativeMediaNowMs()throws->UInt64{
  let ms=Date().timeIntervalSince1970*1000
  guard ms>=0,ms<=Double(mediaMaxSafeMs) else{throw MediaNativeError("invalid clock")}
  return UInt64(ms)
}
private func activeNativePoll(_ state:String)->Bool{["queued","running"].contains(state)}
private func mediaPollDeadline(_ now:UInt64,_ delay:UInt64)->UInt64{min(mediaMaxSafeMs,now+delay)}
private func nativeRetrySeconds(_ raw:String?)->UInt32?{
  guard let raw,!raw.isEmpty,raw.utf8.allSatisfy({(48...57).contains($0)}) else{return nil}
  return UInt32(raw)
}
private func mediaId(_ s: String) -> Bool {
  !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
}
private func mediaAsset(_ s: String) -> Bool {
  guard s.hasPrefix("/v1/media/") else { return false }
  let name = String(s.dropFirst("/v1/media/".count))
  return !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 256 &&
    name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }
}
private func mediaOrigin(_ raw: String) throws -> String {
  guard let parts = URLComponents(string: raw),
        let scheme = parts.scheme?.lowercased(), let rawHost = parts.host?.lowercased(), !rawHost.isEmpty,
        parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
        ["", "/", "/v1", "/v1/"].contains(parts.percentEncodedPath) else { throw MediaNativeError("invalid provider origin") }
  let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
  guard host.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || [45,46,58].contains($0) }),
        scheme == "https" || (scheme == "http" && ["127.0.0.1","::1"].contains(host)),
        parts.port.map({ (1...65535).contains($0) }) ?? true else { throw MediaNativeError("invalid provider origin") }
  let formattedHost = host.contains(":") ? "[\(host)]" : host
  let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
  let result = "\(scheme)://\(formattedHost)\(port)"
  guard URL(string: result)?.host != nil else { throw MediaNativeError("invalid provider origin") }
  return result
}
private func mediaVideo(_ op: String) -> Bool { ["video.generate","video.first_frame"].contains(op) }
private func nativeMediaPoll(_ op: String, _ id: String) -> String {
  (mediaVideo(op) ? "/v1/videos/" : "/v1/images/tasks/") + id
}

struct NativeMediaJob: Codable, Equatable, Sendable {
  var id: String
  var providerId: String
  var operation: String
  var state: String
  var createdAtMs: UInt64
  var providerOrigin: String? = nil
  var model:String? = nil
  var remoteId: String? = nil
  var pollPath: String? = nil
  var contentPath: String? = nil
  var resultPath: String? = nil
  var resumedState: String? = nil
  var autoPoll:Bool? = nil
  var pollNotBeforeMs:UInt64? = nil
  var pollFailures:UInt8? = nil
  var pollError:String? = nil

  func validate() throws {
    guard mediaId(id), mediaId(providerId), createdAtMs <= 9_007_199_254_740_991,
      ["image.generate","image.edit","video.generate","video.first_frame"].contains(operation),
      ["draft","submitting","queued","running","succeeded","failed","uncertain","polling_stopped"].contains(state)
    else { throw MediaNativeError("invalid job identity or state") }
    if let model,nativeUsageModel(model) != model || state=="draft"{throw MediaNativeError("invalid stored model identifier")}
    if let o = providerOrigin {
      guard try mediaOrigin(o) == o else { throw MediaNativeError("noncanonical provider origin") }
    } else if state != "draft" { throw MediaNativeError("missing provider origin") }
    if let rid = remoteId {
      guard mediaId(rid), pollPath == nativeMediaPoll(operation,rid) else { throw MediaNativeError("invalid remote identity or route") }
      if let c=contentPath {
        guard mediaVideo(operation), c == nativeMediaPoll(operation,rid)+"/content" else { throw MediaNativeError("invalid content path") }
      }
    } else if pollPath != nil || contentPath != nil { throw MediaNativeError("missing remote identity") }
    if ["queued","running","polling_stopped"].contains(state), remoteId == nil { throw MediaNativeError("missing remote identity") }
    if ["draft","submitting"].contains(state), remoteId != nil { throw MediaNativeError("unexpected remote identity") }
    if let result=resultPath, state != "succeeded" || !mediaAsset(result) { throw MediaNativeError("invalid result path") }
    if state == "succeeded", resultPath == nil, contentPath == nil { throw MediaNativeError("missing completed result") }
    if state == "polling_stopped" {
      guard resumedState == "queued" || resumedState == "running" else { throw MediaNativeError("invalid paused state") }
    } else if resumedState != nil { throw MediaNativeError("unexpected paused state") }
    let pollable=activeNativePoll(state)||state=="polling_stopped"
    guard (pollable || (autoPoll==nil && pollNotBeforeMs==nil && pollFailures==nil && pollError==nil)),
      (pollNotBeforeMs ?? 0)<=mediaMaxSafeMs,(pollFailures ?? 0)<=mediaPollFailureLimit,
      pollError.map({["transport","rate_limit","http","retry_after_unrecognized"].contains($0)}) ?? true
    else{throw MediaNativeError("invalid polling schedule")}
  }
}

private func validateNativeMediaTransition(_ old: NativeMediaJob, _ next: NativeMediaJob) throws {
  try old.validate(); try next.validate()
  guard old.id == next.id, old.providerId == next.providerId, old.operation == next.operation, old.createdAtMs == next.createdAtMs,
        old.state=="draft" || old.model==next.model,
        old.providerOrigin == nil || old.providerOrigin == next.providerOrigin,
        old.remoteId == nil || old.remoteId == next.remoteId,
        old.pollPath == nil || old.pollPath == next.pollPath,
        old.contentPath == nil || old.contentPath == next.contentPath else { throw MediaNativeError("immutable job identity changed") }
  let allowed: Bool
  switch old.state {
  case "draft": allowed = next.state == "submitting"
  case "submitting": allowed = ["queued","running","succeeded","failed","uncertain"].contains(next.state)
  case "queued": allowed = ["queued","running","succeeded","failed","uncertain","polling_stopped"].contains(next.state)
  case "running": allowed = ["running","succeeded","failed","uncertain","polling_stopped"].contains(next.state)
  case "polling_stopped": allowed = old.resumedState == next.state || (next.state=="polling_stopped" && next.resumedState==old.resumedState)
  default: allowed = false
  }
  guard allowed else { throw MediaNativeError("illegal media job transition") }
  if next.state == "polling_stopped", old.state != "polling_stopped", next.resumedState != old.state { throw MediaNativeError("incorrect resume state") }
}

/// Exclusive per-job lock + atomic rename. Stale crash lock fails closed.
final class NativeMediaJobStore: @unchecked Sendable {
  private let root: URL
  init(root: URL) throws {
    guard root.isFileURL else { throw MediaNativeError("invalid media job directory") }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let values=try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else { throw MediaNativeError("invalid job directory") }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    self.root=root
  }
  fileprivate func makeDownloadStage()throws->NativeMediaDownloadStage{
    let staging=root.appendingPathComponent("download-staging",isDirectory:true)
    _=try NativeMediaJobStore(root:staging)
    return try NativeMediaDownloadStage(root:staging)
  }
  private func path(_ id: String, _ suffix: String) throws -> URL {
    guard mediaId(id) else { throw MediaNativeError("invalid job identity") }
    return root.appendingPathComponent(id+suffix)
  }
  private func locked<T>(_ id: String, _ body: () throws -> T) throws -> T {
    let file=try path(id,".lock")
    let fd=file.path.withCString { Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,mode_t(0o600)) }
    guard fd >= 0 else { throw MediaNativeError("job locked or lock unavailable") }
    defer { _=Darwin.close(fd); _=file.path.withCString { Darwin.unlink($0) } }
    return try body()
  }
  func load(_ id: String) throws -> NativeMediaJob {
    let file=try path(id,".json")
    let values=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
          let size=values.fileSize, size <= mediaRecordLimit else { throw MediaNativeError("invalid job record") }
    let h=try FileHandle(forReadingFrom:file)
    defer { try? h.close() }
    let bytes=try h.read(upToCount:mediaRecordLimit+1) ?? Data()
    guard bytes.count <= mediaRecordLimit,
      let object=try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
      Set(object.keys).isSubset(of:Set(["id","providerId","operation","state","createdAtMs","providerOrigin","model","remoteId","pollPath","contentPath","resultPath","resumedState","autoPoll","pollNotBeforeMs","pollFailures","pollError"]))
    else { throw MediaNativeError("invalid job record") }
    let result=try JSONDecoder().decode(NativeMediaJob.self,from:bytes)
    try result.validate()
    guard result.id == id else { throw MediaNativeError("job identity mismatch") }
    return result
  }
  private func write(_ job: NativeMediaJob) throws {
    let target=try path(job.id,".json")
    let tmp=root.appendingPathComponent(job.id+"."+UUID().uuidString+".tmp")
    let bytes=try JSONEncoder().encode(job)
    guard bytes.count <= mediaRecordLimit else { throw MediaNativeError("job record too large") }
    let fd=tmp.path.withCString { Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,mode_t(0o600)) }
    guard fd >= 0 else { throw MediaNativeError("cannot write media job") }
    defer { _=tmp.path.withCString { Darwin.unlink($0) } }
    let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    do {
      try handle.write(contentsOf:bytes)
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      throw MediaNativeError("cannot synchronize media job")
    }
    let renamed=tmp.path.withCString { source in target.path.withCString { destination in Darwin.rename(source,destination) } }
    guard renamed == 0 else { throw MediaNativeError("atomic media job write failed") }
    let dirFD=root.path.withCString { Darwin.open($0,O_RDONLY) }
    guard dirFD >= 0 else { throw MediaNativeError("cannot sync media job directory") }
    defer { _=Darwin.close(dirFD) }
    guard Darwin.fsync(dirFD) == 0 else { throw MediaNativeError("cannot sync media job directory") }
  }
  func create(_ job: NativeMediaJob) throws {
    try job.validate()
    guard job.state=="draft" else { throw MediaNativeError("only draft can be created") }
    try locked(job.id) {
      let file=try path(job.id,".json")
      var info=stat()
      let status=file.path.withCString { Darwin.lstat($0,&info) }
      guard status != 0, errno == ENOENT else { throw MediaNativeError("job exists or cannot inspect job") }
      try write(job)
    }
  }
  func compareAndSet(_ expected: NativeMediaJob, _ next: NativeMediaJob) throws {
    try validateNativeMediaTransition(expected,next)
    try locked(expected.id) {
      guard try load(expected.id)==expected else { throw MediaNativeError("stale job state") }
      try write(next)
    }
  }
}

// Open then unlink before accepting bytes. The OS reclaims the inode even on
// process termination; all reads use the retained descriptor, never a path.
// Single writer until finish, then locked bounded copies to new destinations.
fileprivate final class NativeMediaDownloadStage:@unchecked Sendable {
  private let handle:FileHandle
  private let lock=NSLock()
  private(set) var count=0
  private(set) var prefix=Data()
  init(root:URL)throws{
    let path=root.appendingPathComponent("stage-"+UUID().uuidString+".part").path
    let fd=path.withCString{Darwin.open($0,O_RDWR|O_CREAT|O_EXCL,mode_t(0o600))}
    guard fd>=0 else{throw MediaNativeError("cannot create private media staging file")}
    guard path.withCString({Darwin.unlink($0)})==0 else{
      _=Darwin.close(fd);throw MediaNativeError("cannot unlink private media staging file")
    }
    handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
  }
  deinit{try? handle.close()}
  func append(_ data:Data)throws{
    prefix.append(contentsOf:data.prefix(max(0,12-prefix.count)))
    do{try handle.write(contentsOf:data)}
    catch{throw MediaNativeError("cannot write media staging file")}
    count+=data.count
  }
  func finish()throws{
    do{try handle.synchronize()}catch{throw MediaNativeError("cannot sync media staging file")}
  }
  func copy(to target:FileHandle,expected:Int)throws{
    lock.lock();defer{lock.unlock()}
    do{
      try handle.seek(toOffset:0)
      var copied=0
      while let chunk=try handle.read(upToCount:64*1024),!chunk.isEmpty{
        guard copied<=expected-chunk.count else{throw MediaNativeError("media staging length mismatch")}
        try target.write(contentsOf:chunk)
        copied+=chunk.count
      }
      guard copied==expected else{throw MediaNativeError("media staging length mismatch")}
    }catch let e as MediaNativeError{throw e}
    catch{throw MediaNativeError("cannot copy media staging file")}
  }
}

struct NativeMediaRequest: Sendable {
  var method: String
  var path: String
  var contentType: String? = nil
  var body: Data = Data()
  var idempotencyKey: String? = nil
}
struct NativeMediaResponse: Sendable {
  var status: Int
  var contentType: String?
  var retryAfter: String?
  var body: Data
}

private enum NativeMediaResponseKind { case json,image,video }
private func mediaMultipart(_ type: String) -> Bool {
  let prefix="multipart/form-data; boundary="
  guard type.hasPrefix(prefix) else { return false }
  let s=String(type.dropFirst(prefix.count))
  let extra=Set("'()+_,-./:=?".utf8)
  return !s.isEmpty && s.utf8.count<=70 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || extra.contains($0) }
}
private func validateMediaRequest(_ job: NativeMediaJob, _ req: NativeMediaRequest) throws -> NativeMediaResponseKind {
  try job.validate()
  if req.method=="POST" {
    let allowed: Bool
    switch job.operation {
    case "image.generate": allowed=["/v1/images/generations","/v1/images/tasks"].contains(req.path)
    case "image.edit": allowed=req.path=="/v1/images/edits"
    case "video.generate","video.first_frame": allowed=req.path=="/v1/videos"
    default: allowed=false
    }
    guard job.state=="submitting", allowed, !req.body.isEmpty, req.body.count<=24*mediaMiB,
          req.idempotencyKey==nil || req.idempotencyKey==job.id else { throw MediaNativeError("invalid media submission") }
    if job.operation=="image.edit" {
      guard let ct=req.contentType, mediaMultipart(ct) else { throw MediaNativeError("invalid multipart type") }
    } else {
      guard req.contentType=="application/json", let object=try? JSONSerialization.jsonObject(with:req.body), object is [String:Any] else { throw MediaNativeError("invalid media JSON") }
    }
    return .json
  }
  guard req.method=="GET", req.body.isEmpty, req.contentType==nil, req.idempotencyKey==nil else { throw MediaNativeError("unsupported media request") }
  if ["queued","running"].contains(job.state), job.pollPath==req.path { return .json }
  if job.state=="succeeded", job.resultPath==req.path || job.contentPath==req.path { return mediaVideo(job.operation) ? .video : .image }
  throw MediaNativeError("invalid media read route")
}
private func mediaSignature(_ mime: String, _ data: Data) -> Bool {
  let bytes=Array(data.prefix(12))
  switch mime {
  case "application/json": return true
  case "image/png": return bytes.starts(with:[137,80,78,71,13,10,26,10])
  case "image/jpeg": return bytes.starts(with:[255,216,255])
  case "image/webp": return bytes.count>=12 && bytes.prefix(4).elementsEqual("RIFF".utf8) && bytes.suffix(4).elementsEqual("WEBP".utf8)
  case "video/mp4": return bytes.count>=8 && bytes[4..<8].elementsEqual("ftyp".utf8)
  default:return false
  }
}
private final class MediaNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
final class NativeMediaTransport: @unchecked Sendable {
  private let providerId: String
  private let origin: String
  private let key: String?
  private let usage:NativeMediaUsageTracker?
  init(providerId: String, base: String, key: String?,usage:NativeMediaUsageTracker?=nil) throws {
    guard mediaId(providerId) else { throw MediaNativeError("invalid provider identity") }
    if let key {
      guard !key.isEmpty, key.utf8.count<=4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw MediaNativeError("invalid provider credential") }
    }
    self.providerId=providerId; self.origin=try mediaOrigin(base); self.key=key;self.usage=usage
  }
  private func binding(_ job: NativeMediaJob,_ req: NativeMediaRequest) throws -> NativeMediaResponseKind {
    let kind=try validateMediaRequest(job,req)
    guard job.providerId==providerId,job.providerOrigin==origin else { throw MediaNativeError("provider binding changed") }
    return kind
  }
  // The native store is the one owner of the pre-POST CAS, not a second UI write.
  func submitOnce(store: NativeMediaJobStore, draft: NativeMediaJob, submitting: NativeMediaJob, request: NativeMediaRequest) async throws -> NativeMediaResponse {
    guard draft.state=="draft",submitting.state=="submitting",request.method=="POST" else { throw MediaNativeError("invalid submission transition") }
    _=try binding(submitting,request)
    try store.compareAndSet(draft,submitting)
    return try await execute(submitting,request)
  }
  func read(store: NativeMediaJobStore, job: NativeMediaJob, request: NativeMediaRequest) async throws -> NativeMediaResponse {
    guard request.method=="GET",try store.load(job.id)==job else { throw MediaNativeError("invalid or stale read") }
    return try await execute(job,request)
  }
  private func execute(_ job: NativeMediaJob, _ request: NativeMediaRequest,stage:NativeMediaDownloadStage?=nil) async throws -> NativeMediaResponse {
    let kind=try binding(job,request)
    if stage != nil && job.state != "succeeded"{throw MediaNativeError("media staging requires a result GET")}
    let requestKind:NativeMediaRequestKind=request.method=="POST" ? .generation : job.state=="succeeded" ? .download : .poll
    let started=DispatchTime.now().uptimeNanoseconds
    var response:NativeMediaResponse?
    defer{
      if let usage,let now=try? nativeMediaNowMs(){
        usage.record(NativeMediaUsageObservation(providerId:job.providerId,model:job.model,operation:job.operation,
          kind:requestKind,observedAtMs:now,elapsedMs:(DispatchTime.now().uptimeNanoseconds-started)/1_000_000,
          status:response?.status,receivedBytes:UInt64(response.map{(200..<300).contains($0.status) ? (stage?.count ?? $0.body.count) : 0} ?? 0)))
      }
    }
    let result=try await executeWire(job,request,kind,stage:stage);response=result;return result
  }
  private func executeWire(_ job:NativeMediaJob,_ request:NativeMediaRequest,_ kind:NativeMediaResponseKind,stage:NativeMediaDownloadStage?) async throws -> NativeMediaResponse {
    let expected=origin+request.path
    guard let url=URL(string:expected) else { throw MediaNativeError("invalid media URL") }
    var req=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:120)
    req.httpMethod=request.method
    req.setValue("no-store",forHTTPHeaderField:"Cache-Control")
    switch kind {
    case .json:req.setValue("application/json",forHTTPHeaderField:"Accept")
    case .image:req.setValue("image/png, image/jpeg, image/webp",forHTTPHeaderField:"Accept")
    case .video:req.setValue("video/mp4",forHTTPHeaderField:"Accept")
    }
    let isMediaResult=job.state=="succeeded"
    if isMediaResult{req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")}
    if let key{req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")}
    if let ct=request.contentType{req.setValue(ct,forHTTPHeaderField:"Content-Type")}
    if let id=request.idempotencyKey{req.setValue(id,forHTTPHeaderField:"Idempotency-Key")}
    if request.method=="POST"{req.httpBody=request.body}
    let config=URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies=false;config.httpCookieStorage=nil;config.urlCredentialStorage=nil
    config.urlCache=nil;config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.connectionProxyDictionary=[:]
    config.timeoutIntervalForRequest=120;config.timeoutIntervalForResource=120
    let session=URLSession(configuration:config,delegate:MediaNoRedirect(),delegateQueue:nil)
    defer { session.invalidateAndCancel() }
    let exchange: (URLSession.AsyncBytes, URLResponse)
    do { exchange=try await session.bytes(for:req) }
    catch { throw MediaNativeError("media transport failed") }
    let (stream,raw)=exchange
    guard let response=raw as? HTTPURLResponse,response.url?.absoluteString==expected else { throw MediaNativeError("unexpected response origin or route") }
    let retry=response.value(forHTTPHeaderField:"Retry-After").flatMap { $0.utf8.count<=128 && $0.utf8.allSatisfy({ $0<128 }) ? $0 : nil }
    guard (200..<300).contains(response.statusCode) else { return NativeMediaResponse(status:response.statusCode,contentType:nil,retryAfter:retry,body:Data()) }
    // No range or resume request was made; partial success is not a usable result.
    if isMediaResult && (response.statusCode != 200 || response.value(forHTTPHeaderField:"Content-Range") != nil) {
      throw MediaNativeError("incomplete media response")
    }
    let mime=(response.value(forHTTPHeaderField:"Content-Type") ?? "").split(separator:";").first?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() ?? ""
    let limit: Int
    switch kind {
    case .json: guard mime=="application/json" else { throw MediaNativeError("unexpected response MIME") };limit=mediaMiB
    case .image:guard ["image/png","image/jpeg","image/webp"].contains(mime) else { throw MediaNativeError("unexpected response MIME") };limit=16*mediaMiB
    case .video:guard mime=="video/mp4" else { throw MediaNativeError("unexpected response MIME") };limit=64*mediaMiB
    }
    guard response.expectedContentLength<=Int64(limit) else { throw MediaNativeError("media response too large") }
    var body=Data(),chunk=Data(),count=0
    if stage != nil{chunk.reserveCapacity(64*1024)}
    do {
      for try await byte in stream {
        guard count<limit else { throw MediaNativeError("media response too large") }
        count+=1
        if let stage{
          chunk.append(byte)
          if chunk.count==64*1024{try Task.checkCancellation();try stage.append(chunk);chunk.removeAll(keepingCapacity:true)}
        }else{body.append(byte)}
      }
      try Task.checkCancellation()
      if let stage,!chunk.isEmpty{try stage.append(chunk)}
    } catch let e as MediaNativeError { throw e }
    catch { throw MediaNativeError("media response interrupted") }
    if isMediaResult && response.expectedContentLength>=0 && response.expectedContentLength != Int64(count) {
      throw MediaNativeError("media response length mismatch")
    }
    guard mediaSignature(mime,stage?.prefix ?? body) else { throw MediaNativeError("media signature mismatch") }
    try stage?.finish()
    return NativeMediaResponse(status:response.statusCode,contentType:mime,retryAfter:retry,body:body)
  }
}

// Typed coordinator: only a trusted application adapter supplies capability
// consent and configured provider credentials. Not an arbitrary RPC surface.
struct NativeMediaCapabilities: Sendable {
  var enabled: Set<String>
  var asyncImages: Bool = false
  var videoContent: Bool = false
  var idempotencyKey: Bool = false
}
struct NativeMediaReference: Sendable { var mime: String; var bytes: Data }
struct NativeMediaInput: Sendable {
  var model: String
  var prompt: String
  var aspectRatio: String
  var duration: Int? = nil
  var references: [NativeMediaReference] = []
}
struct NativeMediaOutcome: Codable, Sendable {
  var job: NativeMediaJob
  var status: Int?
  var retryAfterSeconds: UInt32?
  var error: String?
  init(_ job: NativeMediaJob, _ response: NativeMediaResponse? = nil, _ error: String? = nil) {
    self.job=job;self.status=response?.status;self.error=error
    self.retryAfterSeconds=nativeRetrySeconds(response?.retryAfter)
  }
}
private func mediaInputRequest(_ job:NativeMediaJob,_ caps:NativeMediaCapabilities,_ input:NativeMediaInput) throws -> NativeMediaRequest {
  guard job.state=="draft",caps.enabled.contains(job.operation) else {throw MediaNativeError("media capability not approved")}
  let model=input.model.trimmingCharacters(in:.whitespacesAndNewlines)
  guard !model.isEmpty,input.model.utf8.count<=128,!input.prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
        input.prompt.utf8.count<=16_384,["21:9","16:9","4:3","1:1","3:4","9:16"].contains(input.aspectRatio)
  else {throw MediaNativeError("invalid media input")}
  let count=input.references.count
  switch job.operation {
  case "image.edit": guard (1...4).contains(count) else {throw MediaNativeError("invalid reference count")}
  case "video.first_frame": guard count==1 else {throw MediaNativeError("invalid reference count")}
  default: guard count==0 else {throw MediaNativeError("invalid reference count")}
  }
  var total=0
  for ref in input.references {
    guard ref.bytes.count<=8*mediaMiB,["image/png","image/jpeg","image/webp"].contains(ref.mime),
          mediaSignature(ref.mime,ref.bytes) else {throw MediaNativeError("invalid image reference")}
    total+=ref.bytes.count
  }
  guard total<=16*mediaMiB else {throw MediaNativeError("reference size limit")}
  if mediaVideo(job.operation) {
    guard let duration=input.duration,(4...30).contains(duration) else {throw MediaNativeError("invalid video duration")}
  } else if input.duration != nil {throw MediaNativeError("unexpected duration")}
  let path:String,contentType:String,body:Data
  if job.operation=="image.edit" {
    let boundary="MuseMedia"+UUID().uuidString.replacingOccurrences(of:"-",with:"")
    let delimiter="--"+boundary
    guard !input.model.contains(delimiter),!input.prompt.contains(delimiter),
          !input.references.contains(where:{$0.bytes.range(of:Data(delimiter.utf8)) != nil})
    else {throw MediaNativeError("multipart delimiter collision")}
    var bytes=Data()
    func field(_ name:String,_ value:String) {
      bytes.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    field("model",model);field("prompt",input.prompt);field("size",input.aspectRatio);field("response_format","url")
    if caps.asyncImages {field("async","true")}
    for (i,ref) in input.references.enumerated() {
      let ext=ref.mime=="image/png" ? "png" : ref.mime=="image/jpeg" ? "jpg" : "webp"
      bytes.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"reference-\(i+1).\(ext)\"\r\nContent-Type: \(ref.mime)\r\n\r\n".utf8))
      bytes.append(ref.bytes);bytes.append(Data("\r\n".utf8))
    }
    bytes.append(Data("--\(boundary)--\r\n".utf8))
    path="/v1/images/edits";contentType="multipart/form-data; boundary="+boundary;body=bytes
  } else {
    var obj:[String:Any]=["model":model,"prompt":input.prompt]
    if mediaVideo(job.operation) {
      obj["duration"]=input.duration!;obj["aspect_ratio"]=input.aspectRatio
      if job.operation=="video.first_frame" {
        let ref=input.references[0]
        obj["images"]=[["url":"data:"+ref.mime+";base64,"+ref.bytes.base64EncodedString()]]
      }
      path="/v1/videos"
    }else{
      obj["size"]=input.aspectRatio;obj["response_format"]="url"
      path=caps.asyncImages ? "/v1/images/tasks" : "/v1/images/generations"
    }
    body=try JSONSerialization.data(withJSONObject:obj);contentType="application/json"
  }
  return NativeMediaRequest(method:"POST",path:path,contentType:contentType,body:body,idempotencyKey:caps.idempotencyKey ? job.id : nil)
}
private func nativeMediaResultPath(_ job:NativeMediaJob,_ payload:[String:Any])->String? {
  let result=payload["result"] as? [String:Any]
  let first=(payload["data"] as? [[String:Any]])?.first
  guard let raw=(payload["url"] as? String) ?? (result?["url"] as? String) ?? (first?["url"] as? String)
  else {return nil}
  let path:String
  if raw.hasPrefix("/") {path=raw}
  else if let origin=job.providerOrigin,raw.hasPrefix(origin){path=String(raw.dropFirst(origin.count))}
  else{return nil}
  return mediaAsset(path) ? path : nil
}
private func mediaUncertain(_ job:NativeMediaJob)->NativeMediaJob {
  var next=job;next.state="uncertain";return next
}
private func nativeMediaResponseJob(_ job:NativeMediaJob,_ data:Data,_ caps:NativeMediaCapabilities?)->NativeMediaJob {
  guard let payload=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else {return mediaUncertain(job)}
  var next=job
  let asset=nativeMediaResultPath(job,payload)
  let status=payload["status"] as? String
  if job.state=="submitting" {
    guard let caps else{return mediaUncertain(job)}
    if let rawId=payload["id"] {
      guard let rid=rawId as? String,mediaId(rid),mediaVideo(job.operation)||caps.asyncImages else {return mediaUncertain(job)}
      let path=nativeMediaPoll(job.operation,rid)
      next.remoteId=rid;next.pollPath=path;next.state="queued"
      if mediaVideo(job.operation)&&caps.videoContent {next.contentPath=path+"/content"}
    } else if !mediaVideo(job.operation),let asset,payload["status"]==nil || status=="succeeded" || status=="completed" {
      next.state="succeeded";next.resultPath=asset;return next
    } else{return mediaUncertain(job)}
  } else if let rid=payload["id"] {
    guard let id=rid as? String,id==job.remoteId else{return mediaUncertain(job)}
  }
  switch status {
  case nil where job.state=="submitting" && payload["status"]==nil:break
  case "queued","pending":break
  case "running","in_progress","processing":next.state="running"
  case "succeeded","completed":next.state=asset != nil || next.contentPath != nil ? "succeeded" : "uncertain"
  case "failed","cancelled":next.state="failed"
  default:next.state="uncertain"
  }
  if next.state=="succeeded" {
    next.resultPath=asset
  }
  return next
}
extension NativeMediaJobStore {
  func list() throws -> [NativeMediaJob] {
    let entries=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
    var jobs:[NativeMediaJob]=[]
    for file in entries where file.pathExtension=="json" {
      guard jobs.count<1000 else{throw MediaNativeError("media job list limit")}
      jobs.append(try load(file.deletingPathExtension().lastPathComponent))
    }
    return jobs.sorted{ $0.createdAtMs != $1.createdAtMs ? $0.createdAtMs > $1.createdAtMs : $0.id < $1.id }
  }
  // Pause local polling only. Do not promise remote cancellation.
  func setPolling(_ id:String,enabled:Bool) throws -> NativeMediaJob {
    let old=try load(id);var next=old
    if enabled {
      guard old.state=="polling_stopped",let state=old.resumedState else{throw MediaNativeError("media polling not paused")}
      next.state=state;next.resumedState=nil
    }else{
      guard ["queued","running"].contains(old.state) else{throw MediaNativeError("media polling not active")}
      next.state="polling_stopped";next.resumedState=old.state
    }
    try compareAndSet(old,next);return next
  }
  func setAutoPoll(_ old:NativeMediaJob,enabled:Bool)throws->NativeMediaJob{
    guard activeNativePoll(old.state)||(old.state=="polling_stopped" && !enabled) else{throw MediaNativeError("media polling not active")}
    var next=old;next.autoPoll=enabled ? true : nil
    try compareAndSet(old,next);return next
  }
  fileprivate static func providerWait(_ jobs:[NativeMediaJob],_ job:NativeMediaJob,_ now:UInt64)->Bool{
    jobs.contains{v in v.providerId==job.providerId && v.providerOrigin==job.providerOrigin &&
      ["rate_limit","retry_after_unrecognized"].contains(v.pollError ?? "") && (v.pollNotBeforeMs ?? 0)>now}
  }
  private func pollLockAbsent(_ id:String)->Bool{
    guard let url=try? path(id,".lock") else{return false}
    var info=stat()
    let code=url.path.withCString{Darwin.lstat($0,&info)}
    return code != 0 && errno==ENOENT
  }
  func dueJobs(now:UInt64)throws->[NativeMediaJob]{
    let jobs=try list()
    return jobs.filter{activeNativePoll($0.state) && $0.autoPoll==true && ($0.pollNotBeforeMs ?? 0)<=now &&
      !Self.providerWait(jobs,$0,now) && pollLockAbsent($0.id)}.sorted{a,b in
        let left=a.pollNotBeforeMs ?? 0,right=b.pollNotBeforeMs ?? 0
        if left != right{return left<right}
        if a.createdAtMs != b.createdAtMs{return a.createdAtMs<b.createdAtMs}
        return a.id<b.id
      }
  }
}
private func applyNativePollSchedule(_ job:inout NativeMediaJob,_ response:NativeMediaResponse?,_ now:UInt64){
  guard activeNativePoll(job.state) else{job.autoPoll=nil;job.pollNotBeforeMs=nil;job.pollFailures=nil;job.pollError=nil;return}
  if let r=response,(200..<300).contains(r.status){
    job.pollNotBeforeMs=mediaPollDeadline(now,mediaPollIntervalMs);job.pollFailures=nil;job.pollError=nil;return
  }
  let failures=min((job.pollFailures ?? 0)+1,mediaPollFailureLimit)
  job.pollFailures=failures
  let exponential=min(UInt64(15_000) << (failures-1),300_000)
  var delay:UInt64=exponential,error="transport",stop=false
  if let r=response{
    let parsed=nativeRetrySeconds(r.retryAfter)
    let unrecognized=r.retryAfter != nil && parsed==nil
    if r.status==429{
      delay=max(parsed.map{UInt64($0)*1000} ?? 60_000,exponential)
      error=unrecognized ? "retry_after_unrecognized" : "rate_limit";stop=unrecognized
    }else if r.status==408||(500..<600).contains(r.status){
      delay=max(parsed.map{UInt64($0)*1000} ?? 0,exponential);error="http";stop=unrecognized
    }else{delay=60_000;error="http";stop=true}
  }
  job.pollNotBeforeMs=mediaPollDeadline(now,delay);job.pollError=error
  if stop||failures>=mediaPollFailureLimit{job.autoPoll=nil}
}
extension NativeMediaTransport {
  func createDraft(store:NativeMediaJobStore,operation:String,caps:NativeMediaCapabilities) throws -> NativeMediaJob {
    guard caps.enabled.contains(operation) else{throw MediaNativeError("media capability not approved")}
    let ms=Date().timeIntervalSince1970*1000
    guard ms>=0,ms<=9_007_199_254_740_991 else{throw MediaNativeError("invalid clock")}
    let job=NativeMediaJob(id:UUID().uuidString,providerId:providerId,operation:operation,state:"draft",createdAtMs:UInt64(ms),providerOrigin:origin)
    try store.create(job);return job
  }
  // Own exactly one native pre-POST CAS. Do not chain the TS submit CAS here.
  func submitJob(store:NativeMediaJobStore,id:String,caps:NativeMediaCapabilities,input:NativeMediaInput) async throws -> NativeMediaOutcome {
    let draft=try store.load(id)
    let request=try mediaInputRequest(draft,caps,input)
    var begun=draft;begun.state="submitting";begun.providerOrigin=origin;begun.model=nativeUsageModel(input.model)
    _=try binding(begun,request)
    try store.compareAndSet(draft,begun)
    let outcome:NativeMediaOutcome
    do {
      let response=try await execute(begun,request)
      if (200..<300).contains(response.status) {
        let next=nativeMediaResponseJob(begun,response.body,caps)
        outcome=NativeMediaOutcome(next,response,next.state=="uncertain" ? "bad_response" : nil)
      }else{outcome=NativeMediaOutcome(mediaUncertain(begun),response,"http")}
    }catch{outcome=NativeMediaOutcome(mediaUncertain(begun),nil,"transport")}
    try store.compareAndSet(begun,outcome.job)
    return outcome
  }
  func checkAutoPoll(_ job:NativeMediaJob)throws{
    guard activeNativePoll(job.state),let path=job.pollPath else{throw MediaNativeError("media polling not active")}
    _=try binding(job,NativeMediaRequest(method:"GET",path:path))
  }
  func pollJob(store:NativeMediaJobStore,id:String,automatic:Bool=false,clock:()throws->UInt64=nativeMediaNowMs) async throws -> NativeMediaOutcome {
    let old=try store.load(id)
    guard activeNativePoll(old.state),let path=old.pollPath else{throw MediaNativeError("media polling not active")}
    let req=NativeMediaRequest(method:"GET",path:path)
    _=try binding(old,req)
    let now=try clock()
    let jobs=try store.list()
    guard (!automatic || old.autoPoll==true),(old.pollNotBeforeMs ?? 0)<=now,
      !NativeMediaJobStore.providerWait(jobs,old,now) else{throw MediaNativeError("media poll paused or waiting")}
    var claim=old;claim.pollNotBeforeMs=mediaPollDeadline(now,mediaPollLeaseMs)
    try store.compareAndSet(old,claim)
    let response=try? await read(store:store,job:claim,request:req)
    var next=claim
    if let r=response,(200..<300).contains(r.status){next=nativeMediaResponseJob(claim,r.body,nil)}
    applyNativePollSchedule(&next,response,max(try clock(),now))
    try store.compareAndSet(claim,next)
    let error:String?
    if let r=response{error = !(200..<300).contains(r.status) ? "http" : next.state=="uncertain" ? "bad_response" : nil}
    else{error="transport"}
    return NativeMediaOutcome(next,response,error)
  }
  func downloadJob(store:NativeMediaJobStore,id:String) async throws -> NativeMediaResponse {
    let job=try store.load(id)
    guard job.state=="succeeded",let path=job.resultPath ?? job.contentPath else {throw MediaNativeError("media not completed")}
    return try await read(store:store,job:job,request:NativeMediaRequest(method:"GET",path:path))
  }
}

// Manager-only local metadata router. No generation, network, Relay or MCP.
func dispatchNativeMediaMetadata(root:URL,method:String,args:[Any]) throws -> Any {
  let store=try NativeMediaJobStore(root:root)
  let encoder=JSONEncoder()
  if method=="mediaJobList",args.isEmpty {
    return try JSONSerialization.jsonObject(with:encoder.encode(store.list()))
  }
  guard args.count==1,let id=args[0] as? String,mediaId(id) else{throw MediaNativeError("invalid media metadata arguments")}
  let job:NativeMediaJob
  switch method {
  case "mediaJobGet":job=try store.load(id)
  case "mediaJobPause":job=try store.setPolling(id,enabled:false)
  case "mediaJobResume":job=try store.setPolling(id,enabled:true)
  case "mediaJobAutoStop":job=try store.setAutoPoll(store.load(id),enabled:false)
  default:throw MediaNativeError("unsupported media metadata method")
  }
  return try JSONSerialization.jsonObject(with:encoder.encode(job))
}

// Experimental manager-only loopback adapter. Credentials are resolved by
// AppController from the selected existing provider, never from bridge args.
struct NativeMediaBridgeDraft: Decodable {
  var providerId:String
  var operation:String
}
struct NativeMediaBridgeReference:Decodable {var mime:String;var base64:String}
struct NativeMediaBridgeSubmit:Decodable {
  var id:String
  var model:String
  var prompt:String
  var aspectRatio:String
  var duration:Int?
  var references:[NativeMediaBridgeReference]
  var asyncImages:Bool
  var videoContent:Bool
  var idempotencyKey:Bool
}
func nativeMediaBridgeDraft(_ args:[Any]) throws -> NativeMediaBridgeDraft{
  guard args.count==1,let obj=args[0] as? [String:Any],Set(obj.keys)==Set(["providerId","operation"])
  else{throw MediaNativeError("invalid media arguments")}
  return try JSONDecoder().decode(NativeMediaBridgeDraft.self,from:JSONSerialization.data(withJSONObject:obj))
}
func nativeMediaBridgeSubmit(_ args:[Any]) throws -> NativeMediaBridgeSubmit{
  let fields=Set(["id","model","prompt","aspectRatio","duration","references","asyncImages","videoContent","idempotencyKey"])
  let required=fields.subtracting(["duration"])
  guard args.count==1,let obj=args[0] as? [String:Any],Set(obj.keys).isSubset(of:fields),required.isSubset(of:Set(obj.keys)),
    let refs=obj["references"] as? [[String:Any]],refs.count<=4,refs.allSatisfy({Set($0.keys)==Set(["mime","base64"])})
  else{throw MediaNativeError("invalid media arguments")}
  return try JSONDecoder().decode(NativeMediaBridgeSubmit.self,from:JSONSerialization.data(withJSONObject:obj))
}
func nativeMediaBridgeId(_ args:[Any]) throws -> String{
  guard args.count==1,let id=args[0] as? String,mediaId(id) else{throw MediaNativeError("invalid media job identity")}
  return id
}
extension NativeMediaTransport{
  static func localProvider(id:String,base:String,auth:String,key:String,usage:NativeMediaUsageTracker?=nil) throws -> NativeMediaTransport{
    let canonical=try mediaOrigin(base)
    guard canonical.hasPrefix("http://") else{throw MediaNativeError("desktop media preview requires numeric HTTP loopback provider")}
    let credential:String?
    switch auth{
    case "none":credential=nil
    case "bearer" where !key.isEmpty:credential=key
    default:throw MediaNativeError("local media provider requires explicit authentication configuration")
    }
    return try NativeMediaTransport(providerId:id,base:canonical,key:credential,usage:usage)
  }
  func bridgeCreateDraft(store:NativeMediaJobStore,args:NativeMediaBridgeDraft) throws -> NativeMediaJob{
    guard args.providerId==providerId else{throw MediaNativeError("provider binding changed")}
    return try createDraft(store:store,operation:args.operation,caps:NativeMediaCapabilities(enabled:[args.operation]))
  }
  func bridgePrepareSubmit(store:NativeMediaJobStore,args:NativeMediaBridgeSubmit) throws -> (NativeMediaInput,NativeMediaCapabilities,String){
    let job=try store.load(args.id)
    guard job.providerId==providerId,job.providerOrigin==origin,job.state=="draft" else{throw MediaNativeError("invalid or stale media draft")}
    guard !args.model.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0) || [0x061c,0x200e,0x200f].contains($0.value) || (0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value)})
    else{throw MediaNativeError("invalid model name")}
    guard !(mediaVideo(job.operation)&&args.asyncImages),!(!mediaVideo(job.operation)&&args.videoContent)
    else{throw MediaNativeError("capability does not match media operation")}
    var refs:[NativeMediaReference]=[];var total=0
    guard args.references.count<=4 else{throw MediaNativeError("too many image references")}
    for ref in args.references {
      guard ref.base64.utf8.count<=((8*mediaMiB+2)/3)*4,let bytes=Data(base64Encoded:ref.base64)
      else{throw MediaNativeError("invalid reference encoding or size")}
      total+=bytes.count
      guard total<=16*mediaMiB else{throw MediaNativeError("reference size limit")}
      refs.append(NativeMediaReference(mime:ref.mime,bytes:bytes))
    }
    let input=NativeMediaInput(model:args.model,prompt:args.prompt,aspectRatio:args.aspectRatio,duration:args.duration,references:refs)
    let caps=NativeMediaCapabilities(enabled:[job.operation],asyncImages:args.asyncImages,videoContent:args.videoContent,idempotencyKey:args.idempotencyKey)
    let req=try mediaInputRequest(job,caps,input)
    var begun=job;begun.state="submitting"
    _=try binding(begun,req)
    let duration=input.duration.map{"\($0)s"} ?? "-"
    let summary="Provider: \(job.providerId)\nEndpoint: \(origin)\nOperation: \(job.operation)\nModel: \(input.model.trimmingCharacters(in:.whitespacesAndNewlines))\nAspect: \(input.aspectRatio)\nDuration: \(duration)\nPrompt: \(input.prompt.utf8.count) UTF-8 bytes\nReference images: \(input.references.count)\nAsync images: \(caps.asyncImages) · Video content: \(caps.videoContent) · Idempotency header: \(caps.idempotencyKey)\n\nAllow one generation submission? A local gateway may forward data to an external service or incur charges. No automatic resubmission."
    return (input,caps,summary)
  }
}

// Bounded result bytes never cross the desktop bridge. Only metadata about
// explicit save/preview actions is returned. Native UI chooses the destination.
struct NativeMediaFileOutcome:Codable {
  let action:String
  let mime:String
  let byteCount:Int
}
struct NativeMediaCacheOutcome:Codable {
  let removed:Int
  let remaining:Int
}
private enum NativeMediaResultBacking:Sendable{
  case disk(NativeMediaDownloadStage)
  case memory(Data) // isolated fixture initializer; desktop result GET uses disk
}
struct NativeMediaResultFile:Sendable {
  let mime:String
  let fileExtension:String
  let byteCount:Int
  private let backing:NativeMediaResultBacking
  private let jobId:String

  private static func validateResult(job:NativeMediaJob,status:Int,mime:String,count:Int,prefix:Data)throws->String{
    try job.validate()
    guard job.state=="succeeded",status==200 else{throw MediaNativeError("complete media result unavailable")}
    let isVideo=mediaVideo(job.operation)
    let allowed=isVideo ? ["video/mp4"] : ["image/png","image/jpeg","image/webp"]
    let limit=(isVideo ? 64 : 16)*mediaMiB
    guard allowed.contains(mime),count>0,count<=limit,mediaSignature(mime,prefix)
    else{throw MediaNativeError("invalid result MIME, signature or size")}
    switch mime {
    case "image/png":return "png"
    case "image/jpeg":return "jpg"
    case "image/webp":return "webp"
    case "video/mp4":return "mp4"
    default:throw MediaNativeError("unsupported media result")
    }
  }
  init(job:NativeMediaJob,response:NativeMediaResponse)throws{
    guard let mime=response.contentType else{throw MediaNativeError("missing result MIME")}
    fileExtension=try Self.validateResult(job:job,status:response.status,mime:mime,count:response.body.count,prefix:response.body)
    self.mime=mime;byteCount=response.body.count;backing = .memory(response.body);jobId=job.id
  }
  fileprivate init(job:NativeMediaJob,response:NativeMediaResponse,stage:NativeMediaDownloadStage)throws{
    guard let mime=response.contentType else{throw MediaNativeError("missing result MIME")}
    fileExtension=try Self.validateResult(job:job,status:response.status,mime:mime,count:stage.count,prefix:stage.prefix)
    self.mime=mime;byteCount=stage.count;backing = .disk(stage);jobId=job.id
  }
  // Enforced in native smoke so the real desktop method cannot regress to a
  // full in-memory body without failing the test.
  var isDiskBacked:Bool {if case .disk=backing{return true};return false}
  var suggestedName:String {"muse-"+jobId+"."+fileExtension}
  func outcome(_ action:String)->NativeMediaFileOutcome {NativeMediaFileOutcome(action:action,mime:mime,byteCount:byteCount)}
  // Same-directory exclusive temp then hard-link; never overwrite and no
  // fallback to unsafe truncate/rename. The picker, not IPC, supplies target.
  func saveNew(to target:URL)throws {
    guard target.isFileURL,target.path.hasPrefix("/"),target.pathExtension.lowercased()==fileExtension,
      !target.lastPathComponent.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)||$0.value==58})
    else{throw MediaNativeError("save destination must have matching media extension")}
    let tmp=target.deletingLastPathComponent().appendingPathComponent(".muse-media-"+UUID().uuidString+".part")
    let fd=tmp.path.withCString{Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,mode_t(0o600))}
    guard fd>=0 else{throw MediaNativeError("cannot create temporary media file")}
    defer{_=tmp.path.withCString{Darwin.unlink($0)}}
    let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    do{
      switch backing{
      case .disk(let staged):try staged.copy(to:handle,expected:byteCount)
      case .memory(let bytes):try handle.write(contentsOf:bytes)
      }
      try handle.synchronize();try handle.close()
    }catch{
      try? handle.close()
      throw MediaNativeError("cannot write media file")
    }
    let linked=tmp.path.withCString{source in target.path.withCString{dest in Darwin.link(source,dest)}}
    guard linked==0 else{throw MediaNativeError("cannot save media file: existing destination or unsupported filesystem")}
  }
}
extension NativeMediaTransport {
  func downloadResultFile(store:NativeMediaJobStore,id:String) async throws -> NativeMediaResultFile {
    let job=try store.load(id)
    guard job.state=="succeeded",let path=job.resultPath ?? job.contentPath else{throw MediaNativeError("media not completed")}
    let request=NativeMediaRequest(method:"GET",path:path)
    _=try binding(job,request)
    let stage=try store.makeDownloadStage()
    guard try store.load(id)==job else{throw MediaNativeError("invalid or stale read")}
    let response=try await execute(job,request,stage:stage)
    return try NativeMediaResultFile(job:job,response:response,stage:stage)
  }
}
private func nativePreviewName(_ name:String)->Bool{
  guard name.hasPrefix("preview-") else{return false}
  let pieces=name.dropFirst("preview-".count).split(separator:".",omittingEmptySubsequences:false)
  guard pieces.count==2,pieces[0].utf8.count==32,["png","jpg","webp","mp4"].contains(String(pieces[1])) else{return false}
  return pieces[0].utf8.allSatisfy{(48...57).contains($0)||(65...70).contains($0)||(97...102).contains($0)}
}
final class NativeMediaPreviewCache {
  private let root:URL
  init(root:URL)throws{
    _=try NativeMediaJobStore(root:root) // private directory and symlink check
    self.root=root
  }
  private func locked<T>(_ body:()throws->T)throws->T{
    let lock=root.appendingPathComponent("preview-cache.lock")
    let fd=lock.path.withCString{Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,mode_t(0o600))}
    guard fd>=0 else{throw MediaNativeError("preview cache locked or unavailable")}
    defer{_=Darwin.close(fd);_=lock.path.withCString{Darwin.unlink($0)}}
    return try body()
  }
  private func entries()throws->[(URL,Int)]{
    let files=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
    guard files.count<=4096 else{throw MediaNativeError("preview cache directory entry limit")}
    var entries:[(URL,Int)]=[]
    for url in files where nativePreviewName(url.lastPathComponent){
      let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
      guard values.isRegularFile==true,values.isSymbolicLink != true,let size=values.fileSize,size>=0
      else{throw MediaNativeError("unsafe preview cache entry")}
      entries.append((url,size))
    }
    return entries
  }
  func store(_ file:NativeMediaResultFile)throws->URL{
    try locked{
      let entries=try entries()
      var total=0
      for (_,n) in entries{
        let (value,overflow)=total.addingReportingOverflow(n)
        guard !overflow else{throw MediaNativeError("preview cache size overflow")}
        total=value
      }
      guard entries.count<8,total<=128*mediaMiB-file.byteCount else{throw MediaNativeError("preview cache full: clear preview cache explicitly")}
      let name="preview-"+UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()+"."+file.fileExtension
      let target=root.appendingPathComponent(name)
      try file.saveNew(to:target)
      return target
    }
  }
  func clear()throws->NativeMediaCacheOutcome{
    try locked{
      let entries=try entries()
      var removed=0,remaining=0
      for (file,_) in entries{
        do{try FileManager.default.removeItem(at:file);removed+=1}catch{remaining+=1}
      }
      return NativeMediaCacheOutcome(removed:removed,remaining:remaining)
    }
  }
}
