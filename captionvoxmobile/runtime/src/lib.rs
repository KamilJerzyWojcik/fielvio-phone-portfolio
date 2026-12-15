//! In-process experimental mobile port of pinned Codex Live protocol leaves.
//! No CLI, process spawning, tool execution, account files or API-key fallback.
mod auth;
mod live;
mod lifecycle;
mod wire;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CStr, CString, c_char, c_void},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::runtime::{Builder, Runtime};

#[derive(Debug, Clone, Copy)]
pub(crate) struct Fault(pub &'static str);
impl Fault {
    fn value(self) -> Value {
        json!({"code":self.0,"message":self.0})
    }
}
struct Queue {
    values: VecDeque<String>,
    bytes: usize,
}
pub(crate) struct State {
    queue: Mutex<Queue>,
    tasks: Mutex<HashMap<String, tokio::task::AbortHandle>>,
    pub sessions: Mutex<lifecycle::Registry>,
    pub overflow: AtomicBool,
}
impl State {
    fn new() -> Self {
        Self {
            queue: Mutex::new(Queue {
                values: VecDeque::new(),
                bytes: 0,
            }),
            tasks: Mutex::new(HashMap::new()),
            sessions: Mutex::new(lifecycle::Registry::default()),
            overflow: AtomicBool::new(false),
        }
    }
    pub fn push(&self, value: Value) {
        let Ok(mut queue) = self.queue.lock() else {
            return;
        };
        self.enqueue(&mut queue, &value);
    }
    /// Reconcile delivery loss and the terminal payload under the same queue lock.
    /// A rejected local enqueue has no effect to repeat outside this queue.
    pub fn push_terminal(&self, make_event: impl Fn(bool) -> Value) -> Value {
        let Ok(mut queue) = self.queue.lock() else { return make_event(true); };
        let mut event = make_event(self.overflow.load(Ordering::SeqCst));
        if !self.enqueue(&mut queue, &event) {
            event = make_event(true);
            self.enqueue(&mut queue, &event);
        }
        event
    }
    fn enqueue(&self, queue: &mut Queue, value: &Value) -> bool {
        let serialized = value.to_string();
        if queue.values.len() >= 2048 || queue.bytes + serialized.len() > 8 * 1024 * 1024 {
            self.overflow.store(true, Ordering::SeqCst);
            queue.values.clear();
            queue.bytes = 0;
            let error=json!({"event":"runtime_error","error":{"code":"QUEUE_OVERFLOW","message":"QUEUE_OVERFLOW"}}).to_string();
            queue.bytes = error.len();
            queue.values.push_back(error);
            return false;
        }
        queue.bytes += serialized.len();
        queue.values.push_back(serialized);
        true
    }
}
struct Handle {
    runtime: Option<Runtime>,
    state: Arc<State>,
    client: reqwest::Client,
}
#[derive(Deserialize)]
struct Request {
    id: String,
    op: String,
    #[serde(default)]
    params: Value,
}
fn request(input: &str) -> Result<Request, Fault> {
    if input.len() > wire::MAX_BYTES {
        return Err(Fault("REQUEST_TOO_LARGE"));
    }
    let value: Request = serde_json::from_str(input).map_err(|_| Fault("INVALID_REQUEST"))?;
    if value.id.is_empty() || value.id.len() > 128 {
        return Err(Fault("INVALID_REQUEST_ID"));
    }
    Ok(value)
}
async fn dispatch(
    state: Arc<State>,
    client: reqwest::Client,
    req: &Request,
) -> Result<Value, Fault> {
    match req.op.as_str() {
        "capabilities" | "voices" => Ok(
            json!({"abi_version":1,"experimental":true,"upstream_sha":"d27764b82f7118f674371e6d6e76271d9d606edb","patch_version":"0.160.1-stella.1","protocol":"v3","voice_source":"pinned_static_catalog_not_service_access","voices":wire::VOICES,"default_voice":"sol","default_model":"gpt-live-1-codex","modes":["captions","translated_captions","lector"],"tool_execution":false,"requires_network":true}),
        ),
        "device_code_request" => auth::request_device(&client).await,
        "device_code_complete" => auth::complete_device(&client, &req.params).await,
        "auth_refresh" => auth::refresh(&client, &req.params).await,
        "live_start" => live::start(state, client, req.params.clone()).await,
        "live_send" => live::context(&state, &req.params).await,
        "live_stop" => live::stop(&state, &req.params).await,
        _ => Err(Fault("OP_UNSUPPORTED")),
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn cvx_runtime_abi_version() -> u32 {
    1
}
#[unsafe(no_mangle)]
pub extern "C" fn cvx_runtime_create() -> *mut c_void {
    std::panic::catch_unwind(|| {
        let runtime = Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .ok()?;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(std::time::Duration::from_secs(15))
            .timeout(std::time::Duration::from_secs(35))
            .user_agent("CaptionVoxMobile/0.1.0 codex/0.160.1-stella.1")
            .build()
            .ok()?;
        Some(Box::into_raw(Box::new(Handle {
            runtime: Some(runtime),
            state: Arc::new(State::new()),
            client,
        })) as *mut c_void)
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}
/// # Safety
/// `handle` must remain live throughout this call; `json` must be NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cvx_runtime_submit(handle: *mut c_void, json: *const c_char) -> i32 {
    if handle.is_null() || json.is_null() {
        return -1;
    }
    std::panic::catch_unwind(|| -> Result<i32,()> {
        let handle=unsafe{&*(handle as *const Handle)};
        let text=unsafe{CStr::from_ptr(json)}.to_str().map_err(|_|())?;
        let req=request(text).map_err(|error|{handle.state.push(json!({"event":"runtime_error","error":error.value()}));})?;
        if req.op=="cancel" {
            let target=req.params.get("id").and_then(Value::as_str).unwrap_or("");
            let cancelled=handle.state.tasks.lock().map_err(|_|())?.remove(target).map(|task|task.abort()).is_some();
            if cancelled{handle.state.push(json!({"id":target,"ok":false,"error":{"code":"CANCELLED","message":"CANCELLED"}}));}
            handle.state.push(json!({"id":req.id,"ok":true,"result":{"cancelled":cancelled}}));return Ok(0);
        }
        let mut tasks=handle.state.tasks.lock().map_err(|_|())?;
        if tasks.len()>=32||tasks.contains_key(&req.id){return Ok(-2);}
        let state=handle.state.clone();let client=handle.client.clone();let id=req.id.clone();
        let task=handle.runtime.as_ref().ok_or(())?.spawn(async move{
            let result=dispatch(state.clone(),client,&req).await;
            state.push(match result {Ok(result)=>json!({"id":req.id,"ok":true,"result":result}),Err(error)=>json!({"id":req.id,"ok":false,"error":error.value()})});
            if let Ok(mut tasks)=state.tasks.lock(){tasks.remove(&req.id);}
        });
        tasks.insert(id,task.abort_handle());Ok(0)
    }).ok().and_then(Result::ok).unwrap_or(-1)
}
/// # Safety
/// `handle` must remain live; free a non-null result using string_free exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cvx_runtime_poll(handle: *mut c_void) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let handle = unsafe { &*(handle as *const Handle) };
        let mut queue = handle.state.queue.lock().ok()?;
        let value = queue.values.pop_front()?;
        queue.bytes = queue.bytes.saturating_sub(value.len());
        CString::new(value).ok().map(CString::into_raw)
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}
/// # Safety
/// Value must be a pointer returned by poll and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cvx_runtime_string_free(value: *mut c_char) {
    if !value.is_null() {
        let _ = unsafe { CString::from_raw(value) };
    }
}
/// # Safety
/// The handle must have been created here, not destroyed, and have no concurrent users.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cvx_runtime_destroy(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let mut handle = unsafe { Box::from_raw(handle as *mut Handle) };
    if let Ok(tasks) = handle.state.tasks.lock() {
        for task in tasks.values() {
            task.abort();
        }
    }
    if let Some(runtime) = handle.runtime.take() {
        runtime.shutdown_timeout(std::time::Duration::from_secs(1));
    }
}
#[cfg(test)]
#[path = "../tests/lifecycle/mod.rs"]
mod live_lifecycle_integration_tests;
#[cfg(test)]
mod ffi_integration_tests {
    use super::*;
    #[test]
    fn ffi_roundtrip_and_memory_ownership() {
        let handle = cvx_runtime_create();
        assert!(!handle.is_null());
        let request = CString::new(r#"{"id":"catalog","op":"voices"}"#).unwrap();
        assert_eq!(unsafe { cvx_runtime_submit(handle, request.as_ptr()) }, 0);
        let mut result = None;
        for _ in 0..100 {
            let raw = unsafe { cvx_runtime_poll(handle) };
            if !raw.is_null() {
                result = Some(
                    serde_json::from_str::<Value>(unsafe { CStr::from_ptr(raw) }.to_str().unwrap())
                        .unwrap(),
                );
                unsafe { cvx_runtime_string_free(raw) };
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        unsafe { cvx_runtime_destroy(handle) };
        let result = result.unwrap();
        assert_eq!(result["id"], "catalog");
        assert_eq!(result["result"]["tool_execution"], false);
        assert_eq!(
            result["result"]["voice_source"],
            "pinned_static_catalog_not_service_access"
        );
    }
}
