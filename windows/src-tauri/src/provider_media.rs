// Private native provider boundary. Deliberately not registered as a Tauri command:
// the future UI adapter must bind explicit consent, configured provider and CAS.
#![allow(dead_code)]

use futures_util::StreamExt;
use crate::media_usage::{MediaUsageTracker,MediaUsageObservation,MediaRequestKind,usage_model};
use std::sync::{Arc, Mutex};
use serde::{Deserialize, Serialize};
use std::{fs::{self, File, OpenOptions}, io::{Read, Seek, SeekFrom, Write}, path::{Path, PathBuf}, time::Duration};
use url::Url;

const MIB: usize = 1024 * 1024;
const JSON_LIMIT: usize = MIB;
const IMAGE_LIMIT: usize = 16 * MIB;
const VIDEO_LIMIT: usize = 64 * MIB;
const UPLOAD_LIMIT: usize = 24 * MIB;
const RECORD_LIMIT: usize = 16 * 1024;
const MAX_SAFE_MS:u64=9_007_199_254_740_991;
const POLL_INTERVAL_MS:u64=15_000;
const POLL_LEASE_MS:u64=150_000; // exceeds the transport's 120-second timeout
const POLL_FAILURE_LIMIT:u8=8;
pub(crate) fn media_now_ms()->MediaResult<u64>{
    let ms=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_err(|_|"invalid clock")?.as_millis();
    u64::try_from(ms).ok().filter(|v|*v<=MAX_SAFE_MS).ok_or("invalid clock")
}
fn active_poll(state:&str)->bool{matches!(state,"queued"|"running")}
fn poll_deadline(now:u64,delay:u64)->u64{now.saturating_add(delay).min(MAX_SAFE_MS)}
fn retry_seconds(raw:Option<&str>)->Option<u32>{
    raw.filter(|s|!s.is_empty()&&s.bytes().all(|b|b.is_ascii_digit())).and_then(|s|s.parse().ok())
}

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
    pub model: Option<String>,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_poll: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poll_not_before_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poll_failures: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poll_error: Option<String>,
}

impl MediaJobRecord {
    pub(crate) fn validate(&self) -> MediaResult<()> {
        if !safe_id(&self.id) || !safe_id(&self.provider_id) || self.created_at_ms > 9_007_199_254_740_991
            || !matches!(self.operation.as_str(),"image.generate"|"image.edit"|"video.generate"|"video.first_frame")
            || !matches!(self.state.as_str(),"draft"|"submitting"|"queued"|"running"|"succeeded"|"failed"|"uncertain"|"polling_stopped") {
            return Err("invalid job identity or state");
        }
        if self.model.as_ref().is_some_and(|m|usage_model(m).as_ref()!=Some(m)||self.state=="draft"){return Err("invalid stored model identifier");}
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
        let pollable=active_poll(&self.state)||self.state=="polling_stopped";
        if !pollable&&(self.auto_poll.is_some()||self.poll_not_before_ms.is_some()||self.poll_failures.is_some()||self.poll_error.is_some())
            || self.poll_not_before_ms.is_some_and(|n|n>MAX_SAFE_MS)
            || self.poll_failures.is_some_and(|n|n>POLL_FAILURE_LIMIT)
            || self.poll_error.as_deref().is_some_and(|v|!matches!(v,"transport"|"rate_limit"|"http"|"retry_after_unrecognized")) {
            return Err("invalid polling schedule");
        }
        Ok(())
    }
}
fn valid_transition(previous: &MediaJobRecord, next: &MediaJobRecord) -> MediaResult<()> {
    previous.validate()?; next.validate()?;
    if previous.id!=next.id || previous.provider_id!=next.provider_id || previous.operation!=next.operation ||
        previous.created_at_ms!=next.created_at_ms ||
        previous.state!="draft" && previous.model!=next.model ||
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
        "polling_stopped" => previous.resumed_state.as_deref()==Some(next.state.as_str()) || next.state=="polling_stopped" && next.resumed_state==previous.resumed_state,
        _ => false,
    };
    if !allowed { return Err("illegal media job transition"); }
    if next.state=="polling_stopped" && previous.state!="polling_stopped" && next.resumed_state.as_deref()!=Some(previous.state.as_str()) { return Err("incorrect resume state"); }
    Ok(())
}

fn private_new_file(path: &Path) -> std::io::Result<File> {
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)] { use std::os::unix::fs::OpenOptionsExt; options.mode(0o600); }
    options.open(path)
}
// The temporary data has no reusable path: Unix unlinks before any bytes are
// written, Windows asks the kernel to delete the file when the handle closes.
// Never scan or remove a user-selected directory on restart.
const DOWNLOAD_STAGING_DIR:&str="download-staging";
struct MediaDownloadStage { file:File, prefix:Vec<u8>, count:usize }
impl MediaDownloadStage {
    fn new(root:&Path)->MediaResult<Self>{
        let staging=MediaJobStore::new(&root.join(DOWNLOAD_STAGING_DIR))?;
        let path=staging.root.join(format!("stage-{}.part",uuid::Uuid::new_v4().simple()));
        let mut options=OpenOptions::new();
        options.create_new(true).read(true).write(true);
        #[cfg(unix)] { use std::os::unix::fs::OpenOptionsExt; options.mode(0o600); }
        #[cfg(windows)] {
            use std::os::windows::fs::OpenOptionsExt;
            // FILE_FLAG_DELETE_ON_CLOSE; no ordinary-file fallback.
            options.custom_flags(0x04000000);
        }
        let file=options.open(&path).map_err(|_|"cannot create private media staging file")?;
        #[cfg(unix)] {
            if fs::remove_file(&path).is_err(){
                drop(file);
                return Err("cannot unlink private media staging file");
            }
        }
        #[cfg(not(any(unix,windows)))] {
            drop(file); let _=fs::remove_file(&path);
            return Err("private media staging unsupported");
        }
        Ok(Self{file,prefix:Vec::with_capacity(12),count:0})
    }
    fn append(&mut self,chunk:&[u8])->MediaResult<()>{
        let prefix_bytes=(12-self.prefix.len()).min(chunk.len());
        self.prefix.extend_from_slice(&chunk[..prefix_bytes]);
        self.file.write_all(chunk).map_err(|_|"cannot write media staging file")?;
        self.count+=chunk.len();
        Ok(())
    }
    fn finish(&self)->MediaResult<()>{
        self.file.sync_all().map_err(|_|"cannot sync media staging file")
    }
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

pub(crate) struct NativeMediaTransport { provider_id:String, origin:String, key:Option<reqwest::header::HeaderValue>, client:reqwest::Client, usage:Option<Arc<MediaUsageTracker>> }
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
        Ok(Self{provider_id:provider_id.into(),origin,key,client,usage:None})
    }
    pub(crate) fn with_usage(mut self,usage:Arc<MediaUsageTracker>)->Self{self.usage=Some(usage);self}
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
        self.execute_with_stage(job,req,None).await
    }
    async fn execute_with_stage(&self,job:&MediaJobRecord,req:MediaRequest,mut stage:Option<&mut MediaDownloadStage>)->MediaResult<MediaResponse>{
        let kind=self.check_binding(job,&req)?;
        if stage.is_some() && kind==ResponseKind::Json{return Err("media staging requires a result GET");}
        let request_kind=if req.method=="POST"{MediaRequestKind::Generation}else if job.state=="succeeded"{MediaRequestKind::Download}else{MediaRequestKind::Poll};
        let started=std::time::Instant::now();
        let result=self.execute_wire(job,req,kind,stage.as_deref_mut()).await;
        if let (Some(usage),Ok(now))=(&self.usage,media_now_ms()){
            let response=result.as_ref().ok();
            usage.record(MediaUsageObservation{provider_id:&job.provider_id,model:job.model.as_deref(),operation:&job.operation,
                kind:request_kind,observed_at_ms:now,elapsed_ms:started.elapsed().as_millis().min(600_000) as u64,
                status:response.map(|r|r.status),received_bytes:response.map_or(0,|r|
                    if (200..300).contains(&r.status){stage.as_ref().map_or(r.body.len() as u64,|s|s.count as u64)}else{0})});
        }
        result
    }
    async fn execute_wire(&self,_job:&MediaJobRecord,req:MediaRequest,kind:ResponseKind,mut stage:Option<&mut MediaDownloadStage>)->MediaResult<MediaResponse>{
        let expected=format!("{}{}",self.origin,req.path);
        let mut request=if req.method=="POST"{self.client.post(&expected)}else{self.client.get(&expected)};
        request=request.header("Cache-Control","no-store").header("Accept",match kind{ResponseKind::Json=>"application/json",ResponseKind::Image=>"image/png, image/jpeg, image/webp",ResponseKind::Video=>"video/mp4"});
        if kind!=ResponseKind::Json{request=request.header(reqwest::header::ACCEPT_ENCODING,"identity");}
        if let Some(k)=&self.key{request=request.header(reqwest::header::AUTHORIZATION,k.clone());}
        if let Some(ct)=&req.content_type{request=request.header(reqwest::header::CONTENT_TYPE,ct.as_str());}
        if let Some(k)=&req.idempotency_key{request=request.header("Idempotency-Key",k.as_str());}
        if req.method=="POST"{request=request.body(req.body);}
        let response=request.send().await.map_err(|_|"media transport failed")?;
        if response.url().as_str()!=expected{return Err("unexpected response origin or route");}
        let status=response.status().as_u16();
        let retry_after=response.headers().get("retry-after").and_then(|v|v.to_str().ok()).filter(|v|v.len()<=128&&v.is_ascii()).map(str::to_owned);
        if !(200..300).contains(&status){return Ok(MediaResponse{status,content_type:None,retry_after,body:Vec::new()});}
        // A download is a new complete file, never a range/resume operation.
        // Reject partial-success headers before accepting bytes or counting 2xx.
        if kind!=ResponseKind::Json&&(status!=200||response.headers().contains_key(reqwest::header::CONTENT_RANGE)){
            return Err("incomplete media response");
        }
        let mime=response.headers().get(reqwest::header::CONTENT_TYPE).and_then(|v|v.to_str().ok()).unwrap_or("").split(';').next().unwrap_or("").trim().to_ascii_lowercase();
        if !valid_mime(kind,&mime){return Err("unexpected response MIME");}
        let max=match kind{ResponseKind::Json=>JSON_LIMIT,ResponseKind::Image=>IMAGE_LIMIT,ResponseKind::Video=>VIDEO_LIMIT};
        let declared_length=response.content_length();
        if declared_length.is_some_and(|v|v>max as u64){return Err("media response too large");}
        let mut stream=response.bytes_stream();let mut body=Vec::new();let mut count=0usize;
        while let Some(chunk)=stream.next().await{
            let data=chunk.map_err(|_|"media response interrupted")?;
            if count.saturating_add(data.len())>max{return Err("media response too large");}
            count+=data.len();
            if let Some(s)=stage.as_deref_mut(){s.append(&data)?;}else{body.extend_from_slice(&data);}
        }
        if kind!=ResponseKind::Json&&declared_length.is_some_and(|len|len!=count as u64){
            return Err("media response length mismatch");
        }
        let prefix=stage.as_ref().map_or(body.as_slice(),|s|s.prefix.as_slice());
        if !valid_signature(&mime,prefix){return Err("media signature mismatch");}
        if let Some(s)=stage.as_ref(){s.finish()?;}
        Ok(MediaResponse{status,content_type:Some(mime),retry_after,body})
    }
}

