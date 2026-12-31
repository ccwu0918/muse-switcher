// Private native provider boundary. Deliberately not registered as a Tauri command:
// the future UI adapter must bind explicit consent, configured provider and CAS.
#![allow(dead_code)]

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use std::{fs::{self, File, OpenOptions}, io::{Read, Write}, path::{Path, PathBuf}, time::Duration};
use url::Url;

const MIB: usize = 1024 * 1024;
const JSON_LIMIT: usize = MIB;
const IMAGE_LIMIT: usize = 16 * MIB;
const VIDEO_LIMIT: usize = 64 * MIB;
const UPLOAD_LIMIT: usize = 24 * MIB;
const RECORD_LIMIT: usize = 16 * 1024;

type MediaResult<T> = Result<T, &'static str>;
fn safe_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 128 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}
fn safe_asset(s: &str) -> bool {
    let Some(name) = s.strip_prefix("/v1/media/") else { return false };
    !name.is_empty() && name != "." && name != ".." && name.len() <= 256 &&
        name.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}
fn origin(raw: &str) -> MediaResult<String> {
    let u = Url::parse(raw).map_err(|_| "invalid provider origin")?;
    if !u.username().is_empty() || u.password().is_some() || u.query().is_some() || u.fragment().is_some()
        || !matches!(u.path(), "/" | "/v1" | "/v1/") || u.host_str().is_none()
        || !(u.scheme()=="https" || (u.scheme()=="http" && matches!(u.host_str(),Some("127.0.0.1" | "[::1]" | "::1")))) {
        return Err("invalid provider origin");
    }
    Ok(u.origin().ascii_serialization())
}
fn is_video(op: &str) -> bool { matches!(op, "video.generate" | "video.first_frame") }
fn poll_path(op: &str, id: &str) -> String {
    if is_video(op) { format!("/v1/videos/{id}") } else { format!("/v1/images/tasks/{id}") }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaJobRecord {
    pub id: String,
    pub provider_id: String,
    pub operation: String,
    pub state: String,
    pub created_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_origin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poll_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resumed_state: Option<String>,
}

impl MediaJobRecord {
    pub(crate) fn validate(&self) -> MediaResult<()> {
        if !safe_id(&self.id) || !safe_id(&self.provider_id) || self.created_at_ms > 9_007_199_254_740_991
            || !matches!(self.operation.as_str(),"image.generate"|"image.edit"|"video.generate"|"video.first_frame")
            || !matches!(self.state.as_str(),"draft"|"submitting"|"queued"|"running"|"succeeded"|"failed"|"uncertain"|"polling_stopped") {
            return Err("invalid job identity or state");
        }
        match &self.provider_origin {
            Some(o) if origin(o).ok().as_ref() == Some(o) => (),
            None if self.state == "draft" => (),
            _ => return Err("missing or noncanonical provider origin")
        }
        if let Some(id) = &self.remote_id {
            if !safe_id(id) { return Err("invalid remote job identity"); }
            let expected = poll_path(&self.operation,id);
            if self.poll_path.as_deref() != Some(expected.as_str()) { return Err("invalid poll route"); }
            if let Some(path) = &self.content_path {
                if !is_video(&self.operation) || *path != format!("{expected}/content") { return Err("invalid content route"); }
            }
        } else if self.poll_path.is_some() || self.content_path.is_some() {
            return Err("missing remote job identity");
        }
        if matches!(self.state.as_str(),"queued"|"running"|"polling_stopped") && self.remote_id.is_none() { return Err("missing remote job identity"); }
        if matches!(self.state.as_str(),"draft"|"submitting") && self.remote_id.is_some() { return Err("unexpected remote job identity"); }
        if let Some(path) = &self.result_path {
            if self.state!="succeeded" || !safe_asset(path) { return Err("invalid result route"); }
        }
        if self.state=="succeeded" && self.result_path.is_none() && self.content_path.is_none() { return Err("missing completed result"); }
        if self.state=="polling_stopped" {
            if !matches!(self.resumed_state.as_deref(),Some("queued"|"running")) { return Err("invalid paused state"); }
        } else if self.resumed_state.is_some() { return Err("unexpected paused state"); }
        Ok(())
    }
}
fn valid_transition(previous: &MediaJobRecord, next: &MediaJobRecord) -> MediaResult<()> {
    previous.validate()?; next.validate()?;
    if previous.id!=next.id || previous.provider_id!=next.provider_id || previous.operation!=next.operation ||
        previous.created_at_ms!=next.created_at_ms ||
        previous.provider_origin.is_some() && previous.provider_origin!=next.provider_origin ||
        previous.remote_id.is_some() && previous.remote_id!=next.remote_id ||
        previous.poll_path.is_some() && previous.poll_path!=next.poll_path ||
        previous.content_path.is_some() && previous.content_path!=next.content_path {
        return Err("immutable job identity changed");
    }
    let allowed = match previous.state.as_str() {
        "draft" => next.state=="submitting",
        "submitting" => matches!(next.state.as_str(),"queued"|"running"|"succeeded"|"failed"|"uncertain"),
        "queued" => matches!(next.state.as_str(),"queued"|"running"|"succeeded"|"failed"|"uncertain"|"polling_stopped"),
        "running" => matches!(next.state.as_str(),"running"|"succeeded"|"failed"|"uncertain"|"polling_stopped"),
        "polling_stopped" => previous.resumed_state.as_deref()==Some(next.state.as_str()),
        _ => false,
    };
    if !allowed { return Err("illegal media job transition"); }
    if next.state=="polling_stopped" && next.resumed_state.as_deref()!=Some(previous.state.as_str()) { return Err("incorrect resume state"); }
    Ok(())
}

fn private_new_file(path: &Path) -> std::io::Result<File> {
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)] { use std::os::unix::fs::OpenOptionsExt; options.mode(0o600); }
    options.open(path)
}
struct JobLock { path: PathBuf, file: Option<File> }
impl Drop for JobLock {
    fn drop(&mut self) { drop(self.file.take()); let _ = fs::remove_file(&self.path); }
}

