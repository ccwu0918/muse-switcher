import Foundation
import Darwin

// Local observation counters, separate from the text/token ledger.
private let usageDay:UInt64=86_400_000
private let usageSafe:UInt64=9_007_199_254_740_991
private let usageFileLimit=6*1024*1024
private let usageRowLimit=4096
func nativeUsageModel(_ raw:String)->String?{
  let s=raw.trimmingCharacters(in:.whitespacesAndNewlines)
  guard !s.isEmpty,!s.contains("://"),s.utf8.count<=128,s.utf8.allSatisfy({(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||[95,46,58,47,45].contains($0)}) else{return nil}
  return s
}
private func usageProvider(_ s:String)->Bool{
  !s.isEmpty && s.utf8.count<=128 && s.utf8.allSatisfy{(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||[95,45].contains($0)}
}
private func usageOp(_ s:String)->Bool{["image.generate","image.edit","video.generate","video.first_frame"].contains(s)}
enum NativeMediaRequestKind:Equatable{case generation,poll,download}
struct NativeMediaUsageObservation{
  let providerId:String
  let model:String?
  let operation:String
  let kind:NativeMediaRequestKind
  let observedAtMs:UInt64
  let elapsedMs:UInt64
  let status:Int?
  let receivedBytes:UInt64
}
private func usageAdd(_ a:inout UInt64,_ b:UInt64){a=min(usageSafe,a+min(usageSafe,b))}
struct NativeMediaUsageCounts:Codable,Equatable{
  var attempts:UInt64=0
  var validated2xx:UInt64=0
  var httpErrors:UInt64=0
  var unconfirmed:UInt64=0
  var rateLimited:UInt64=0
  var elapsedMs:UInt64=0
  var receivedBytes:UInt64=0
  var valid:Bool{
    [attempts,validated2xx,httpErrors,unconfirmed,rateLimited,elapsedMs,receivedBytes].allSatisfy{$0<=usageSafe} &&
      validated2xx+httpErrors+unconfirmed==attempts && rateLimited<=httpErrors
  }
  mutating func add(_ e:NativeMediaUsageObservation){
    guard attempts<usageSafe else{return};attempts+=1
    if let status=e.status{
      if (200..<300).contains(status){usageAdd(&validated2xx,1)}
      else{usageAdd(&httpErrors,1);if status==429{usageAdd(&rateLimited,1)}}
    }else{usageAdd(&unconfirmed,1)}
    usageAdd(&elapsedMs,min(e.elapsedMs,600_000))
    if e.kind == .download,let status=e.status,(200..<300).contains(status){usageAdd(&receivedBytes,min(e.receivedBytes,64*1024*1024))}
  }
}
struct NativeMediaUsageRow:Codable,Equatable{
  var dayStartMs:UInt64
  var providerId:String
  var model:String?
  var operation:String
  var generation=NativeMediaUsageCounts()
  var poll=NativeMediaUsageCounts()
  var download=NativeMediaUsageCounts()
  var valid:Bool{
    dayStartMs<=usageSafe && dayStartMs%usageDay==0 && usageProvider(providerId) &&
      (model.map{nativeUsageModel($0)==$0} ?? true) && usageOp(operation) && generation.valid && poll.valid && download.valid
  }
}
private struct UsageKey:Hashable{let day:UInt64;let provider:String;let model:String?;let op:String}
private struct NativeMediaUsageLedger:Codable{
  var version:Int=1
  var updatedAtMs:UInt64=0
  var droppedEvents:UInt64=0
  var rows:[NativeMediaUsageRow]=[]
  var valid:Bool{
    guard version==1,updatedAtMs<=usageSafe,droppedEvents<=usageSafe,rows.count<=usageRowLimit else{return false}
    var keys=Set<UsageKey>()
    return rows.allSatisfy{r in r.valid && keys.insert(UsageKey(day:r.dayStartMs,provider:r.providerId,model:r.model,op:r.operation)).inserted}
  }
  mutating func add(_ e:NativeMediaUsageObservation){
    guard usageProvider(e.providerId),usageOp(e.operation),e.observedAtMs<=usageSafe,
      e.status.map({(100...599).contains($0)}) ?? true else{usageAdd(&droppedEvents,1);return}
    let day=e.observedAtMs/usageDay*usageDay,high=max(updatedAtMs,e.observedAtMs)/usageDay*usageDay
    let window=30*usageDay,cutoff=high>=window ? high-window : 0
    rows.removeAll{$0.dayStartMs<cutoff};updatedAtMs=max(updatedAtMs,e.observedAtMs)
    guard day>=cutoff else{usageAdd(&droppedEvents,1);return}
    let model=e.model.flatMap(nativeUsageModel)
    let idx:Int
    if let i=rows.firstIndex(where:{$0.dayStartMs==day && $0.providerId==e.providerId && $0.model==model && $0.operation==e.operation}){idx=i}
    else{
      guard rows.count<usageRowLimit else{usageAdd(&droppedEvents,1);return}
      rows.append(NativeMediaUsageRow(dayStartMs:day,providerId:e.providerId,model:model,operation:e.operation));idx=rows.count-1
    }
    switch e.kind{case .generation:rows[idx].generation.add(e);case .poll:rows[idx].poll.add(e);case .download:rows[idx].download.add(e)}
  }
}
struct NativeMediaUsageSnapshot:Codable{
  var available:Bool
  var updatedAtMs:UInt64
  var droppedEvents:UInt64
  var rows:[NativeMediaUsageRow]
}
private struct MediaUsageIOError:Error{}
final class NativeMediaUsageTracker:@unchecked Sendable{
  private let lock=NSLock()
  private let url:URL
  private var ledger:NativeMediaUsageLedger
  private var available:Bool
  init(root:URL){
    url=root.appendingPathComponent("media-usage-ledger.json")
    if let read=try? Self.load(url){ledger=read;available=true}
    else{ledger=NativeMediaUsageLedger();available=false}
  }
  private static func inspect(_ url:URL)throws->Bool{
    var info=stat()
    let code=url.path.withCString{Darwin.lstat($0,&info)}
    if code != 0{if errno==ENOENT{return false};throw MediaUsageIOError()}
    guard (info.st_mode & mode_t(S_IFMT))==mode_t(S_IFREG),info.st_size>=0,info.st_size<=Int64(usageFileLimit) else{throw MediaUsageIOError()}
    return true
  }
  private static func load(_ url:URL)throws->NativeMediaUsageLedger{
    guard try inspect(url) else{return NativeMediaUsageLedger()}
    let handle=try FileHandle(forReadingFrom:url);defer{try? handle.close()}
    let data=try handle.read(upToCount:usageFileLimit+1) ?? Data()
    guard data.count<=usageFileLimit else{throw MediaUsageIOError()}
    let decoded=try JSONDecoder().decode(NativeMediaUsageLedger.self,from:data)
    guard decoded.valid else{throw MediaUsageIOError()}
    return decoded
  }
  private func persist(_ next:NativeMediaUsageLedger)throws{
    let dir=url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    _=try Self.inspect(url)
    let data=try JSONEncoder().encode(next);guard data.count<=usageFileLimit else{throw MediaUsageIOError()}
    let temp=dir.appendingPathComponent(".media-usage-"+UUID().uuidString+".tmp")
    let fd=temp.path.withCString{Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,mode_t(0o600))}
    guard fd>=0 else{throw MediaUsageIOError()}
    defer{_=temp.path.withCString{Darwin.unlink($0)}}
    let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    do{try handle.write(contentsOf:data);try handle.synchronize();try handle.close()}
    catch{try? handle.close();throw error}
    guard temp.path.withCString({a in url.path.withCString{b in Darwin.rename(a,b)}})==0 else{throw MediaUsageIOError()}
    let dirFD=dir.path.withCString{Darwin.open($0,O_RDONLY)}
    guard dirFD>=0 else{throw MediaUsageIOError()}
    defer{_=Darwin.close(dirFD)}
    guard Darwin.fsync(dirFD)==0 else{throw MediaUsageIOError()}
  }
  func record(_ event:NativeMediaUsageObservation){
    lock.lock();defer{lock.unlock()};guard available else{return}
    var next=ledger;next.add(event)
    do{try persist(next);ledger=next}catch{available=false}
  }
  func snapshot()->NativeMediaUsageSnapshot{
    lock.lock();defer{lock.unlock()}
    return NativeMediaUsageSnapshot(available:available,updatedAtMs:ledger.updatedAtMs,droppedEvents:ledger.droppedEvents,rows:ledger.rows)
  }
}