// Typed, local-only coordinator. The application must supply capabilities and
// credentials from explicitly approved configuration, not arbitrary RPC values.
#[derive(Clone, Debug, Default)]
pub(crate) struct MediaCapabilities {
    pub enabled: Vec<String>,
    pub async_images: bool,
    pub video_content: bool,
    pub idempotency_key: bool,
}
pub(crate) struct MediaReference { pub mime: String, pub bytes: Vec<u8> }
pub(crate) struct MediaInput {
    pub model: String,
    pub prompt: String,
    pub aspect_ratio: String,
    pub duration: Option<u32>,
    pub references: Vec<MediaReference>,
}
#[derive(Debug, Serialize)]
#[serde(rename_all="camelCase")]
pub(crate) struct MediaOutcome {
    pub job: MediaJobRecord,
    pub status: Option<u16>,
    pub retry_after_seconds: Option<u32>,
    pub error: Option<&'static str>,
}
impl MediaOutcome {
    fn new(job:MediaJobRecord,response:Option<&MediaResponse>,error:Option<&'static str>)->Self{
        Self{job,status:response.map(|r|r.status),retry_after_seconds:retry_seconds(response.and_then(|r|r.retry_after.as_deref())),error}
    }
}
fn media_input_request(job:&MediaJobRecord,caps:&MediaCapabilities,input:&MediaInput)->MediaResult<MediaRequest>{
    use base64::{Engine as _,engine::general_purpose::STANDARD};
    use serde_json::json;
    if job.state!="draft" || !caps.enabled.contains(&job.operation) {return Err("media capability not approved");}
    if input.model.trim().is_empty() || input.model.len()>128 || input.prompt.trim().is_empty() || input.prompt.len()>16_384 ||
        !["21:9","16:9","4:3","1:1","3:4","9:16"].contains(&input.aspect_ratio.as_str()) {return Err("invalid media input");}
    let count=input.references.len();
    let valid_count=match job.operation.as_str(){"image.edit"=>(1..=4).contains(&count),"video.first_frame"=>count==1,_=>count==0};
    if !valid_count{
        return Err("invalid reference count");
    }
    let mut total=0;
    for reference in &input.references{
        if reference.bytes.len()>8*MIB || !valid_mime(ResponseKind::Image,&reference.mime) || !valid_signature(&reference.mime,&reference.bytes){
            return Err("invalid image reference");
        }
        total+=reference.bytes.len();
    }
    if total>16*MIB{return Err("reference size limit");}
    if is_video(&job.operation) {
        if !input.duration.is_some_and(|d|(4..=30).contains(&d)){return Err("invalid video duration");}
    } else if input.duration.is_some(){return Err("unexpected duration");}
    let (path,content_type,body)=if job.operation=="image.edit"{
        let boundary=format!("MuseMedia{}",uuid::Uuid::new_v4().simple());
        // Reject even the astronomically unlikely multipart delimiter collision.
        let marker=format!("--{boundary}");
        if input.prompt.contains(&marker)||input.model.contains(&marker)||input.references.iter().any(|r|r.bytes.windows(marker.len()).any(|w|w==marker.as_bytes())){
            return Err("multipart delimiter collision");
        }
        let mut body=Vec::new();
        let mut field=|name:&str,value:&str|body.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").as_bytes());
        field("model",input.model.trim());field("prompt",&input.prompt);field("size",&input.aspect_ratio);field("response_format","url");
        if caps.async_images{field("async","true");}
        for (i,r) in input.references.iter().enumerate(){
            let ext=match r.mime.as_str(){"image/png"=>"png","image/jpeg"=>"jpg",_=>"webp"};
            body.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"image\"; filename=\"reference-{}.{ext}\"\r\nContent-Type: {}\r\n\r\n",i+1,r.mime).as_bytes());
            body.extend_from_slice(&r.bytes);body.extend_from_slice(b"\r\n");
        }
        body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
        ("/v1/images/edits",format!("multipart/form-data; boundary={boundary}"),body)
    }else{
        let mut data=json!({"model":input.model.trim(),"prompt":input.prompt});
        let path=if is_video(&job.operation){
            data["duration"]=json!(input.duration);data["aspect_ratio"]=json!(input.aspect_ratio);
            if job.operation=="video.first_frame"{
                let r=&input.references[0];
                data["images"]=json!([{"url":format!("data:{};base64,{}",r.mime,STANDARD.encode(&r.bytes))}]);
            }
            "/v1/videos"
        }else{
            data["size"]=json!(input.aspect_ratio);data["response_format"]=json!("url");
            if caps.async_images{"/v1/images/tasks"}else{"/v1/images/generations"}
        };
        (path,"application/json".into(),serde_json::to_vec(&data).map_err(|_|"cannot encode media input")?)
    };
    Ok(MediaRequest{method:"POST".into(),path:path.into(),content_type:Some(content_type),body,
        idempotency_key:caps.idempotency_key.then(||job.id.clone())})
}
fn get_media_request(path:&str)->MediaRequest{
    MediaRequest{method:"GET".into(),path:path.into(),content_type:None,body:vec![],idempotency_key:None}
}
fn media_result_path(job:&MediaJobRecord,payload:&serde_json::Value)->Option<String>{
    let raw=payload.get("url").and_then(|v|v.as_str())
        .or_else(||payload.pointer("/result/url").and_then(|v|v.as_str()))
        .or_else(||payload.pointer("/data/0/url").and_then(|v|v.as_str()))?;
    // Do not normalize escapes, dot segments, query strings, or foreign origins.
    let path=if raw.starts_with('/') { raw }else{raw.strip_prefix(job.provider_origin.as_deref()?)?};
    safe_asset(path).then(||path.to_owned())
}
fn media_uncertain(job:&MediaJobRecord)->MediaJobRecord{
    let mut next=job.clone();next.state="uncertain".into();next
}
fn media_response_job(job:&MediaJobRecord,payload:&serde_json::Value,caps:Option<&MediaCapabilities>)->MediaJobRecord{
    let mut next=job.clone();
    if !payload.is_object(){return media_uncertain(job);}
    let asset=media_result_path(job,payload);
    if job.state=="submitting"{
        let Some(caps)=caps else{return media_uncertain(job);};
        if let Some(rid)=payload.get("id") {
            let Some(rid)=rid.as_str().filter(|s|safe_id(s))else{return media_uncertain(job);};
            if !is_video(&job.operation)&&!caps.async_images{return media_uncertain(job);}
            let path=poll_path(&job.operation,rid);
            next.remote_id=Some(rid.into());next.poll_path=Some(path.clone());
            if is_video(&job.operation)&&caps.video_content{next.content_path=Some(format!("{path}/content"));}
            next.state="queued".into();
        }else if !is_video(&job.operation) && asset.is_some() && (payload.get("status").is_none() ||
            matches!(payload.get("status").and_then(|s|s.as_str()),Some("succeeded"|"completed"))){
            next.state="succeeded".into();next.result_path=asset;return next;
        }else{return media_uncertain(job);}
    }else if let Some(rid)=payload.get("id"){
        if rid.as_str()!=job.remote_id.as_deref(){return media_uncertain(job);}
    }
    next.state=match payload.get("status").and_then(|v|v.as_str()){
        None if job.state=="submitting"&&payload.get("status").is_none()=>next.state.clone(),
        Some("queued"|"pending")=>next.state.clone(),
        Some("running"|"in_progress"|"processing")=>"running".into(),
        Some("succeeded"|"completed") if asset.is_some()||next.content_path.is_some()=>"succeeded".into(),
        Some("failed"|"cancelled")=>"failed".into(),
        _=>"uncertain".into(),
    };
    if next.state=="succeeded"{next.result_path=asset;}
    next
}
impl MediaJobStore {
    /// Fail closed instead of silently omitting corrupt records. Bounded enumeration.
    pub(crate) fn list(&self)->MediaResult<Vec<MediaJobRecord>>{
        let mut jobs=Vec::new();
        for entry in fs::read_dir(&self.root).map_err(|_|"cannot list media jobs")?{
            let entry=entry.map_err(|_|"cannot list media jobs")?;
            let name=entry.file_name();
            let Some(id)=name.to_str().and_then(|s|s.strip_suffix(".json"))else{continue};
            if jobs.len()>=1000{return Err("media job list limit");}
            jobs.push(self.load(id)?);
        }
        jobs.sort_by(|a,b|b.created_at_ms.cmp(&a.created_at_ms).then_with(||a.id.cmp(&b.id)));
        Ok(jobs)
    }
    /// Local pause/resume only; does not cancel remote work or an in-flight GET.
    pub(crate) fn set_polling(&self,id:&str,enabled:bool)->MediaResult<MediaJobRecord>{
        let old=self.load(id)?;let mut next=old.clone();
        if enabled{
            if old.state!="polling_stopped"{return Err("media polling not paused");}
            next.state=old.resumed_state.clone().ok_or("missing resume state")?;next.resumed_state=None;
        }else{
            if !matches!(old.state.as_str(),"queued"|"running"){return Err("media polling not active");}
            next.state="polling_stopped".into();next.resumed_state=Some(old.state.clone());
        }
        self.compare_and_set(&old,&next)?;Ok(next)
    }
    pub(crate) fn set_auto_poll(&self,old:&MediaJobRecord,enabled:bool)->MediaResult<MediaJobRecord>{
        if !active_poll(&old.state)&&!(old.state=="polling_stopped"&&!enabled){return Err("media polling not active");}
        let mut next=old.clone();
        next.auto_poll=enabled.then_some(true);
        self.compare_and_set(old,&next)?;Ok(next)
    }
    fn provider_wait(jobs:&[MediaJobRecord],job:&MediaJobRecord,now:u64)->bool{
        jobs.iter().any(|v|v.provider_id==job.provider_id&&v.provider_origin==job.provider_origin&&
            matches!(v.poll_error.as_deref(),Some("rate_limit"|"retry_after_unrecognized"))&&v.poll_not_before_ms.is_some_and(|d|d>now))
    }
    pub(crate) fn due_jobs(&self,now:u64)->MediaResult<Vec<MediaJobRecord>>{
        let jobs=self.list()?;
        let mut due:Vec<_>=jobs.iter().filter(|j|active_poll(&j.state)&&j.auto_poll==Some(true)&&
            j.poll_not_before_ms.unwrap_or(0)<=now&&!Self::provider_wait(&jobs,j,now)&&
            matches!(fs::symlink_metadata(self.root.join(format!("{}.lock",j.id))),Err(e) if e.kind()==std::io::ErrorKind::NotFound)).cloned().collect();
        due.sort_by(|a,b|a.poll_not_before_ms.unwrap_or(0).cmp(&b.poll_not_before_ms.unwrap_or(0))
            .then_with(||a.created_at_ms.cmp(&b.created_at_ms)).then_with(||a.id.cmp(&b.id)));
        Ok(due)
    }
}
fn apply_poll_schedule(job:&mut MediaJobRecord,response:Option<&MediaResponse>,now:u64){
    if !active_poll(&job.state){
        job.auto_poll=None;job.poll_not_before_ms=None;job.poll_failures=None;job.poll_error=None;return;
    }
    if response.is_some_and(|r|(200..300).contains(&r.status)){
        job.poll_not_before_ms=Some(poll_deadline(now,POLL_INTERVAL_MS));
        job.poll_failures=None;job.poll_error=None;return;
    }
    let failures=job.poll_failures.unwrap_or(0).saturating_add(1).min(POLL_FAILURE_LIMIT);
    job.poll_failures=Some(failures);
    let exponential=(15_000u64 << (failures-1)).min(300_000);
    let (delay,error,stop)=match response{
        Some(r) if r.status==429=>{
            let parsed=retry_seconds(r.retry_after.as_deref());
            let unrecognized=r.retry_after.is_some()&&parsed.is_none();
            (parsed.map(|n|u64::from(n)*1000).unwrap_or(60_000).max(exponential),
                if unrecognized{"retry_after_unrecognized"}else{"rate_limit"},unrecognized)
        },
        Some(r) if r.status==408||r.status==503||(500..600).contains(&r.status)=>{
            let parsed=retry_seconds(r.retry_after.as_deref());
            (parsed.map(|n|u64::from(n)*1000).unwrap_or(0).max(exponential),"http",r.retry_after.is_some()&&parsed.is_none())
        },
        Some(_)=>(60_000,"http",true),
        None=>(exponential,"transport",false),
    };
    job.poll_not_before_ms=Some(poll_deadline(now,delay));job.poll_error=Some(error.into());
    if stop||failures>=POLL_FAILURE_LIMIT{job.auto_poll=None;}
}
impl NativeMediaTransport {
    pub(crate) fn create_draft(&self,store:&MediaJobStore,op:&str,caps:&MediaCapabilities)->MediaResult<MediaJobRecord>{
        if !caps.enabled.iter().any(|s|s==op){return Err("media capability not approved");}
        let now=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_err(|_|"invalid clock")?.as_millis();
        let draft=MediaJobRecord{id:uuid::Uuid::new_v4().to_string(),provider_id:self.provider_id.clone(),operation:op.into(),state:"draft".into(),
            created_at_ms:u64::try_from(now).map_err(|_|"invalid clock")?,provider_origin:Some(self.origin.clone()),model:None,remote_id:None,
            poll_path:None,content_path:None,result_path:None,resumed_state:None,auto_poll:None,poll_not_before_ms:None,poll_failures:None,poll_error:None};
        store.create(&draft)?;Ok(draft)
    }
    /// The native coordinator owns the ONLY pre-POST compare-and-set.
    /// A losing caller returns before I/O and cannot overwrite the winner.
    pub(crate) async fn submit_job(&self,store:&MediaJobStore,id:&str,caps:&MediaCapabilities,input:&MediaInput)->MediaResult<MediaOutcome>{
        let draft=store.load(id)?;
        let req=media_input_request(&draft,caps,input)?;
        let mut begun=draft.clone();begun.state="submitting".into();begun.model=usage_model(&input.model);
        begun.provider_origin=Some(self.origin.clone());
        self.check_binding(&begun,&req)?;
        store.compare_and_set(&draft,&begun)?;
        let exchange=self.execute(&begun,req).await;
        let outcome=match exchange{
            Ok(r) if (200..300).contains(&r.status)=>{
                let next=serde_json::from_slice(&r.body).map(|v|media_response_job(&begun,&v,Some(caps))).unwrap_or_else(|_|media_uncertain(&begun));
                let error=(next.state=="uncertain").then_some("bad_response");
                MediaOutcome::new(next,Some(&r),error)
            },
            Ok(r)=>MediaOutcome::new(media_uncertain(&begun),Some(&r),Some("http")),
            Err(_)=>MediaOutcome::new(media_uncertain(&begun),None,Some("transport")),
        };
        store.compare_and_set(&begun,&outcome.job)?;
        Ok(outcome)
    }
    /// Persist a cooldown claim before one GET, even for manual polling.
    /// A crashed renderer/app cannot immediately repeat that in-flight poll.
    pub(crate) async fn poll_job(&self,store:&MediaJobStore,id:&str)->MediaResult<MediaOutcome>{
        self.poll_with_clock(store,id,false,media_now_ms).await
    }
    pub(crate) fn check_auto_poll(&self,job:&MediaJobRecord)->MediaResult<()>{
        if !active_poll(&job.state){return Err("media polling not active");}
        self.check_binding(job,&get_media_request(job.poll_path.as_deref().ok_or("missing poll route")?))?;
        Ok(())
    }
    pub(crate) async fn poll_auto_job(&self,store:&MediaJobStore,id:&str)->MediaResult<MediaOutcome>{
        self.poll_with_clock(store,id,true,media_now_ms).await
    }
    async fn poll_with_clock(&self,store:&MediaJobStore,id:&str,automatic:bool,clock:impl Fn()->MediaResult<u64>)->MediaResult<MediaOutcome>{
        let old=store.load(id)?;
        let path=old.poll_path.as_deref().ok_or("missing poll route")?;
        let request=get_media_request(path);
        self.check_binding(&old,&request)?;
        let now=clock()?;
        if !active_poll(&old.state)||automatic&&old.auto_poll!=Some(true)||old.poll_not_before_ms.is_some_and(|d|d>now)
            || MediaJobStore::provider_wait(&store.list()?,&old,now){return Err("media poll paused or waiting");}
        let mut claim=old.clone();claim.poll_not_before_ms=Some(poll_deadline(now,POLL_LEASE_MS));
        store.compare_and_set(&old,&claim)?;
        let response=self.read(store,&claim,request).await.ok();
        let mut next=match &response {
            Some(r) if (200..300).contains(&r.status)=>serde_json::from_slice(&r.body)
                .map(|v|media_response_job(&claim,&v,None)).unwrap_or_else(|_|media_uncertain(&claim)),
            _=>claim.clone(),
        };
        apply_poll_schedule(&mut next,response.as_ref(),clock()?.max(now));
        store.compare_and_set(&claim,&next)?;
        let error=match &response{None=>Some("transport"),Some(r) if !(200..300).contains(&r.status)=>Some("http"),
            _ if next.state=="uncertain"=>Some("bad_response"),_=>None};
        Ok(MediaOutcome::new(next,response.as_ref(),error))
    }
    /// Result bytes remain native; a future UI must choose a safe save destination.
    pub(crate) async fn download_job(&self,store:&MediaJobStore,id:&str)->MediaResult<MediaResponse>{
        let job=store.load(id)?;
        if job.state!="succeeded"{return Err("media not completed");}
        let path=job.result_path.as_deref().or(job.content_path.as_deref()).ok_or("missing result route")?;
        self.read(store,&job,get_media_request(path)).await
    }
}