/// A per-job exclusive filesystem lock plus atomic replacement. A crash may
/// leave a lock; fail closed, do not delete it automatically and risk replay.
pub(crate) struct MediaJobStore { root: PathBuf }
impl MediaJobStore {
    pub(crate) fn new(root: &Path) -> MediaResult<Self> {
        fs::create_dir_all(root).map_err(|_| "cannot create media job directory")?;
        let meta = fs::symlink_metadata(root).map_err(|_| "invalid job directory")?;
        if !meta.is_dir() || meta.file_type().is_symlink() { return Err("invalid job directory"); }
        #[cfg(unix)] {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(root,fs::Permissions::from_mode(0o700)).map_err(|_| "cannot protect job directory")?;
        }
        Ok(Self{root:root.to_path_buf()})
    }
    fn path(&self,id:&str)->MediaResult<PathBuf>{
        if !safe_id(id) {return Err("invalid job identity");}
        Ok(self.root.join(format!("{id}.json")))
    }
    fn lock(&self,id:&str)->MediaResult<JobLock>{
        if !safe_id(id){return Err("invalid job identity");}
        let path=self.root.join(format!("{id}.lock"));
        let file=private_new_file(&path).map_err(|_| "job locked or lock unavailable")?;
        Ok(JobLock{path,file:Some(file)})
    }
    pub(crate) fn load(&self,id:&str)->MediaResult<MediaJobRecord>{
        let path=self.path(id)?;
        let m=fs::symlink_metadata(&path).map_err(|_| "job not found")?;
        if !m.is_file() || m.file_type().is_symlink() || m.len()>RECORD_LIMIT as u64 {return Err("invalid job record");}
        let mut buf=Vec::new();
        File::open(path).map_err(|_| "cannot read job")?.take((RECORD_LIMIT+1) as u64).read_to_end(&mut buf).map_err(|_| "cannot read job")?;
        if buf.len()>RECORD_LIMIT{return Err("job record too large");}
        let job:MediaJobRecord=serde_json::from_slice(&buf).map_err(|_| "invalid job record")?;
        job.validate()?; if job.id!=id{return Err("job identity mismatch");}
        Ok(job)
    }
    fn write(&self,job:&MediaJobRecord)->MediaResult<()> {
        let dst=self.path(&job.id)?;
        let tmp=self.root.join(format!("{}.{}.tmp",job.id,uuid::Uuid::new_v4()));
        let bytes=serde_json::to_vec(job).map_err(|_| "job serialization failed")?;
        if bytes.len()>RECORD_LIMIT{return Err("job record too large");}
        let result=(||{
            let mut f=private_new_file(&tmp).map_err(|_| "cannot write job")?;
            f.write_all(&bytes).and_then(|_|f.sync_all()).map_err(|_| "cannot sync job")?;
            drop(f);
            fs::rename(&tmp,&dst).map_err(|_| "atomic job write failed")?;
            #[cfg(unix)] { File::open(&self.root).and_then(|d|d.sync_all()).map_err(|_| "cannot sync job directory")?; }
            Ok(())
        })();
        if result.is_err(){let _=fs::remove_file(&tmp);}
        result
    }
    pub(crate) fn create(&self,job:&MediaJobRecord)->MediaResult<()> {
        job.validate()?; if job.state!="draft"{return Err("only draft can be created");}
        let _lock=self.lock(&job.id)?;
        match fs::symlink_metadata(self.path(&job.id)?) {
            Ok(_)=>return Err("job already exists"),
            Err(e) if e.kind()==std::io::ErrorKind::NotFound=>(),
            Err(_)=>return Err("cannot inspect job"),
        }
        self.write(job)
    }
    pub(crate) fn compare_and_set(&self,expected:&MediaJobRecord,next:&MediaJobRecord)->MediaResult<()> {
        valid_transition(expected,next)?;
        let _lock=self.lock(&expected.id)?;
        if self.load(&expected.id)?!=*expected{return Err("stale job state");}
        self.write(next)
    }
}

