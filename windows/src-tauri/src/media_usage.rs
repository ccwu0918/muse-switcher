// Local observation counters only. Separate from the text/token/billing ledger.
use serde::{Deserialize,Serialize};
use std::{fs::{self,File,OpenOptions},io::{Read,Write},path::{Path,PathBuf},sync::Mutex};

const DAY_MS:u64=86_400_000;
const RETAIN_DAYS:u64=31;
const ROW_LIMIT:usize=4096;
const FILE_LIMIT:u64=6*1024*1024;
const SAFE:u64=9_007_199_254_740_991;

pub(crate) fn usage_model(raw:&str)->Option<String>{
    let s=raw.trim();
    (!s.is_empty()&&!s.contains("://")&&s.len()<=128&&s.bytes().all(|b|b.is_ascii_alphanumeric()||b"_.:/-".contains(&b)))
        .then(||s.to_owned())
}
fn provider_id(s:&str)->bool{!s.is_empty()&&s.len()<=128&&s.bytes().all(|b|b.is_ascii_alphanumeric()||b"_-".contains(&b))}
fn op(s:&str)->bool{matches!(s,"image.generate"|"image.edit"|"video.generate"|"video.first_frame")}
#[derive(Clone,Copy,Debug)]
pub(crate) enum MediaRequestKind{Generation,Poll,Download}
pub(crate) struct MediaUsageObservation<'a>{
    pub provider_id:&'a str,pub model:Option<&'a str>,pub operation:&'a str,
    pub kind:MediaRequestKind,pub observed_at_ms:u64,pub elapsed_ms:u64,pub status:Option<u16>,pub received_bytes:u64,
}
#[derive(Default,Clone,Debug,PartialEq,Eq,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub(crate) struct MediaUsageCounts{
    pub attempts:u64,pub validated_2xx:u64,pub http_errors:u64,pub unconfirmed:u64,pub rate_limited:u64,
    pub elapsed_ms:u64,pub received_bytes:u64,
}
fn sat(a:&mut u64,b:u64){*a=a.saturating_add(b).min(SAFE);}
impl MediaUsageCounts{
    fn valid(&self)->bool{
        [self.attempts,self.validated_2xx,self.http_errors,self.unconfirmed,self.rate_limited,self.elapsed_ms,self.received_bytes].iter().all(|v|*v<=SAFE)
        && self.validated_2xx.saturating_add(self.http_errors).saturating_add(self.unconfirmed)==self.attempts
        && self.rate_limited<=self.http_errors
    }
    fn add(&mut self,e:&MediaUsageObservation<'_>){
        // Preserve the partition even at the safe integer limit.
        if self.attempts==SAFE{return;}
        self.attempts+=1;
        match e.status{
            Some(200..=299)=>sat(&mut self.validated_2xx,1),
            Some(code)=>{sat(&mut self.http_errors,1);if code==429{sat(&mut self.rate_limited,1)}},
            None=>sat(&mut self.unconfirmed,1),
        }
        sat(&mut self.elapsed_ms,e.elapsed_ms.min(600_000));
        if matches!(e.kind,MediaRequestKind::Download)&&matches!(e.status,Some(200..=299)){sat(&mut self.received_bytes,e.received_bytes.min(64*1024*1024));}
    }
}
#[derive(Clone,Debug,PartialEq,Eq,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub(crate) struct MediaUsageRow{
    pub day_start_ms:u64,pub provider_id:String,pub model:Option<String>,pub operation:String,
    pub generation:MediaUsageCounts,pub poll:MediaUsageCounts,pub download:MediaUsageCounts,
}
impl MediaUsageRow{
    fn valid(&self)->bool{self.day_start_ms<=SAFE&&self.day_start_ms%DAY_MS==0&&provider_id(&self.provider_id)&&
        self.model.as_ref().map_or(true,|m|usage_model(m).as_ref()==Some(m))&&op(&self.operation)&&
        self.generation.valid()&&self.poll.valid()&&self.download.valid()}
}
#[derive(Clone,Debug,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
struct Ledger{version:u8,updated_at_ms:u64,dropped_events:u64,rows:Vec<MediaUsageRow>}
impl Default for Ledger{fn default()->Self{Self{version:1,updated_at_ms:0,dropped_events:0,rows:Vec::new()}}}
impl Ledger{
    fn valid(&self)->bool{
        let mut keys=std::collections::HashSet::new();
        self.version==1&&self.updated_at_ms<=SAFE&&self.dropped_events<=SAFE&&self.rows.len()<=ROW_LIMIT&&
        self.rows.iter().all(|r|r.valid()&&keys.insert((r.day_start_ms,r.provider_id.as_str(),r.model.as_deref(),r.operation.as_str())))
    }
    fn add(&mut self,e:MediaUsageObservation<'_>){
        if !provider_id(e.provider_id)||!op(e.operation)||e.observed_at_ms>SAFE||e.status.is_some_and(|v|!(100..=599).contains(&v)){
            sat(&mut self.dropped_events,1);return;
        }
        let day=e.observed_at_ms/DAY_MS*DAY_MS;
        let high=(self.updated_at_ms.max(e.observed_at_ms)/DAY_MS)*DAY_MS;
        let cutoff=high.saturating_sub((RETAIN_DAYS-1)*DAY_MS);
        self.rows.retain(|r|r.day_start_ms>=cutoff);
        self.updated_at_ms=self.updated_at_ms.max(e.observed_at_ms);
        if day<cutoff{sat(&mut self.dropped_events,1);return;}
        let model=e.model.and_then(usage_model);
        let idx=self.rows.iter().position(|r|r.day_start_ms==day&&r.provider_id==e.provider_id&&r.model==model&&r.operation==e.operation);
        let idx=match idx{Some(i)=>i,None=>{
            if self.rows.len()>=ROW_LIMIT{sat(&mut self.dropped_events,1);return;}
            self.rows.push(MediaUsageRow{day_start_ms:day,provider_id:e.provider_id.into(),model,operation:e.operation.into(),
                generation:Default::default(),poll:Default::default(),download:Default::default()});self.rows.len()-1
        }};
        let row=&mut self.rows[idx];
        match e.kind{MediaRequestKind::Generation=>&mut row.generation,MediaRequestKind::Poll=>&mut row.poll,MediaRequestKind::Download=>&mut row.download}.add(&e);
    }
}
#[derive(Clone,Debug,Serialize)]
#[serde(rename_all="camelCase")]
pub(crate) struct MediaUsageSnapshot{
    pub available:bool,pub updated_at_ms:u64,pub dropped_events:u64,pub rows:Vec<MediaUsageRow>,
}
struct State{ledger:Ledger,available:bool}
pub(crate) struct MediaUsageTracker{path:PathBuf,state:Mutex<State>}
impl MediaUsageTracker{
    pub(crate) fn new(root:&Path)->Self{
        let path=root.join("media-usage-ledger.json");
        let ledger=Self::load(&path);
        let available=ledger.is_ok();
        Self{path,state:Mutex::new(State{ledger:ledger.unwrap_or_default(),available})}
    }
    fn load(path:&Path)->Result<Ledger,()>{
        match fs::symlink_metadata(path){
            Err(e) if e.kind()==std::io::ErrorKind::NotFound=>return Ok(Ledger::default()),
            Ok(m) if m.is_file()&&!m.file_type().is_symlink()&&m.len()<=FILE_LIMIT=>(),
            _=>return Err(()),
        }
        let mut raw=Vec::new();File::open(path).map_err(|_|())?.take(FILE_LIMIT+1).read_to_end(&mut raw).map_err(|_|())?;
        if raw.len() as u64>FILE_LIMIT{return Err(());}
        let ledger:Ledger=serde_json::from_slice(&raw).map_err(|_|())?;
        if !ledger.valid(){return Err(());}Ok(ledger)
    }
    fn persist(&self,ledger:&Ledger)->Result<(),()>{
        let parent=self.path.parent().ok_or(())?;
        fs::create_dir_all(parent).map_err(|_|())?;
        match fs::symlink_metadata(&self.path){
            Err(e) if e.kind()==std::io::ErrorKind::NotFound=>(),
            Ok(m) if m.is_file()&&!m.file_type().is_symlink()=>(),
            _=>return Err(()),
        }
        let raw=serde_json::to_vec(ledger).map_err(|_|())?;
        if raw.len() as u64>FILE_LIMIT{return Err(());}
        let tmp=parent.join(format!(".media-usage-{}.tmp",uuid::Uuid::new_v4().simple()));
        let result=(||{
            let mut options=OpenOptions::new();options.create_new(true).write(true);
            #[cfg(unix)]{use std::os::unix::fs::OpenOptionsExt;options.mode(0o600);}
            let mut f=options.open(&tmp).map_err(|_|())?;
            f.write_all(&raw).and_then(|_|f.sync_all()).map_err(|_|())?;drop(f);
            fs::rename(&tmp,&self.path).map_err(|_|())?;
            #[cfg(unix)]{File::open(parent).and_then(|d|d.sync_all()).map_err(|_|())?;}
            Ok(())
        })();
        if result.is_err(){let _=fs::remove_file(&tmp);}result
    }
    pub(crate) fn record(&self,event:MediaUsageObservation<'_>){
        let Ok(mut state)=self.state.lock()else{return;};
        if !state.available{return;}
        let mut next=state.ledger.clone();next.add(event);
        if self.persist(&next).is_ok(){state.ledger=next;}else{state.available=false;}
    }
    pub(crate) fn snapshot(&self)->MediaUsageSnapshot{
        match self.state.lock(){
            Ok(state)=>MediaUsageSnapshot{available:state.available,updated_at_ms:state.ledger.updated_at_ms,
                dropped_events:state.ledger.dropped_events,rows:state.ledger.rows.clone()},
            Err(_)=>MediaUsageSnapshot{available:false,updated_at_ms:0,dropped_events:0,rows:Vec::new()},
        }
    }
}
#[cfg(test)]
mod tests{
    use super::*;
    struct Temp(PathBuf);
    impl Temp{fn new()->Self{let p=std::env::temp_dir().join(format!("media-usage-{}",uuid::Uuid::new_v4()));fs::create_dir_all(&p).unwrap();Self(p)}}
    impl Drop for Temp{fn drop(&mut self){let _=fs::remove_dir_all(&self.0);}}
    fn event(kind:MediaRequestKind,status:Option<u16>,day:u64)->MediaUsageObservation<'static>{
        MediaUsageObservation{provider_id:"provider-1",model:Some("fixture/model"),operation:"video.generate",
            kind,observed_at_ms:day*DAY_MS+123,elapsed_ms:42,status,received_bytes:964}
    }
    #[test]
    fn separates_observed_requests_and_persists_without_billing_fields(){
        let tmp=Temp::new();let tracker=MediaUsageTracker::new(&tmp.0);
        tracker.record(event(MediaRequestKind::Generation,Some(200),100));
        tracker.record(event(MediaRequestKind::Poll,Some(429),100));tracker.record(event(MediaRequestKind::Poll,None,100));
        tracker.record(event(MediaRequestKind::Download,Some(200),100));
        let snap=MediaUsageTracker::new(&tmp.0).snapshot();assert!(snap.available);assert_eq!(snap.rows.len(),1);
        let row=&snap.rows[0];assert_eq!(row.generation.attempts,1);assert_eq!(row.poll.attempts,2);
        assert_eq!(row.poll.rate_limited,1);assert_eq!(row.poll.unconfirmed,1);assert_eq!(row.download.received_bytes,964);
        assert_eq!(row.generation.received_bytes,0);assert_eq!(row.download.elapsed_ms,42);
        let raw=fs::read_to_string(tmp.0.join("media-usage-ledger.json")).unwrap();
        for forbidden in ["apiKey","token","prompt","http://","cost","remoteId"]{assert!(!raw.contains(forbidden));}
    }
    #[test]
    fn bounded_retention_and_corrupt_ledger_fail_closed(){
        let tmp=Temp::new();let tracker=MediaUsageTracker::new(&tmp.0);
        tracker.record(event(MediaRequestKind::Generation,Some(200),1));tracker.record(event(MediaRequestKind::Generation,Some(200),32));
        assert_eq!(tracker.snapshot().rows.len(),1);assert_eq!(tracker.snapshot().rows[0].day_start_ms,32*DAY_MS);
        let path=tmp.0.join("media-usage-ledger.json");fs::write(&path,b"corrupt").unwrap();
        let reopened=MediaUsageTracker::new(&tmp.0);assert!(!reopened.snapshot().available);
        reopened.record(event(MediaRequestKind::Generation,Some(200),33));assert_eq!(fs::read(path).unwrap(),b"corrupt");
        assert!(usage_model("secret with whitespace").is_none());
    }
}