// Result handling is deliberately native. Renderer may supply only a job ID;
// neither the downloaded bytes nor the save/preview path are returned to IPC.
const PREVIEW_MAX_FILES:usize=8;
const PREVIEW_MAX_BYTES:u64=128*MIB as u64;
const PREVIEW_EXTENSIONS:&[&str]=&["png","jpg","webp","mp4"];

enum MediaResultBacking {
    Disk(Mutex<File>),
    #[cfg(test)] Memory(Vec<u8>),
}
pub(crate) struct MediaResultFile {
    mime:String,
    extension:&'static str,
    backing:MediaResultBacking,
    byte_count:usize,
    job_id:String,
}
#[derive(Serialize)]
#[serde(rename_all="camelCase")]
pub(crate) struct MediaFileOutcome {
    pub action:&'static str,
    pub mime:String,
    pub byte_count:usize,
}
#[derive(Serialize)]
#[serde(rename_all="camelCase")]
pub(crate) struct MediaCacheOutcome {
    pub removed:usize,
    pub remaining:usize,
}
impl MediaResultFile {
    fn validate_result(job:&MediaJobRecord,status:u16,mime:&str,len:usize,prefix:&[u8])->MediaResult<&'static str>{
        job.validate()?;
        if job.state!="succeeded" || status!=200{return Err("complete media result unavailable");}
        let kind=if is_video(&job.operation){ResponseKind::Video}else{ResponseKind::Image};
        let limit=if kind==ResponseKind::Video{VIDEO_LIMIT}else{IMAGE_LIMIT};
        if len==0||len>limit||!valid_mime(kind,mime)||!valid_signature(mime,prefix){
            return Err("invalid result MIME, signature or size");
        }
        Ok(match mime{"image/png"=>"png","image/jpeg"=>"jpg","image/webp"=>"webp","video/mp4"=>"mp4",_=>return Err("unsupported media result")})
    }
    #[cfg(test)]
    fn from_response(job:&MediaJobRecord,response:MediaResponse)->MediaResult<Self>{
        let mime=response.content_type.ok_or("missing result MIME")?;
        let byte_count=response.body.len();
        let extension=Self::validate_result(job,response.status,&mime,byte_count,&response.body)?;
        Ok(Self{mime,extension,backing:MediaResultBacking::Memory(response.body),byte_count,job_id:job.id.clone()})
    }
    fn from_stage(job:&MediaJobRecord,response:MediaResponse,stage:MediaDownloadStage)->MediaResult<Self>{
        let mime=response.content_type.ok_or("missing result MIME")?;
        let byte_count=stage.count;
        let extension=Self::validate_result(job,response.status,&mime,byte_count,&stage.prefix)?;
        Ok(Self{mime,extension,backing:MediaResultBacking::Disk(Mutex::new(stage.file)),byte_count,job_id:job.id.clone()})
    }
    fn copy_to(&self,target:&mut File)->MediaResult<()>{
        match &self.backing{
            MediaResultBacking::Disk(source)=>{
                let mut source=source.lock().map_err(|_|"media staging unavailable")?;
                source.seek(SeekFrom::Start(0)).map_err(|_|"cannot read media staging file")?;
                let bytes=std::io::copy(&mut (&mut *source).take(self.byte_count as u64+1),target)
                    .map_err(|_|"cannot copy media staging file")?;
                if bytes!=self.byte_count as u64{return Err("media staging length mismatch");}
            }
            #[cfg(test)] MediaResultBacking::Memory(bytes)=>target.write_all(bytes).map_err(|_|"cannot write media file")?,
        }
        Ok(())
    }
    pub(crate) fn extension(&self)->&'static str{self.extension}
    pub(crate) fn suggested_name(&self)->String{format!("muse-{}.{}",self.job_id,self.extension)}
    pub(crate) fn outcome(&self,action:&'static str)->MediaFileOutcome{
        MediaFileOutcome{action,mime:self.mime.clone(),byte_count:self.byte_count}
    }
    /// Explicitly selected local destination only. Write then atomically publish
    /// using a same-directory hard link, which never overwrites an existing file
    /// or symlink. Unsupported filesystems fail closed, no unsafe fallback.
    pub(crate) fn save_new(&self,target:&Path)->MediaResult<()>{
        if !target.is_absolute() || !target.extension().and_then(|p|p.to_str()).is_some_and(|ext|ext.eq_ignore_ascii_case(self.extension)){
            return Err("save destination must have matching media extension");
        }
        let name=target.file_name().and_then(|p|p.to_str()).ok_or("invalid save destination")?;
        if name.chars().any(|c|c.is_control()||c==':'){return Err("invalid save filename");}
        let parent=target.parent().ok_or("invalid save directory")?;
        let tmp=parent.join(format!(".muse-media-{}.part",uuid::Uuid::new_v4().simple()));
        let mut f=private_new_file(&tmp).map_err(|_|"cannot create temporary media file")?;
        let result=(||{
            self.copy_to(&mut f)?;
            f.sync_all().map_err(|_|"cannot write media file")?;
            drop(f);
            fs::hard_link(&tmp,target).map_err(|_|"cannot save media file: existing destination or unsupported filesystem")?;
            Ok(())
        })();
        let _=fs::remove_file(&tmp);
        result
    }
}
impl NativeMediaTransport {
    pub(crate) async fn download_result_file(&self,store:&MediaJobStore,id:&str)->MediaResult<MediaResultFile>{
        let job=store.load(id)?;
        if job.state!="succeeded"{return Err("media not completed");}
        let path=job.result_path.as_deref().or(job.content_path.as_deref()).ok_or("missing result route")?;
        let request=get_media_request(path);
        self.check_binding(&job,&request)?;
        let mut stage=MediaDownloadStage::new(&store.root)?;
        if store.load(id)?!=job{return Err("invalid or stale read");}
        let response=self.execute_with_stage(&job,request,Some(&mut stage)).await?;
        MediaResultFile::from_stage(&job,response,stage)
    }
}
fn is_preview_filename(name:&str)->bool{
    let Some(name)=name.strip_prefix("preview-")else{return false};
    let Some((id,ext))=name.split_once('.')else{return false};
    id.len()==32&&id.bytes().all(|b|b.is_ascii_hexdigit())&&PREVIEW_EXTENSIONS.contains(&ext)
}
pub(crate) struct MediaPreviewCache{root:PathBuf}
impl MediaPreviewCache{
    pub(crate) fn new(root:&Path)->MediaResult<Self>{
        // Separate private directory, same symlink/permission checks as job storage.
        MediaJobStore::new(root)?;
        Ok(Self{root:root.to_path_buf()})
    }
    fn lock(&self)->MediaResult<JobLock>{
        let path=self.root.join("preview-cache.lock");
        let file=private_new_file(&path).map_err(|_|"preview cache locked or unavailable")?;
        Ok(JobLock{path,file:Some(file)})
    }
    fn entries(&self)->MediaResult<Vec<(PathBuf,u64)>>{
        let mut files=Vec::new();
        for (idx,entry) in fs::read_dir(&self.root).map_err(|_|"cannot inspect preview cache")?.enumerate(){
            if idx>=4096{return Err("preview cache directory entry limit");}
            let entry=entry.map_err(|_|"cannot inspect preview cache")?;
            let path=entry.path();
            let name=entry.file_name();
            if !name.to_str().is_some_and(is_preview_filename){continue;}
            let metadata=fs::symlink_metadata(&path).map_err(|_|"cannot inspect preview cache")?;
            if !metadata.is_file()||metadata.file_type().is_symlink(){return Err("unsafe preview cache entry");}
            files.push((path,metadata.len()));
        }
        Ok(files)
    }
    pub(crate) fn store(&self,file:&MediaResultFile)->MediaResult<PathBuf>{
        let _lock=self.lock()?;
        let entries=self.entries()?;
        let size=entries.iter().try_fold(0u64,|acc,(_,n)|acc.checked_add(*n)).ok_or("preview cache size overflow")?;
        if entries.len()>=PREVIEW_MAX_FILES||size.saturating_add(file.byte_count as u64)>PREVIEW_MAX_BYTES{
            return Err("preview cache full: clear preview cache explicitly");
        }
        let target=self.root.join(format!("preview-{}.{}",uuid::Uuid::new_v4().simple(),file.extension()));
        file.save_new(&target)?;
        Ok(target)
    }
    pub(crate) fn clear(&self)->MediaResult<MediaCacheOutcome>{
        let _lock=self.lock()?;
        let entries=self.entries()?;
        let mut removed=0;
        let mut remaining=0;
        for (path,_) in entries{
            if fs::remove_file(path).is_ok(){removed+=1;}else{remaining+=1;}
        }
        Ok(MediaCacheOutcome{removed,remaining})
    }
}