pub(crate) struct MediaRequest {
    pub method: String, pub path: String,
    pub content_type: Option<String>, pub body: Vec<u8>,
    pub idempotency_key: Option<String>,
}
pub(crate) struct MediaResponse {
    pub status: u16, pub content_type: Option<String>, pub retry_after: Option<String>, pub body: Vec<u8>,
}
#[derive(Clone,Copy,PartialEq,Eq)]
enum ResponseKind { Json, Image, Video }
fn multipart_type(s:&str)->bool {
    s.strip_prefix("multipart/form-data; boundary=").is_some_and(|b|!b.is_empty()&&b.len()<=70&&b.bytes().all(|x|x.is_ascii_alphanumeric()||b"'()+_,-./:=?".contains(&x)))
}
fn validate_request(job:&MediaJobRecord,req:&MediaRequest)->MediaResult<ResponseKind>{
    job.validate()?;
    if req.method=="POST" {
        let allowed=match job.operation.as_str(){
            "image.generate"=>matches!(req.path.as_str(),"/v1/images/generations"|"/v1/images/tasks"),
            "image.edit"=>req.path=="/v1/images/edits",
            "video.generate"|"video.first_frame"=>req.path=="/v1/videos",
            _=>false,
        };
        if job.state!="submitting" || !allowed || req.body.is_empty() || req.body.len()>UPLOAD_LIMIT ||
            req.idempotency_key.as_deref().is_some_and(|k|k!=job.id) {return Err("invalid media submission");}
        if job.operation=="image.edit" {
            if !req.content_type.as_deref().is_some_and(multipart_type){return Err("invalid multipart type");}
        }else{
            if req.content_type.as_deref()!=Some("application/json") || !serde_json::from_slice::<serde_json::Value>(&req.body).is_ok_and(|v|v.is_object()) {
                return Err("invalid media JSON");
            }
        }
        Ok(ResponseKind::Json)
    }else if req.method=="GET" && req.body.is_empty() && req.content_type.is_none() && req.idempotency_key.is_none() {
        if matches!(job.state.as_str(),"queued"|"running") && job.poll_path.as_deref()==Some(req.path.as_str()){
            Ok(ResponseKind::Json)
        }else if job.state=="succeeded" && (job.result_path.as_deref()==Some(req.path.as_str()) || job.content_path.as_deref()==Some(req.path.as_str())){
            Ok(if is_video(&job.operation){ResponseKind::Video}else{ResponseKind::Image})
        }else{Err("invalid media read route")}
    }else{Err("unsupported media request")}
}
fn valid_mime(kind:ResponseKind,mime:&str)->bool{
    match kind{
        ResponseKind::Json=>mime=="application/json",
        ResponseKind::Image=>matches!(mime,"image/png"|"image/jpeg"|"image/webp"),
        ResponseKind::Video=>mime=="video/mp4",
    }
}
fn valid_signature(mime:&str,body:&[u8])->bool{
    match mime{
        "image/png"=>body.starts_with(&[137,80,78,71,13,10,26,10]),
        "image/jpeg"=>body.starts_with(&[255,216,255]),
        "image/webp"=>body.starts_with(b"RIFF")&&body.get(8..12)==Some(b"WEBP"),
        "video/mp4"=>body.get(4..8)==Some(b"ftyp"),
        "application/json"=>true,
        _=>false,
    }
}

