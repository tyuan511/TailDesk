use crate::models::{DisplayInfo, MachineRecord, QualityConfig};
use crate::rtc_engine::{EngineCallbacks, TailDeskEngine};
use crate::signaling::{get_health, get_health_for_client};
use crate::store::{
    default_store_path, discover_tailscale_peers, load_machines, local_hostname,
    local_ipv4_addresses, save_machines,
};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

#[derive(Clone, Copy)]
struct SendCtx(usize);
impl SendCtx {
    #[inline]
    fn ptr(self) -> *mut c_void {
        self.0 as *mut c_void
    }
}

#[repr(C)]
pub struct TDCallbacks {
    pub ctx: *mut c_void,
    pub on_state: Option<extern "C" fn(*mut c_void, *const c_char, *const c_char)>,
    pub on_video_frame: Option<extern "C" fn(*mut c_void, *const u8, usize, bool, u64)>,
    pub on_keyframe_req: Option<extern "C" fn(*mut c_void)>,
    pub on_bitrate_update: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_control_json: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_input_json: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_file_event_json: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_stats_json: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_audio_frame: Option<extern "C" fn(*mut c_void, *const u8, usize)>,
}

pub struct TDEngineHandle {
    engine: TailDeskEngine,
}

fn cstr_to_str<'a>(ptr: *const c_char) -> &'a str {
    if ptr.is_null() {
        return "";
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().unwrap_or("")
}

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{}").unwrap())
        .into_raw()
}