// Experimental desktop adapter: configured numeric HTTP loopback only.
// No raw URL, key, method, remote ID or paths from the renderer.
#[derive(Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub(crate) struct MediaBridgeDraft {
    pub provider_id:String,
    pub operation:String,
}
#[derive(Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub(crate) struct MediaBridgeReference {mime:String,base64:String}
#[derive(Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub(crate) struct MediaBridgeSubmit {
    pub id:String,
    model:String,
    prompt:String,
    aspect_ratio:String,
    duration:Option<u32>,
    references:Vec<MediaBridgeReference>,
    async_images:bool,
    video_content:bool,
    idempotency_key:bool,
}
pub(crate) fn bridge_arg<T:serde::de::DeserializeOwned>(args:&[serde_json::Value])->MediaResult<T>{
    let [arg]=args else{return Err("invalid media arguments");};
    if !arg.is_object(){return Err("invalid media arguments");}
    serde_json::from_value(arg.clone()).map_err(|_|"invalid media arguments")
}
pub(crate) fn bridge_id(args:&[serde_json::Value])->MediaResult<&str>{
    let [arg]=args else{return Err("invalid media arguments");};
    arg.as_str().filter(|s|safe_id(s)).ok_or("invalid media job identity")
}
fn reasonable_model(s:&str)->bool{
    !s.chars().any(|c|c.is_control()||matches!(c,'\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}
impl NativeMediaTransport{
    /// The existing configured provider record alone determines the credential.
    /// No environment-key fallback, no current account session, no external HTTP.
    pub(crate) fn new_local_provider(id:&str,base:&str,auth:&str,key:&str)->MediaResult<Self>{
        let canonical=origin(base)?;
        if !canonical.starts_with("http://"){return Err("desktop media preview requires numeric HTTP loopback provider");}
        let key=match auth{
            "none"=>None,
            "bearer" if !key.is_empty()=>Some(key),
            _=>return Err("local media provider requires explicit authentication configuration"),
        };
        Self::new(id,&canonical,key)
    }
    pub(crate) fn bridge_create_draft(&self,store:&MediaJobStore,args:&MediaBridgeDraft)->MediaResult<MediaJobRecord>{
        if args.provider_id!=self.provider_id{return Err("provider binding changed");}
        let caps=MediaCapabilities{enabled:vec![args.operation.clone()],..Default::default()};
        self.create_draft(store,&args.operation,&caps)
    }
    /// Preflight before asking for native consent. Never makes a network request.
    pub(crate) fn bridge_prepare_submit(&self,store:&MediaJobStore,args:MediaBridgeSubmit)->MediaResult<(MediaInput,MediaCapabilities,String)>{
        use base64::{Engine as _,engine::general_purpose::STANDARD};
        let job=store.load(&args.id)?;
        if job.provider_id!=self.provider_id||job.provider_origin.as_deref()!=Some(self.origin.as_str())||job.state!="draft"{
            return Err("invalid or stale media draft");
        }
        if !reasonable_model(&args.model){return Err("invalid model name");}
        if (is_video(&job.operation)&&args.async_images)||(!is_video(&job.operation)&&args.video_content){
            return Err("capability does not match media operation");
        }
        let mut refs=Vec::new();let mut total=0usize;
        if args.references.len()>4{return Err("too many image references");}
        for r in args.references{
            if r.base64.len()>((8*MIB+2)/3)*4{return Err("image reference too large");}
            let bytes=STANDARD.decode(r.base64).map_err(|_|"invalid reference encoding")?;
            total=total.checked_add(bytes.len()).ok_or("reference size limit")?;
            if total>16*MIB{return Err("reference size limit");}
            refs.push(MediaReference{mime:r.mime,bytes});
        }
        let input=MediaInput{model:args.model,prompt:args.prompt,aspect_ratio:args.aspect_ratio,duration:args.duration,references:refs};
        let caps=MediaCapabilities{enabled:vec![job.operation.clone()],async_images:args.async_images,
            video_content:args.video_content,idempotency_key:args.idempotency_key};
        let request=media_input_request(&job,&caps,&input)?;
        let mut begun=job.clone();begun.state="submitting".into();
        self.check_binding(&begun,&request)?;
        let summary=format!("Provider: {}\nEndpoint: {}\nOperation: {}\nModel: {}\nAspect: {}\nDuration: {}\nPrompt: {} UTF-8 bytes\nReference images: {}\nAsync images: {} · Video content: {} · Idempotency header: {}\n\nAllow one generation submission? A local gateway may forward data to an external service or incur charges. No automatic resubmission.",
            job.provider_id,self.origin,job.operation,input.model.trim(),input.aspect_ratio,input.duration.map(|d|format!("{d}s")).unwrap_or_else(||"-".into()),
            input.prompt.len(),input.references.len(),caps.async_images,caps.video_content,caps.idempotency_key);
        Ok((input,caps,summary))
    }
}

// Manager-only metadata bridge; no URLs, keys, raw request bodies or network.
// The general Relay/MCP dispatch must never call this function.
pub(crate) fn dispatch_media_metadata(root:&Path,method:&str,args:&[serde_json::Value])->MediaResult<serde_json::Value>{
    let store=MediaJobStore::new(root)?;
    if method=="mediaJobList"&&args.is_empty(){
        return serde_json::to_value(store.list()?).map_err(|_|"cannot encode media jobs");
    }
    let [id]=args else{return Err("invalid media metadata arguments");};
    let id=id.as_str().filter(|s|safe_id(s)).ok_or("invalid media job identity")?;
    let job=match method{
        "mediaJobGet"=>store.load(id)?,
        "mediaJobPause"=>store.set_polling(id,false)?,
        "mediaJobResume"=>store.set_polling(id,true)?,
        "mediaJobAutoStop"=>{let old=store.load(id)?;store.set_auto_poll(&old,false)?},
        _=>return Err("unsupported media metadata method"),
    };
    serde_json::to_value(job).map_err(|_|"cannot encode media job")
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
            provider_origin:None,model:None,remote_id:None,poll_path:None,content_path:None,result_path:None,resumed_state:None,auto_poll:None,poll_not_before_ms:None,poll_failures:None,poll_error:None}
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
    fn caps()->MediaCapabilities{
        MediaCapabilities{enabled:["image.generate","image.edit","video.generate","video.first_frame"].iter().map(|s|s.to_string()).collect(),
            async_images:false,video_content:true,idempotency_key:true}
    }
    fn input()->MediaInput{
        MediaInput{model:"fixture".into(),prompt:"local fixture".into(),aspect_ratio:"16:9".into(),duration:None,references:vec![]}
    }
    fn ref_image()->MediaReference{MediaReference{mime:"image/png".into(),bytes:vec![137,80,78,71,13,10,26,10,0]}}
    #[test]
    fn coordinator_four_request_shapes_and_preflight(){
        let mut c=caps();let mut i=input();let d=draft("image.generate");
        let r=media_input_request(&d,&c,&i).unwrap();
        assert_eq!(r.path,"/v1/images/generations");assert_eq!(serde_json::from_slice::<serde_json::Value>(&r.body).unwrap()["size"],"16:9");
        c.async_images=true;assert_eq!(media_input_request(&d,&c,&i).unwrap().path,"/v1/images/tasks");
        let edit=draft("image.edit");assert!(media_input_request(&edit,&c,&i).is_err());
        i.references.push(ref_image());let r=media_input_request(&edit,&c,&i).unwrap();
        assert_eq!(r.path,"/v1/images/edits");assert!(r.content_type.unwrap().starts_with("multipart/form-data; boundary="));
        let body=String::from_utf8_lossy(&r.body);
        assert!(body.contains("name=\"image\"; filename=\"reference-1.png\""));assert!(body.contains("name=\"async\"\r\n\r\ntrue"));
        i.duration=Some(6);let r=media_input_request(&draft("video.first_frame"),&c,&i).unwrap();
        assert_eq!(r.path,"/v1/videos");let json:serde_json::Value=serde_json::from_slice(&r.body).unwrap();
        assert_eq!(json["duration"],6);assert!(json["images"][0]["url"].as_str().unwrap().starts_with("data:image/png;base64,"));
        i.references.clear();assert!(media_input_request(&draft("video.generate"),&c,&i).is_ok());
        i.duration=Some(31);assert!(media_input_request(&draft("video.generate"),&c,&i).is_err());
        assert!(media_input_request(&d,&MediaCapabilities::default(),&input()).is_err());
    }
    #[tokio::test]
    async fn coordinator_single_submit_persists_result_and_never_replays(){
        let body=br#"{"data":[{"url":"/v1/media/fixture.png"}]}"#.to_vec();
        let (base,server)=fixture("200 OK",&format!("Content-Type: application/json\r\nContent-Length: {}\r\n",body.len()),body);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let native=NativeMediaTransport::new("fixture-provider",&base,None).unwrap();let caps=caps();let input=input();
        let d=native.create_draft(&store,"image.generate",&caps).unwrap();
        let (a,b)=tokio::join!(native.submit_job(&store,&d.id,&caps,&input),native.submit_job(&store,&d.id,&caps,&input));
        assert_eq!(a.is_ok() as u8+b.is_ok() as u8,1);
        let result=a.or(b).unwrap();assert_eq!(result.job.state,"succeeded");assert_eq!(result.job.result_path.as_deref(),Some("/v1/media/fixture.png"));
        assert!(native.submit_job(&store,&d.id,&caps,&input).await.is_err());
        assert_eq!(MediaJobStore::new(&dir.0).unwrap().list().unwrap(),vec![result.job]);
        let wire=server.join().unwrap();assert!(wire.starts_with("POST /v1/images/generations "));
        assert!(wire.contains("\"response_format\":\"url\""));
        let raw=fs::read_to_string(store.path(&d.id).unwrap()).unwrap();
        assert!(!raw.contains("local fixture"));assert!(!raw.contains("prompt"));
    }
    #[tokio::test]
    async fn coordinator_polls_pauses_reopens_without_post(){
        let body=br#"{"id":"r1","status":"completed","result":{"url":"/v1/media/fixture.mp4"}}"#.to_vec();
        let (base,server)=fixture("200 OK",&format!("Content-Type: application/json\r\nContent-Length: {}\r\n",body.len()),body);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let usage=Arc::new(MediaUsageTracker::new(&dir.0.join("usage")));
        let native=NativeMediaTransport::new("fixture-provider",&base,None).unwrap().with_usage(Arc::clone(&usage));let c=caps();
        let d=native.create_draft(&store,"video.generate",&c).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let queued=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&c));
        store.compare_and_set(&sub,&queued).unwrap();
        assert_eq!(store.set_polling(&d.id,false).unwrap().state,"polling_stopped");
        assert!(native.poll_job(&store,&d.id).await.is_err());
        let store=MediaJobStore::new(&dir.0).unwrap();assert_eq!(store.list().unwrap()[0].state,"polling_stopped");
        assert_eq!(store.set_polling(&d.id,true).unwrap(),queued);
        let outcome=native.poll_job(&store,&d.id).await.unwrap();
        assert_eq!(outcome.job.state,"succeeded");assert_eq!(outcome.job.result_path.as_deref(),Some("/v1/media/fixture.mp4"));
        assert_eq!(store.load(&d.id).unwrap(),outcome.job);
        assert!(server.join().unwrap().starts_with("GET /v1/videos/r1 "));
        let observed=usage.snapshot();assert!(observed.available);assert_eq!(observed.rows.len(),1);
        assert_eq!(observed.rows[0].poll.attempts,1);assert_eq!(observed.rows[0].generation.attempts,0);
        assert_eq!(observed.rows[0].poll.validated_2xx,1);
    }
    #[tokio::test]
    async fn poll_rate_limit_is_persistent_and_blocks_early_get(){
        let (base,server)=fixture("429 Too Many Requests","Retry-After: 7200\r\nContent-Length: 0\r\n",vec![]);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let native=NativeMediaTransport::new("fixture-provider",&base,None).unwrap();let c=caps();
        let d=native.create_draft(&store,"video.generate",&c).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let queued=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&c));
        store.compare_and_set(&sub,&queued).unwrap();
        let now=1_700_000_000_000u64;
        assert!(store.due_jobs(now).unwrap().is_empty());
        assert!(native.poll_with_clock(&store,&d.id,true,||Ok(now)).await.is_err());
        let opted=store.set_auto_poll(&queued,true).unwrap();
        assert_eq!(store.due_jobs(now).unwrap(),vec![opted]);
        let rate=native.poll_with_clock(&store,&d.id,true,||Ok(now)).await.unwrap();
        assert_eq!(rate.status,Some(429));assert_eq!(rate.retry_after_seconds,Some(7200));
        assert_eq!(rate.job.state,"queued");assert_eq!(rate.job.poll_not_before_ms,Some(now+7_200_000));
        assert_eq!(rate.job.poll_error.as_deref(),Some("rate_limit"));
        let reopened=MediaJobStore::new(&dir.0).unwrap();
        assert_eq!(reopened.load(&d.id).unwrap(),rate.job);
        assert!(reopened.due_jobs(now+7_199_999).unwrap().is_empty());
        assert!(native.poll_with_clock(&reopened,&d.id,false,||Ok(now+1)).await.is_err());
        let stopped=reopened.set_polling(&d.id,false).unwrap();assert_eq!(stopped.auto_poll,Some(true));
        assert!(reopened.due_jobs(now+7_200_000).unwrap().is_empty());
        let resumed=reopened.set_polling(&d.id,true).unwrap();assert_eq!(resumed.poll_not_before_ms,rate.job.poll_not_before_ms);
        assert_eq!(reopened.due_jobs(now+7_200_000).unwrap(),vec![resumed.clone()]);
        let off=reopened.set_auto_poll(&resumed,false).unwrap();assert!(off.auto_poll.is_none());
        assert!(reopened.due_jobs(now+7_200_000).unwrap().is_empty());
        assert!(server.join().unwrap().starts_with("GET /v1/videos/r1 "));
    }
    #[test]
    fn poll_schedule_has_bounded_backoff_and_terminal_cleanup(){
        let base="http://127.0.0.1:1234";let c=caps();let d=draft("video.generate");
        let sub=submitting(&d,base);let mut job=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&c));
        job.auto_poll=Some(true);
        apply_poll_schedule(&mut job,None,10_000);assert_eq!(job.poll_not_before_ms,Some(25_000));
        apply_poll_schedule(&mut job,None,25_000);assert_eq!(job.poll_not_before_ms,Some(55_000));
        for _ in 2..8{apply_poll_schedule(&mut job,None,55_000);}
        assert_eq!(job.poll_failures,Some(8));assert_eq!(job.poll_not_before_ms,Some(355_000));assert!(job.auto_poll.is_none());
        job.auto_poll=Some(true);job.poll_failures=None;
        let r=MediaResponse{status:429,content_type:None,retry_after:Some("Wed, 01 Jan 2030 00:00:00 GMT".into()),body:vec![]};
        apply_poll_schedule(&mut job,Some(&r),10_000);assert_eq!(job.poll_error.as_deref(),Some("retry_after_unrecognized"));assert!(job.auto_poll.is_none());
        let other=MediaJobRecord{id:"other".into(),poll_error:None,poll_not_before_ms:None,..job.clone()};
        assert!(MediaJobStore::provider_wait(&[job.clone()],&other,10_100));
        let mut next=job;next.state="failed".into();apply_poll_schedule(&mut next,Some(&r),10_100);
        assert!(next.poll_not_before_ms.is_none()&&next.poll_error.is_none()&&next.poll_failures.is_none()&&next.auto_poll.is_none());
        next.validate().unwrap();
    }
    #[test]
    fn persisted_poll_claim_prevents_duplicate_worker(){
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let c=caps();let d=draft("video.generate");
        store.create(&d).unwrap();let sub=submitting(&d,"http://127.0.0.1:1234");store.compare_and_set(&d,&sub).unwrap();
        let queued=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&c));store.compare_and_set(&sub,&queued).unwrap();
        let opted=store.set_auto_poll(&queued,true).unwrap();
        let now=123_000;let mut claimed=opted.clone();claimed.poll_not_before_ms=Some(now+POLL_LEASE_MS);
        store.compare_and_set(&opted,&claimed).unwrap();
        assert!(store.compare_and_set(&opted,&claimed).is_err());
        let restarted=MediaJobStore::new(&dir.0).unwrap();
        assert!(restarted.due_jobs(now+POLL_LEASE_MS-1).unwrap().is_empty());
        assert_eq!(restarted.due_jobs(now+POLL_LEASE_MS).unwrap(),vec![claimed]);
    }
    #[tokio::test]
    async fn coordinator_http_failure_marks_submission_uncertain(){
        let (base,server)=fixture("429 Too Many Requests","Retry-After: 7200\r\nContent-Length: 0\r\n",vec![]);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let usage=Arc::new(MediaUsageTracker::new(&dir.0.join("usage")));let native=NativeMediaTransport::new("fixture-provider",&base,None).unwrap().with_usage(Arc::clone(&usage));
        let c=caps();let mut i=input();i.duration=Some(6);let d=native.create_draft(&store,"video.generate",&c).unwrap();
        let result=native.submit_job(&store,&d.id,&c,&i).await.unwrap();
        assert_eq!(result.job.state,"uncertain");assert_eq!(result.retry_after_seconds,Some(7200));assert_eq!(result.error,Some("http"));
        assert!(native.submit_job(&store,&d.id,&c,&i).await.is_err());
        assert!(server.join().unwrap().starts_with("POST /v1/videos "));
        let snap=usage.snapshot();assert!(snap.available);assert_eq!(snap.rows.len(),1);
        assert_eq!(snap.rows[0].generation.attempts,1);assert_eq!(snap.rows[0].generation.rate_limited,1);
        assert_eq!(snap.rows[0].model.as_deref(),Some(i.model.as_str()));
    }
    #[test]
    fn coordinator_response_parser_rejects_foreign_and_ambiguous_results(){
        let c=caps();let d=draft("image.generate");let sub=submitting(&d,"http://127.0.0.1:1234");
        for url in ["https://other.example/v1/media/x.png","/v1/media/../x.png","/v1/media/x.png?token=no","//127.0.0.1:1234/v1/media/x.png"]{
            assert_eq!(media_response_job(&sub,&serde_json::json!({"data":[{"url":url}]}),Some(&c)).state,"uncertain");
        }
        assert_eq!(media_response_job(&sub,&serde_json::json!({"id":"unexpected","status":"queued"}),Some(&c)).state,"uncertain");
        let mut c=c;c.async_images=true;
        let queued=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&c));
        assert_eq!(queued.poll_path.as_deref(),Some("/v1/images/tasks/r1"));
        assert_eq!(media_response_job(&queued,&serde_json::json!({"id":"other","status":"completed","url":"/v1/media/ok.png"}),None).state,"uncertain");
        assert_eq!(media_response_job(&queued,&serde_json::json!({"id":"r1","status":"unknown"}),None).remote_id,Some("r1".into()));
        assert_eq!(media_response_job(&queued,&serde_json::json!({"status":"completed"}),None).state,"uncertain");
        let running=media_response_job(&queued,&serde_json::json!({"status":"running"}),None);
        assert_eq!(media_response_job(&running,&serde_json::json!({"status":"queued"}),None).state,"running");
    }

    #[test]
    fn metadata_bridge_only_supports_typed_local_job_actions(){
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();let d=draft("video.generate");store.create(&d).unwrap();
        let sub=submitting(&d,"http://127.0.0.1:1234");store.compare_and_set(&d,&sub).unwrap();
        let queued=media_response_job(&sub,&serde_json::json!({"id":"r1","status":"queued"}),Some(&caps()));
        store.compare_and_set(&sub,&queued).unwrap();
        let id=serde_json::json!(d.id);let args=vec![id.clone()];
        assert_eq!(dispatch_media_metadata(&dir.0,"mediaJobList",&[]).unwrap().as_array().unwrap().len(),1);
        assert_eq!(dispatch_media_metadata(&dir.0,"mediaJobGet",&args).unwrap()["state"],"queued");
        assert_eq!(dispatch_media_metadata(&dir.0,"mediaJobPause",&args).unwrap()["state"],"polling_stopped");
        assert_eq!(dispatch_media_metadata(&dir.0,"mediaJobResume",&args).unwrap()["state"],"queued");
        for (method,bad_args) in [("mediaJobGet",vec![serde_json::json!("../bad")]),("mediaJobList",vec![id.clone()]),("mediaJobSubmit",args.clone()),("mediaJobResume",vec![id.clone(),serde_json::json!(true)])]{
            assert!(dispatch_media_metadata(&dir.0,method,&bad_args).is_err());
        }
    }

    fn bridge_submit_payload(id:&str)->serde_json::Value{
        serde_json::json!({"id":id,"model":"fixture","prompt":"local fixture","aspectRatio":"16:9","references":[],"asyncImages":false,"videoContent":false,"idempotencyKey":true})
    }
    #[test]
    fn desktop_adapter_rejects_external_provider_and_untrusted_fields(){
        for base in ["https://provider.example/v1","http://localhost:8000/v1","http://192.168.1.10/v1","http://127.0.0.1:8000/v1?key=secret","http://user:pass@127.0.0.1:8000/v1"]{
            assert!(NativeMediaTransport::new_local_provider("fixture-provider",base,"none","").is_err());
        }
        assert!(NativeMediaTransport::new_local_provider("fixture-provider","http://127.0.0.1:8000/v1","bearer","").is_err());
        assert!(NativeMediaTransport::new_local_provider("fixture-provider","http://127.0.0.1:8000/v1","other","").is_err());
        assert!(bridge_arg::<MediaBridgeDraft>(&[serde_json::json!({"providerId":"fixture-provider","operation":"image.generate","baseUrl":"http://127.0.0.1:1"})]).is_err());
        let mut bad=bridge_submit_payload("fixture-job");bad["apiKey"]=serde_json::json!("not a key");
        assert!(bridge_arg::<MediaBridgeSubmit>(&[bad]).is_err());
        assert!(bridge_id(&[serde_json::json!("../bad")]).is_err());
    }
    #[test]
    fn desktop_adapter_preflight_is_non_network_and_checks_binding(){
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let local=NativeMediaTransport::new_local_provider("fixture-provider","http://127.0.0.1:1/v1","none","").unwrap();
        let d=local.bridge_create_draft(&store,&MediaBridgeDraft{provider_id:"fixture-provider".into(),operation:"image.generate".into()}).unwrap();
        let wrong=NativeMediaTransport::new_local_provider("fixture-provider","http://127.0.0.1:2/v1","none","").unwrap();
        assert!(wrong.bridge_prepare_submit(&store,bridge_arg(&[bridge_submit_payload(&d.id)]).unwrap()).is_err());
        let mut payload=bridge_submit_payload(&d.id);payload["references"]=serde_json::json!([{"mime":"image/png","base64":"%%%"}]);
        assert!(local.bridge_prepare_submit(&store,bridge_arg(&[payload]).unwrap()).is_err());
        let mut payload=bridge_submit_payload(&d.id);payload["videoContent"]=serde_json::json!(true);
        assert!(local.bridge_prepare_submit(&store,bridge_arg(&[payload]).unwrap()).is_err());
        let (_,_,summary)=local.bridge_prepare_submit(&store,bridge_arg(&[bridge_submit_payload(&d.id)]).unwrap()).unwrap();
        assert!(summary.contains("http://127.0.0.1:1")&&summary.contains("one generation submission"));
        // Cancellation simply does not call submit_job; preflight has not written or sent anything.
        assert_eq!(store.load(&d.id).unwrap(),d);
    }
    #[tokio::test]
    async fn desktop_adapter_fixture_submit_uses_configured_auth_and_one_post(){
        let body=br#"{"data":[{"url":"/v1/media/fixture.png"}]}"#.to_vec();
        let (base,server)=fixture("200 OK",&format!("Content-Type: application/json\r\nContent-Length: {}\r\n",body.len()),body);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let local=NativeMediaTransport::new_local_provider("fixture-provider",&base,"bearer","fixture-not-a-real-key").unwrap();
        let d=local.bridge_create_draft(&store,&MediaBridgeDraft{provider_id:"fixture-provider".into(),operation:"image.generate".into()}).unwrap();
        let (input,caps,_)=local.bridge_prepare_submit(&store,bridge_arg(&[bridge_submit_payload(&d.id)]).unwrap()).unwrap();
        // This is an isolated native adapter fixture, not a real OS confirmation.
        let result=local.submit_job(&store,&d.id,&caps,&input).await.unwrap();
        assert_eq!(result.job.state,"succeeded");
        assert!(local.bridge_prepare_submit(&store,bridge_arg(&[bridge_submit_payload(&d.id)]).unwrap()).is_err());
        let wire=server.join().unwrap().to_ascii_lowercase();
        assert!(wire.starts_with("post /v1/images/generations "));
        assert!(wire.contains("authorization: bearer fixture-not-a-real-key"));
        assert!(!wire.contains("\r\ncookie:"));
    }

    fn completed_image(base:&str)->MediaJobRecord{
        let mut job=draft("image.generate");
        job.state="succeeded".into();job.provider_origin=Some(origin(base).unwrap());job.result_path=Some("/v1/media/fixture.png".into());job
    }
    fn png_fixture()->Vec<u8>{use base64::{Engine as _,engine::general_purpose::STANDARD};STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6bsPAAJrAZJVXzQ1AAAAAElFTkSuQmCC").unwrap()}
    fn fixture_result(status:u16,mime:&str,bytes:Vec<u8>)->MediaResponse{
        MediaResponse{status,content_type:Some(mime.into()),retry_after:None,body:bytes}
    }
    #[test]
    fn result_file_rejects_partial_http_wrong_mime_and_invalid_signature(){
        let job=completed_image("http://127.0.0.1:1");
        assert!(MediaResultFile::from_response(&job,fixture_result(206,"image/png",png_fixture())).is_err());
        assert!(MediaResultFile::from_response(&job,fixture_result(302,"image/png",png_fixture())).is_err());
        assert!(MediaResultFile::from_response(&job,fixture_result(200,"text/html",png_fixture())).is_err());
        assert!(MediaResultFile::from_response(&job,fixture_result(200,"image/png",b"<html>".to_vec())).is_err());
        assert!(MediaResultFile::from_response(&job,fixture_result(200,"video/mp4",b"0000ftyp".to_vec())).is_err());
        let mut oversized=png_fixture();oversized.resize(IMAGE_LIMIT+1,0);
        assert!(MediaResultFile::from_response(&job,fixture_result(200,"image/png",oversized)).is_err());
        let file=MediaResultFile::from_response(&job,fixture_result(200,"image/png",png_fixture())).unwrap();
        assert_eq!(file.extension(),"png");
        assert_eq!(file.outcome("saved").byte_count,png_fixture().len());
    }
    #[test]
    fn result_save_publishes_new_file_without_overwriting_or_wrong_extension(){
        let dir=Temp::new();
        let job=completed_image("http://127.0.0.1:1");
        let file=MediaResultFile::from_response(&job,fixture_result(200,"image/png",png_fixture())).unwrap();
        let target=dir.0.join("result.png");
        file.save_new(&target).unwrap();
        assert_eq!(fs::read(&target).unwrap(),png_fixture());
        let existing=dir.0.join("existing.png");fs::write(&existing,b"keep").unwrap();
        assert!(file.save_new(&existing).is_err());
        assert_eq!(fs::read(&existing).unwrap(),b"keep");
        assert!(file.save_new(&dir.0.join("wrong.exe")).is_err());
        assert!(!dir.0.join("wrong.exe").exists());
        #[cfg(unix)] {
            let alias=dir.0.join("alias.png");
            std::os::unix::fs::symlink(&existing,&alias).unwrap();
            assert!(file.save_new(&alias).is_err());
            assert_eq!(fs::read(&existing).unwrap(),b"keep");
        }
        assert!(!fs::read_dir(&dir.0).unwrap().any(|e|e.unwrap().file_name().to_string_lossy().ends_with(".part")));
    }
    #[test]
    fn preview_cache_is_bounded_and_clear_preserves_unrelated_files(){
        let dir=Temp::new();
        let cache=MediaPreviewCache::new(&dir.0).unwrap();
        let job=completed_image("http://127.0.0.1:1");
        let file=MediaResultFile::from_response(&job,fixture_result(200,"image/png",png_fixture())).unwrap();
        let unrelated=dir.0.join("notes.txt");fs::write(&unrelated,b"keep").unwrap();
        for _ in 0..PREVIEW_MAX_FILES{
            let target=cache.store(&file).unwrap();
            assert_eq!(fs::read(target).unwrap(),png_fixture());
        }
        assert!(cache.store(&file).is_err());
        let result=cache.clear().unwrap();
        assert_eq!(result.removed,PREVIEW_MAX_FILES);assert_eq!(result.remaining,0);
        assert_eq!(fs::read(&unrelated).unwrap(),b"keep");
        #[cfg(unix)] {
            let alias=dir.0.join("preview-00000000000000000000000000000000.png");
            std::os::unix::fs::symlink(&unrelated,&alias).unwrap();
            assert!(cache.clear().is_err());assert_eq!(fs::read(&unrelated).unwrap(),b"keep");
        }
    }
    #[tokio::test]
    async fn rejects_partial_and_truncated_result_before_accepting_usage(){
        let png=png_fixture();
        let cases=[
            ("206 Partial Content",format!("Content-Type: image/png\r\nContent-Length: {}\r\nContent-Range: bytes 0-{}/{}\r\n",png.len(),png.len()-1,png.len()+100)),
            ("200 OK",format!("Content-Type: image/png\r\nContent-Length: {}\r\nContent-Range: bytes 0-{}/{}\r\n",png.len(),png.len()-1,png.len()+100)),
            ("200 OK",format!("Content-Type: image/png\r\nContent-Length: {}\r\n",png.len()+100)),
            ("200 OK",format!("Content-Type: image/png\r\nContent-Length: {}\r\n",IMAGE_LIMIT+1)),
        ];
        for (status,headers) in cases{
            let (base,server)=fixture(status,&headers,png.clone());
            let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
            let d=draft("image.generate");store.create(&d).unwrap();
            let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
            let done=completed_image(&base);store.compare_and_set(&sub,&done).unwrap();
            let usage=Arc::new(MediaUsageTracker::new(&dir.0.join("usage")));
            let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap().with_usage(usage.clone());
            assert!(native.download_result_file(&store,&d.id).await.is_err());
            let request=server.join().unwrap().to_ascii_lowercase();
            assert!(request.starts_with("get /v1/media/fixture.png "));
            assert!(request.contains("accept-encoding: identity"));
            let snapshot=usage.snapshot();
            assert_eq!(snapshot.rows.len(),1);
            let counts=&snapshot.rows[0].download;
            assert_eq!((counts.attempts,counts.validated_2xx,counts.unconfirmed,counts.received_bytes),(1,0,1,0));
            assert_eq!(store.load(&d.id).unwrap(),done);
            assert_eq!(fs::read_dir(dir.0.join(DOWNLOAD_STAGING_DIR)).unwrap().count(),0);
        }
    }
    #[tokio::test]
    async fn large_result_is_disk_backed_reusable_and_cleaned_on_drop(){
        // Transport-only synthetic MP4 prefix and filler, not a playable video.
        let mut bytes=b"0000ftypisom".to_vec();bytes.resize(4*MIB,0xa5);
        let mut wire=Vec::new();
        for chunk in bytes.chunks(32768){
            wire.extend_from_slice(format!("{:x}\r\n",chunk.len()).as_bytes());wire.extend_from_slice(chunk);wire.extend_from_slice(b"\r\n");
        }
        wire.extend_from_slice(b"0\r\n\r\n");
        let (base,server)=fixture("200 OK","Content-Type: video/mp4\r\nTransfer-Encoding: chunked\r\n",wire);
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let d=draft("video.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let mut done=sub.clone();done.state="succeeded".into();done.result_path=Some("/v1/media/fixture.mp4".into());
        store.compare_and_set(&sub,&done).unwrap();
        let usage=Arc::new(MediaUsageTracker::new(&dir.0.join("usage")));
        let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap().with_usage(usage.clone());
        let file=native.download_result_file(&store,&d.id).await.unwrap();
        assert!(matches!(&file.backing,MediaResultBacking::Disk(_)));
        assert_eq!(file.outcome("saved").byte_count,bytes.len());
        for name in ["first.mp4","second.mp4"]{
            let target=dir.0.join(name);file.save_new(&target).unwrap();assert_eq!(fs::read(target).unwrap(),bytes);
        }
        #[cfg(unix)] assert_eq!(fs::read_dir(dir.0.join(DOWNLOAD_STAGING_DIR)).unwrap().count(),0);
        drop(file);
        assert_eq!(fs::read_dir(dir.0.join(DOWNLOAD_STAGING_DIR)).unwrap().count(),0);
        assert!(server.join().unwrap().starts_with("GET /v1/media/fixture.mp4 "));
        let snapshot=usage.snapshot();
        let counts=&snapshot.rows[0].download;
        assert_eq!((counts.attempts,counts.validated_2xx,counts.received_bytes),(1,1,bytes.len() as u64));
    }
    #[tokio::test]
    async fn cancellation_drops_in_flight_disk_staging_without_a_partial_result(){
        let listener=TcpListener::bind(("127.0.0.1",0)).unwrap();
        let base=format!("http://{}",listener.local_addr().unwrap());
        let (sent_tx,sent_rx)=tokio::sync::oneshot::channel();
        let (release_tx,release_rx)=std::sync::mpsc::channel();
        let server=thread::spawn(move||{
            let (mut conn,_)=listener.accept().unwrap();
            let request=read_request(&mut conn);
            conn.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n0000ftypisom").unwrap();
            conn.write_all(&vec![0xa5;64*1024]).unwrap();
            sent_tx.send(()).unwrap();
            // Wait for the client abort; never complete this response.
            let _=release_rx.recv_timeout(Duration::from_secs(10));
            assert!(request.starts_with("GET /v1/media/fixture.mp4 "));
        });
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let d=draft("video.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let mut done=sub.clone();done.state="succeeded".into();done.result_path=Some("/v1/media/fixture.mp4".into());
        store.compare_and_set(&sub,&done).unwrap();
        let native=NativeMediaTransport::new(&d.provider_id,&base,None).unwrap();
        let task=tokio::spawn(async move{native.download_result_file(&store,&d.id).await});
        tokio::time::timeout(Duration::from_secs(5),sent_rx).await.unwrap().unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        task.abort();assert!(task.await.err().is_some_and(|e|e.is_cancelled()));
        let _=release_tx.send(());server.join().unwrap();
        assert_eq!(fs::read_dir(dir.0.join(DOWNLOAD_STAGING_DIR)).unwrap().count(),0);
        assert_eq!(MediaJobStore::new(&dir.0).unwrap().load(&done.id).unwrap(),done);
    }
    #[tokio::test]
    async fn result_download_uses_only_bound_completed_job_get(){
        let bytes=png_fixture();
        let (base,server)=fixture("200 OK",&format!("Content-Type: image/png\r\nContent-Length: {}\r\n",bytes.len()),bytes.clone());
        let dir=Temp::new();let store=MediaJobStore::new(&dir.0).unwrap();
        let d=draft("image.generate");store.create(&d).unwrap();
        let sub=submitting(&d,&base);store.compare_and_set(&d,&sub).unwrap();
        let done=completed_image(&base);store.compare_and_set(&sub,&done).unwrap();
        let wrong=NativeMediaTransport::new_local_provider("fixture-provider","http://127.0.0.1:1","none","").unwrap();
        assert!(wrong.download_result_file(&store,&d.id).await.is_err());
        let native=NativeMediaTransport::new_local_provider("fixture-provider",&base,"bearer","fixture-not-a-real-key").unwrap();
        let file=native.download_result_file(&store,&d.id).await.unwrap();
        let target=dir.0.join("result.png");file.save_new(&target).unwrap();assert_eq!(fs::read(target).unwrap(),bytes);
        let request=server.join().unwrap().to_ascii_lowercase();
        assert!(request.starts_with("get /v1/media/fixture.png "));
        assert!(request.contains("authorization: bearer fixture-not-a-real-key"));
        assert!(bridge_id(&[serde_json::json!({"id":d.id,"path":"/tmp/result.png"})]).is_err());
        assert!(dispatch_media_metadata(&dir.0,"mediaJobSave",&[serde_json::json!(done.id)]).is_err());
    }

}