pub(crate) struct NativeMediaTransport { provider_id:String, origin:String, key:Option<reqwest::header::HeaderValue>, client:reqwest::Client }
impl NativeMediaTransport {
    /// The caller supplies only an explicitly approved, configured provider.
    /// No browser sessions or arbitrary headers. HTTP restricted to numeric loopback.
    pub(crate) fn new(provider_id:&str,base:&str,key:Option<&str>)->MediaResult<Self>{
        if !safe_id(provider_id){return Err("invalid provider identity");}
        let origin=origin(base)?;
        let key=match key{
            Some(k) if !k.is_empty()&&k.len()<=4096&&k.bytes().all(|b|(33..=126).contains(&b))=>{
                let mut header=reqwest::header::HeaderValue::from_str(&format!("Bearer {k}")).map_err(|_|"invalid provider credential")?;
                header.set_sensitive(true);Some(header)
            },
            Some(_)=>return Err("invalid provider credential"),
            None=>None,
        };
        let client=reqwest::Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never()).connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(120)).build().map_err(|_|"cannot initialize media HTTP client")?;
        Ok(Self{provider_id:provider_id.into(),origin,key,client})
    }
    /// Commit the transition before sending one POST. Keep the record in
    /// submitting until the upper layer atomically records a validated outcome.
    pub(crate) async fn submit_once(&self,store:&MediaJobStore,draft:&MediaJobRecord,submitting:&MediaJobRecord,req:MediaRequest)->MediaResult<MediaResponse>{
        if draft.state!="draft" || submitting.state!="submitting" || req.method!="POST" {return Err("invalid submission transition");}
        self.check_binding(submitting,&req)?;
        store.compare_and_set(draft,submitting)?;
        self.execute(submitting,req).await
    }
    pub(crate) async fn read(&self,store:&MediaJobStore,job:&MediaJobRecord,req:MediaRequest)->MediaResult<MediaResponse>{
        if req.method!="GET" || store.load(&job.id)?!=*job {return Err("invalid or stale read");}
        self.execute(job,req).await
    }
    fn check_binding(&self,job:&MediaJobRecord,req:&MediaRequest)->MediaResult<ResponseKind>{
        let kind=validate_request(job,req)?;
        if job.provider_id!=self.provider_id || job.provider_origin.as_deref()!=Some(self.origin.as_str()){return Err("provider binding changed");}
        Ok(kind)
    }
    async fn execute(&self,job:&MediaJobRecord,req:MediaRequest)->MediaResult<MediaResponse>{
        let kind=self.check_binding(job,&req)?;
        let expected=format!("{}{}",self.origin,req.path);
        let mut request=if req.method=="POST"{self.client.post(&expected)}else{self.client.get(&expected)};
        request=request.header("Cache-Control","no-store").header("Accept",match kind{ResponseKind::Json=>"application/json",ResponseKind::Image=>"image/png, image/jpeg, image/webp",ResponseKind::Video=>"video/mp4"});
        if let Some(k)=&self.key{request=request.header(reqwest::header::AUTHORIZATION,k.clone());}
        if let Some(ct)=&req.content_type{request=request.header(reqwest::header::CONTENT_TYPE,ct.as_str());}
        if let Some(k)=&req.idempotency_key{request=request.header("Idempotency-Key",k.as_str());}
        if req.method=="POST"{request=request.body(req.body);}
        let response=request.send().await.map_err(|_|"media transport failed")?;
        if response.url().as_str()!=expected{return Err("unexpected response origin or route");}
        let status=response.status().as_u16();
        let retry_after=response.headers().get("retry-after").and_then(|v|v.to_str().ok()).filter(|v|v.len()<=128&&v.is_ascii()).map(str::to_owned);
        if !(200..300).contains(&status){return Ok(MediaResponse{status,content_type:None,retry_after,body:Vec::new()});}
        let mime=response.headers().get(reqwest::header::CONTENT_TYPE).and_then(|v|v.to_str().ok()).unwrap_or("").split(';').next().unwrap_or("").trim().to_ascii_lowercase();
        if !valid_mime(kind,&mime){return Err("unexpected response MIME");}
        let max=match kind{ResponseKind::Json=>JSON_LIMIT,ResponseKind::Image=>IMAGE_LIMIT,ResponseKind::Video=>VIDEO_LIMIT};
        if response.content_length().is_some_and(|v|v>max as u64){return Err("media response too large");}
        let mut stream=response.bytes_stream();let mut body=Vec::new();
        while let Some(chunk)=stream.next().await{
            let data=chunk.map_err(|_|"media response interrupted")?;
            if body.len().saturating_add(data.len())>max{return Err("media response too large");}
            body.extend_from_slice(&data);
        }
        if !valid_signature(&mime,&body){return Err("media signature mismatch");}
        Ok(MediaResponse{status,content_type:Some(mime),retry_after,body})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{net::{TcpListener,TcpStream}, thread};
    struct Temp(PathBuf);
    impl Temp {fn new()->Self{let p=std::env::temp_dir().join(format!("muse-native-media-{}",uuid::Uuid::new_v4()));fs::create_dir_all(&p).unwrap();Self(p)}}
    impl Drop for Temp{fn drop(&mut self){let _=fs::remove_dir_all(&self.0);}}
    fn draft(op:&str)->MediaJobRecord{
        MediaJobRecord{id:"fixture-job".into(),provider_id:"fixture-provider".into(),operation:op.into(),state:"draft".into(),created_at_ms:1234,
            provider_origin:None,remote_id:None,poll_path:None,content_path:None,result_path:None,resumed_state:None}
    }
    fn submitting(d:&MediaJobRecord,base:&str)->MediaJobRecord{let mut j=d.clone();j.state="submitting".into();j.provider_origin=Some(origin(base).unwrap());j}
    fn post(path:&str)->MediaRequest{MediaRequest{method:"POST".into(),path:path.into(),content_type:Some("application/json".into()),body:br#"{"model":"fixture","prompt":"local fixture"}"#.to_vec(),idempotency_key:Some("fixture-job".into())}}
    fn get(path:&str)->MediaRequest{MediaRequest{method:"GET".into(),path:path.into(),content_type:None,body:vec![],idempotency_key:None}}
    fn read_request(s:&mut TcpStream)->String{
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut b=Vec::new();let mut chunk=[0u8;4096];
        loop{
            let n=s.read(&mut chunk).unwrap();if n==0{break;}b.extend_from_slice(&chunk[..n]);
            if let Some(end)=b.windows(4).position(|x|x==b"\r\n\r\n"){
                let header=String::from_utf8_lossy(&b[..end]);
                let len=header.lines().find_map(|x|x.to_ascii_lowercase().strip_prefix("content-length:").and_then(|v|v.trim().parse::<usize>().ok())).unwrap_or(0);
                if b.len()>=end+4+len{break;}
            }
            assert!(b.len()<MIB);
        }
        String::from_utf8_lossy(&b).into_owned()
    }
    fn fixture(status:&str,headers:&str,body:Vec<u8>)->(String,thread::JoinHandle<String>){
        let listener=TcpListener::bind(("127.0.0.1",0)).unwrap();let base=format!("http://{}",listener.local_addr().unwrap());
        let status=status.to_owned();let headers=headers.to_owned();
        let handle=thread::spawn(move||{
            listener.set_nonblocking(true).unwrap();
            let timeout=std::time::Instant::now()+Duration::from_secs(10);
            let (mut s,_)=loop{match listener.accept(){Ok(v)=>break v,Err(e) if e.kind()==std::io::ErrorKind::WouldBlock=>{assert!(std::time::Instant::now()<timeout,"missing fixture request");thread::sleep(Duration::from_millis(10));},Err(e)=>panic!("{e}")}};
            s.set_nonblocking(false).unwrap();
            let request=read_request(&mut s);
            let response=format!("HTTP/1.1 {status}\r\n{headers}Connection: close\r\n\r\n");
            s.write_all(response.as_bytes()).unwrap();let _=s.write_all(&body);drop(s);
            // A second network request would be an unintended retry/redirect.
            let until=std::time::Instant::now()+Duration::from_millis(250);
            while std::time::Instant::now()<until{match listener.accept(){Ok((mut second,_))=>{let _=second.write_all(b"HTTP/1.1 500 Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");panic!("unexpected second request");},Err(e) if e.kind()==std::io::ErrorKind::WouldBlock=>thread::sleep(Duration::from_millis(5)),Err(e)=>panic!("{e}")}}
            request
        });(base,handle)
    }
    #[test]
    fn store_cas_persists_identity_and_rejects_replay_and_stale_lock(){
        let dir=Temp::new();let s=MediaJobStore::new(&dir.0).unwrap();let d=draft("video.generate");s.create(&d).unwrap();
        let sub=submitting(&d,"http://127.0.0.1:18610");s.compare_and_set(&d,&sub).unwrap();
        assert_eq!(MediaJobStore::new(&dir.0).unwrap().load(&d.id).unwrap(),sub);
        assert_eq!(s.compare_and_set(&d,&sub),Err("stale job state"));
        let mut queued=sub.clone();queued.state="queued".into();queued.remote_id=Some("remote".into());queued.poll_path=Some("/v1/videos/remote".into());queued.content_path=Some("/v1/videos/remote/content".into());
        s.compare_and_set(&sub,&queued).unwrap();let mut altered=queued.clone();altered.remote_id=Some("other".into());altered.poll_path=Some("/v1/videos/other".into());altered.content_path=Some("/v1/videos/other/content".into());
        assert!(s.compare_and_set(&queued,&altered).is_err());
        let mut running=queued.clone();running.state="running".into();
        fs::write(dir.0.join("fixture-job.lock"),b"stale").unwrap();assert_eq!(s.compare_and_set(&queued,&running),Err("job locked or lock unavailable"));
        assert_eq!(s.load(&d.id).unwrap(),queued);
        assert!(s.load("../bad").is_err());
        let mut unknown=serde_json::to_value(&d).unwrap();unknown["apiKey"]=serde_json::json!("not a stored credential");
        assert!(serde_json::from_value::<MediaJobRecord>(unknown).is_err());
    }
    #[tokio::test]
    async fn native_submission_cas_allows_one_post_and_never_replays(){
        let body=br#"{"id":"remote","status":"queued"}"#.to_vec();
        let (base,server)=fixture("200 OK",&format!("Content-Type: application/json\r\nContent-Length: {}\r\n",body.len()),body);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let d=draft("video.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);let native=NativeMediaTransport::new(&d.provider_id,&base,Some("fixture-not-a-real-key")).unwrap();
        let (a,b)=tokio::join!(native.submit_once(&store,&d,&sub,post("/v1/videos")),native.submit_once(&store,&d,&sub,post("/v1/videos")));
        assert_eq!(a.is_ok() as u8+b.is_ok() as u8,1);
        let result=a.or(b).unwrap();assert_eq!(result.status,200);
        assert_eq!(store.load(&d.id).unwrap().state,"submitting");
        let wire=server.join().unwrap();let lower=wire.to_ascii_lowercase();
        assert!(wire.starts_with("POST /v1/videos HTTP/1.1\r\n"));
        assert!(lower.contains("authorization: bearer fixture-not-a-real-key\r\n"));
        assert!(lower.contains("idempotency-key: fixture-job\r\n"));assert!(!lower.contains("\r\ncookie:"));
    }
    #[tokio::test]
    async fn native_redirect_and_wrong_binding_never_forward_or_replay(){
        let (base,server)=fixture("302 Found","Location: /v1/videos\r\nContent-Length: 0\r\n",vec![]);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let d=draft("video.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap();
        assert!(native.submit_once(&store,&d,&sub,post("/v1/chat/completions")).await.is_err());
        let mut wrong=sub.clone();wrong.provider_origin=Some("https://different.example".into());
        assert!(native.submit_once(&store,&d,&wrong,post("/v1/videos")).await.is_err());
        assert_eq!(store.load(&d.id).unwrap(),d);
        let result=native.submit_once(&store,&d,&sub,post("/v1/videos")).await.unwrap();assert_eq!(result.status,302);assert!(result.body.is_empty());
        assert!(server.join().unwrap().starts_with("POST /v1/videos "));
    }
    #[tokio::test]
    async fn native_read_checks_remote_path_mime_and_signature(){
        let png=vec![137,80,78,71,13,10,26,10,0];
        let (base,server)=fixture("200 OK",&format!("Content-Type: image/png\r\nContent-Length: {}\r\n",png.len()),png.clone());
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let d=draft("image.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let mut done=sub.clone();done.state="succeeded".into();done.result_path=Some("/v1/media/fixture.png".into());store.compare_and_set(&sub,&done).unwrap();
        let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap();
        assert!(native.read(&store,&done,get("/v1/media/another.png")).await.is_err());
        assert!(native.read(&store,&done,get("https://elsewhere.example/v1/media/fixture.png")).await.is_err());
        let response=native.read(&store,&done,get("/v1/media/fixture.png")).await.unwrap();assert_eq!(response.body,png);
        assert!(server.join().unwrap().starts_with("GET /v1/media/fixture.png "));
    }
    #[tokio::test]
    async fn native_rate_limit_and_bounded_media_replies() {
        let (base,server)=fixture("429 Too Many Requests","Retry-After: 7200\r\nContent-Type: text/html\r\nContent-Length: 4\r\n",b"oops".to_vec());
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let d=draft("video.generate");store.create(&d).unwrap();let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let mut queued=sub.clone();queued.state="queued".into();queued.remote_id=Some("r1".into());queued.poll_path=Some("/v1/videos/r1".into());
        store.compare_and_set(&sub,&queued).unwrap();
        let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap();
        let result=native.read(&store,&queued,get("/v1/videos/r1")).await.unwrap();
        assert_eq!(result.status,429);assert_eq!(result.retry_after.as_deref(),Some("7200"));assert!(result.body.is_empty());
        assert!(server.join().unwrap().starts_with("GET /v1/videos/r1 "));
        for (headers,expected_error) in [("Content-Type: text/html\r\nContent-Length: 4\r\n","unexpected response MIME"),("Content-Type: image/png\r\nContent-Length: 17825792\r\n","media response too large"),("Content-Type: image/png\r\nContent-Length: 4\r\n","media signature mismatch")] {
            let (base,server)=fixture("200 OK",headers,b"oops".to_vec());
            let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
            let d=draft("image.generate");store.create(&d).unwrap();let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
            let mut done=sub.clone();done.state="succeeded".into();done.result_path=Some("/v1/media/fixture.png".into());
            store.compare_and_set(&sub,&done).unwrap();
            let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap();
            let result=native.read(&store,&done,get("/v1/media/fixture.png")).await;
            assert_eq!(result.err(),Some(expected_error));
            assert!(server.join().unwrap().starts_with("GET /v1/media/fixture.png "));
        }
    }
    #[test]
    fn route_and_origin_policy(){
        assert!(origin("http://192.168.1.1/v1").is_err());assert!(origin("https://user:pass@example.test/v1").is_err());assert!(origin("https://example.test/other").is_err());
        let d=draft("image.edit");let sub=submitting(&d,"http://127.0.0.1:1");
        let mut req=post("/v1/images/edits");assert!(validate_request(&sub,&req).is_err());
        req.content_type=Some("multipart/form-data; boundary=fixture123".into());
        assert!(validate_request(&sub,&req).is_ok());
        req.idempotency_key=Some("wrong".into());assert!(validate_request(&sub,&req).is_err());
        assert!(!safe_asset("/v1/media/.."));assert!(!safe_asset("/v1/media/x?key=secret"));
    }
}