#[unsafe(no_mangle)]
pub extern "C" fn td_engine_create(cbs: TDCallbacks) -> *mut TDEngineHandle {
    let ctx = SendCtx(cbs.ctx as usize);
    let mut ec = EngineCallbacks::default();

    if let Some(f) = cbs.on_state {
        ec.on_state = Some(Arc::new(move |state, msg| {
            let cs = CString::new(state).unwrap_or_default();
            let cm = CString::new(msg).unwrap_or_default();
            f(ctx.ptr(), cs.as_ptr(), cm.as_ptr());
        }));
    }
    if let Some(f) = cbs.on_video_frame {
        ec.on_video_frame = Some(Arc::new(move |data, is_kf, pts_us| {
            f(ctx.ptr(), data.as_ptr(), data.len(), is_kf, pts_us);
        }));
    }
    if let Some(f) = cbs.on_keyframe_req {
        ec.on_keyframe_req = Some(Arc::new(move || {
            f(ctx.ptr());
        }));
    }
    if let Some(f) = cbs.on_bitrate_update {
        ec.on_bitrate_update = Some(Arc::new(move |u| {
            if let Ok(json) = serde_json::to_string(u) {
                let cj = CString::new(json).unwrap_or_default();
                f(ctx.ptr(), cj.as_ptr());
            }
        }));
    }
    if let Some(f) = cbs.on_control_json {
        ec.on_control_json = Some(Arc::new(move |json| {
            let cj = CString::new(json).unwrap_or_default();
            f(ctx.ptr(), cj.as_ptr());
        }));
    }
    if let Some(f) = cbs.on_input_json {
        ec.on_input_json = Some(Arc::new(move |json| {
            let cj = CString::new(json).unwrap_or_default();
            f(ctx.ptr(), cj.as_ptr());
        }));
    }
    if let Some(f) = cbs.on_file_event_json {
        ec.on_file_event = Some(Arc::new(move |evt| {
            if let Ok(json) = serde_json::to_string(evt) {
                let cj = CString::new(json).unwrap_or_default();
                f(ctx.ptr(), cj.as_ptr());
            }
        }));
    }
    if let Some(f) = cbs.on_stats_json {
        ec.on_stats = Some(Arc::new(move |stats| {
            if let Ok(json) = serde_json::to_string(stats) {
                let cj = CString::new(json).unwrap_or_default();
                f(ctx.ptr(), cj.as_ptr());
            }
        }));
    }
    if let Some(f) = cbs.on_audio_frame {
        ec.on_audio_frame = Some(Arc::new(move |data| {
            f(ctx.ptr(), data.as_ptr(), data.len());
        }));
    }

    Box::into_raw(Box::new(TDEngineHandle {
        engine: TailDeskEngine::new(ec),
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn td_engine_destroy(handle: *mut TDEngineHandle) {
    if !handle.is_null() {
        unsafe {
            drop(Box::from_raw(handle));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_host_start(
    handle: *mut TDEngineHandle,
    bind_addr: *const c_char,
    port: u16,
    pin: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return to_c_string(r#"{"ok":false,"error":"null handle"}"#.into());
    }
    let h = unsafe { &*handle };
    let bind = {
        let s = cstr_to_str(bind_addr);
        if s.is_empty() { "0.0.0.0" } else { s }
    };
    let p = cstr_to_str(pin);
    match h.engine.start_host(bind, port, p) {
        Ok(actual_port) => to_c_string(format!(r#"{{"ok":true,"port":{actual_port}}}"#)),
        Err(e) => to_c_string(
            serde_json::json!({ "ok": false, "error": e }).to_string(),
        ),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_host_stop(handle: *mut TDEngineHandle) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.stop_host();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_client_connect(
    handle: *mut TDEngineHandle,
    host: *const c_char,
    port: u16,
    pin: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return to_c_string(r#"{"ok":false,"error":"null handle"}"#.into());
    }
    let h = unsafe { &*handle };
    match h.engine.connect_client(cstr_to_str(host), port, cstr_to_str(pin)) {
        Ok(()) => to_c_string(r#"{"ok":true}"#.into()),
        Err(e) => to_c_string(serde_json::json!({ "ok": false, "error": e }).to_string()),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_client_disconnect(handle: *mut TDEngineHandle) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.disconnect();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_send_hevc_frame(
    handle: *mut TDEngineHandle,
    data: *const u8,
    len: usize,
    pts_us: u64,
    is_keyframe: bool,
) {
    if handle.is_null() || data.is_null() || len == 0 {
        return;
    }
    let h = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    h.engine.send_hevc_frame(slice, pts_us, is_keyframe);
}

#[unsafe(no_mangle)]
pub extern "C" fn td_send_audio(handle: *mut TDEngineHandle, data: *const u8, len: usize) {
    if handle.is_null() || data.is_null() || len == 0 {
        return;
    }
    let h = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    h.engine.send_audio(slice);
}

#[unsafe(no_mangle)]
pub extern "C" fn td_request_keyframe(handle: *mut TDEngineHandle) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.request_keyframe();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_set_displays_json(handle: *mut TDEngineHandle, json: *const c_char) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    if let Ok(list) = serde_json::from_str::<Vec<DisplayInfo>>(cstr_to_str(json)) {
        h.engine.set_displays(list);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_set_quality_json(handle: *mut TDEngineHandle, json: *const c_char) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    if let Ok(cfg) = serde_json::from_str::<QualityConfig>(cstr_to_str(json)) {
        h.engine.set_quality(cfg);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_set_device_id(handle: *mut TDEngineHandle, device_id: *const c_char) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    h.engine.set_device_id(cstr_to_str(device_id).to_string());
}

#[unsafe(no_mangle)]
pub extern "C" fn td_set_trusted_ids_json(handle: *mut TDEngineHandle, json: *const c_char) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    if let Ok(list) = serde_json::from_str::<Vec<String>>(cstr_to_str(json)) {
        h.engine.set_trusted_ids(list);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_send_control_json(handle: *mut TDEngineHandle, json: *const c_char) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.send_control_json(cstr_to_str(json));
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_send_input_json(handle: *mut TDEngineHandle, json: *const c_char) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.send_input_json(cstr_to_str(json));
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_send_file(handle: *mut TDEngineHandle, path: *const c_char) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        let s = cstr_to_str(path);
        if !s.is_empty() {
            h.engine.send_file(PathBuf::from(s));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_cancel_file(handle: *mut TDEngineHandle, transfer_id: u64) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        h.engine.cancel_file(transfer_id);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_set_download_dir(handle: *mut TDEngineHandle, path: *const c_char) {
    if !handle.is_null() {
        let h = unsafe { &*handle };
        let s = cstr_to_str(path);
        if !s.is_empty() {
            h.engine.set_download_dir(PathBuf::from(s));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_list_tailscale_peers_json() -> *mut c_char {
    let peers = discover_tailscale_peers();
    to_c_string(serde_json::to_string(&peers).unwrap_or_else(|_| "[]".into()))
}

#[unsafe(no_mangle)]
pub extern "C" fn td_local_info_json() -> *mut c_char {
    let val = serde_json::json!({
        "hostname": local_hostname(),
        "ips": local_ipv4_addresses(),
        "version": env!("CARGO_PKG_VERSION"),
        "arch": std::env::consts::ARCH,
    });
    to_c_string(val.to_string())
}

#[unsafe(no_mangle)]
pub extern "C" fn td_load_machines_json() -> *mut c_char {
    let list = load_machines(&default_store_path());
    to_c_string(serde_json::to_string(&list).unwrap_or_else(|_| "[]".into()))
}

#[unsafe(no_mangle)]
pub extern "C" fn td_save_machines_json(json: *const c_char) -> bool {
    let Ok(list) = serde_json::from_str::<Vec<MachineRecord>>(cstr_to_str(json)) else {
        return false;
    };
    save_machines(&default_store_path(), &list).is_ok()
}

#[unsafe(no_mangle)]
pub extern "C" fn td_probe_host_json(host: *const c_char, port: u16) -> *mut c_char {
    td_probe_host_for_client_json(host, port, std::ptr::null())
}

#[unsafe(no_mangle)]
pub extern "C" fn td_probe_host_for_client_json(
    host: *const c_char,
    port: u16,
    client_id: *const c_char,
) -> *mut c_char {
    let t0 = Instant::now();
    let cid = cstr_to_str(client_id);
    let res = if cid.is_empty() {
        get_health(cstr_to_str(host), port)
    } else {
        get_health_for_client(cstr_to_str(host), port, cid)
    };
    match res {
        Ok(h) => {
            let rtt_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
            to_c_string(
                serde_json::json!({
                    "ok": true,
                    "rtt_ms": rtt_ms,
                    "health": h
                })
                .to_string(),
            )
        }
        Err(e) => to_c_string(serde_json::json!({ "ok": false, "error": e }).to_string()),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn td_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}
