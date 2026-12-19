use crate::adaptive::AdaptiveBitrateController;
use crate::models::{
    AnswerResponse, BitrateUpdate, ControlMsg, DisplayInfo, FileEvent, OfferRequest, QualityConfig,
    SessionStats,
};
use crate::protocol::{decode_file_chunk, IncomingFiles, OutgoingFile};
use crate::signaling::{post_offer, SignalingServer};
use crate::store::{default_download_dir, local_hostname, local_ipv4_addresses};
use std::collections::VecDeque;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use str0m::bwe::{Bitrate, BweKind};
use str0m::change::{SdpOffer, SdpPendingOffer};
use str0m::channel::{ChannelConfig, ChannelId, Reliability};
use str0m::media::{Direction, Frequency, KeyframeRequestKind, MediaKind, MediaTime, Mid};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, Input, Output, Rtc};

const CH_CONTROL: &str = "control";
const CH_INPUT: &str = "input";
const CH_FILES: &str = "files";
const CH_AUDIO: &str = "audio";

/// Maximum file chunks buffered in SCTP send queue before applying backpressure.
const FILE_BUFFER_HIGH_WATER: usize = 384 * 1024;
const FILE_BUFFER_LOW_WATER: usize = 128 * 1024;

#[derive(Clone, Default)]
pub struct EngineCallbacks {
    pub on_state: Option<Arc<dyn Fn(&str, &str) + Send + Sync>>,
    pub on_video_frame: Option<Arc<dyn Fn(&[u8], bool, u64) + Send + Sync>>,
    pub on_keyframe_req: Option<Arc<dyn Fn() + Send + Sync>>,
    pub on_bitrate_update: Option<Arc<dyn Fn(&BitrateUpdate) + Send + Sync>>,
    pub on_control_json: Option<Arc<dyn Fn(&str) + Send + Sync>>,
    pub on_input_json: Option<Arc<dyn Fn(&str) + Send + Sync>>,
    pub on_file_event: Option<Arc<dyn Fn(&FileEvent) + Send + Sync>>,
    pub on_stats: Option<Arc<dyn Fn(&SessionStats) + Send + Sync>>,
    pub on_audio_frame: Option<Arc<dyn Fn(&[u8]) + Send + Sync>>,
}

struct EncodedFrame {
    data: Vec<u8>,
    pts_us: u64,
    is_keyframe: bool,
}

enum EngineCmd {
    SendControl(String),
    SendInput(String),
    SendFile(PathBuf),
    CancelFile(u64),
    SendAudio(Vec<u8>),
    SetQuality(QualityConfig),
    RequestKeyframe,
    SetDownloadDir(PathBuf),
    Stop,
}

struct WakePipe {
    read_fd: libc::c_int,
    write_fd: libc::c_int,
}

impl WakePipe {
    fn new() -> Result<Self, String> {
        let mut fds = [0 as libc::c_int; 2];
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
            return Err("create wake pipe failed".to_string());
        }
        for fd in fds {
            unsafe {
                let flags = libc::fcntl(fd, libc::F_GETFL);
                if flags >= 0 {
                    libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
                }
                libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
            }
        }
        Ok(Self {
            read_fd: fds[0],
            write_fd: fds[1],
        })
    }

    #[inline]
    fn wake(&self) {
        let b: [u8; 1] = [1];
        unsafe {
            libc::write(self.write_fd, b.as_ptr() as *const libc::c_void, 1);
        }
    }

    #[inline]
    fn drain(&self) {
        let mut buf = [0u8; 64];
        loop {
            let n = unsafe { libc::read(self.read_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
            if n <= 0 {
                break;
            }
        }
    }
}

impl Drop for WakePipe {
    fn drop(&mut self) {
        unsafe {
            libc::close(self.read_fd);
            libc::close(self.write_fd);
        }
    }
}

struct ActiveWorker {
    stop: Arc<AtomicBool>,
    cmd_tx: mpsc::Sender<EngineCmd>,
    video_tx: SyncSender<EncodedFrame>,
    wake: Arc<WakePipe>,
    handle: Option<JoinHandle<()>>,
}

impl ActiveWorker {
    fn shutdown(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        let _ = self.cmd_tx.send(EngineCmd::Stop);
        self.wake.wake();
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

pub struct TailDeskEngine {
    callbacks: Arc<EngineCallbacks>,
    displays: Arc<Mutex<Vec<DisplayInfo>>>,
    download_dir: Arc<Mutex<PathBuf>>,
    quality: Arc<Mutex<QualityConfig>>,
    signaling: Mutex<Option<SignalingServer>>,
    worker: Arc<Mutex<Option<ActiveWorker>>>,
    next_transfer_id: Arc<AtomicU64>,
    host_pin: Arc<Mutex<String>>,
    device_id: Arc<Mutex<String>>,
    trusted_ids: Arc<Mutex<Vec<String>>>,
}

impl TailDeskEngine {
    pub fn new(callbacks: EngineCallbacks) -> Self {
        Self {
            callbacks: Arc::new(callbacks),
            displays: Arc::new(Mutex::new(Vec::new())),
            download_dir: Arc::new(Mutex::new(default_download_dir())),
            quality: Arc::new(Mutex::new(QualityConfig::default())),
            signaling: Mutex::new(None),
            worker: Arc::new(Mutex::new(None)),
            next_transfer_id: Arc::new(AtomicU64::new(1)),
            host_pin: Arc::new(Mutex::new(String::new())),
            device_id: Arc::new(Mutex::new(String::new())),
            trusted_ids: Arc::new(Mutex::new(Vec::new())),
        }
    }

    pub fn set_device_id(&self, id: String) {
        if let Ok(mut d) = self.device_id.lock() {
            *d = id;
        }
    }

    pub fn set_trusted_ids(&self, ids: Vec<String>) {
        if let Ok(mut t) = self.trusted_ids.lock() {
            *t = ids;
        }
    }

    pub fn set_displays(&self, displays: Vec<DisplayInfo>) {
        if let Ok(mut d) = self.displays.lock() {
            *d = displays;
        }
    }

    pub fn set_download_dir(&self, dir: PathBuf) {
        if let Ok(mut d) = self.download_dir.lock() {
            *d = dir.clone();
        }
        if let Ok(guard) = self.worker.lock() {
            if let Some(w) = guard.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SetDownloadDir(dir));
            }
        }
    }

    pub fn set_quality(&self, cfg: QualityConfig) {
        if let Ok(mut q) = self.quality.lock() {
            *q = cfg.clone();
        }
        if let Ok(guard) = self.worker.lock() {
            if let Some(w) = guard.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SetQuality(cfg));
            }
        }
    }

    pub fn start_host(&self, bind_addr: &str, port: u16, pin: &str) -> Result<u16, String> {
        self.stop_host();
        if let Ok(mut p) = self.host_pin.lock() {
            *p = pin.to_string();
        }

        let callbacks = self.callbacks.clone();
        let displays = self.displays.clone();
        let download_dir = self.download_dir.clone();
        let quality = self.quality.clone();
        let worker_slot = self.worker.clone();
        let host_pin = self.host_pin.clone();
        let device_id = self.device_id.clone();
        let trusted_ids = self.trusted_ids.clone();
        let next_tid = self.next_transfer_id.clone();

        let pin_required = !pin.is_empty();
        let trusted_for_offer = trusted_ids.clone();
        let srv = SignalingServer::start(
            bind_addr,
            port,
            pin_required,
            device_id,
            trusted_ids,
            displays.clone(),
            Arc::new(move |req: OfferRequest, local_ip: Option<IpAddr>| {
                let is_trusted = !req.client_id.is_empty()
                    && trusted_for_offer
                        .lock()
                        .map(|list| list.iter().any(|id| id == &req.client_id))
                        .unwrap_or(false);
                let expected = host_pin.lock().map(|p| p.clone()).unwrap_or_default();
                if !is_trusted && !expected.is_empty() && req.pin != expected {
                    return AnswerResponse {
                        ok: false,
                        answer_sdp: String::new(),
                        error: Some("PIN 校验失败".to_string()),
                    };
                }

                // Tear down any previous active peer cleanly before accepting a new one.
                if let Ok(mut slot) = worker_slot.lock() {
                    if let Some(mut old) = slot.take() {
                        old.shutdown();
                    }
                }

                let q = quality.lock().map(|v| v.clone()).unwrap_or_default();
                let dl = download_dir
                    .lock()
                    .map(|v| v.clone())
                    .unwrap_or_else(|_| default_download_dir());
                let disp_snapshot = displays.lock().map(|v| v.clone()).unwrap_or_default();

                let host_bind_ip = local_ip.filter(|ip| ip.is_ipv4());
                match spawn_host_worker(
                    req.offer_sdp,
                    host_bind_ip,
                    callbacks.clone(),
                    q,
                    dl,
                    disp_snapshot,
                    next_tid.clone(),
                ) {
                    Ok((answer_sdp, w)) => {
                        if let Ok(mut slot) = worker_slot.lock() {
                            *slot = Some(w);
                        }
                        AnswerResponse {
                            ok: true,
                            answer_sdp,
                            error: None,
                        }
                    }
                    Err(e) => AnswerResponse {
                        ok: false,
                        answer_sdp: String::new(),
                        error: Some(e),
                    },
                }
            }),
        )?;
        let actual_port = srv.port;
        if let Ok(mut slot) = self.signaling.lock() {
            *slot = Some(srv);
        }
        emit_state(&self.callbacks, "listening", &format!("等待连接 (端口 {actual_port})"));
        Ok(actual_port)
    }

    pub fn stop_host(&self) {
        if let Ok(mut slot) = self.signaling.lock() {
            if let Some(mut s) = slot.take() {
                s.stop();
            }
        }
        self.disconnect();
        emit_state(&self.callbacks, "idle", "已停止被控服务");
    }

    pub fn connect_client(&self, host: &str, port: u16, pin: &str) -> Result<(), String> {
        self.disconnect();
        emit_state(&self.callbacks, "connecting", &format!("正在连接 {host}:{port}…"));

        let q = self.quality.lock().map(|v| v.clone()).unwrap_or_default();
        let dl = self
            .download_dir
            .lock()
            .map(|v| v.clone())
            .unwrap_or_else(|_| default_download_dir());

        let route_ip = discover_route_local_ip(host, port).filter(|ip| ip.is_ipv4());
        let (offer_sdp, setup) = create_client_offer(route_ip, q.clone())?;
        let client_id = self.device_id.lock().map(|s| s.clone()).unwrap_or_default();
        let req = OfferRequest {
            offer_sdp,
            pin: pin.to_string(),
            client_name: local_hostname(),
            client_id,
        };
        let ans = post_offer(host, port, &req)?;
        if !ans.ok {
            let msg = ans.error.unwrap_or_else(|| "被控端拒绝连接".to_string());
            emit_state(&self.callbacks, "error", &msg);
            return Err(msg);
        }

        let w = spawn_client_worker(
            setup,
            ans.answer_sdp,
            self.callbacks.clone(),
            q,
            dl,
            self.next_transfer_id.clone(),
        )?;
        if let Ok(mut slot) = self.worker.lock() {
            *slot = Some(w);
        }
        Ok(())
    }

    pub fn disconnect(&self) {
        if let Ok(mut slot) = self.worker.lock() {
            if let Some(mut w) = slot.take() {
                w.shutdown();
            }
        }
    }

    pub fn send_hevc_frame(&self, data: &[u8], pts_us: u64, is_keyframe: bool) {
        if data.is_empty() {
            return;
        }
        let mut dropped = false;
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let frame = EncodedFrame {
                    data: data.to_vec(),
                    pts_us,
                    is_keyframe,
                };
                match w.video_tx.try_send(frame) {
                    Ok(()) => w.wake.wake(),
                    Err(mpsc::TrySendError::Full(_)) => {
                        dropped = true;
                        w.wake.wake();
                    }
                    Err(mpsc::TrySendError::Disconnected(_)) => {}
                }
            }
        }
        // Dropping a P-frame breaks decoder reference chain; immediately trigger IDR recovery.
        if dropped {
            if let Some(cb) = &self.callbacks.on_keyframe_req {
                cb();
            }
        }
    }

    pub fn send_control_json(&self, json: &str) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SendControl(json.to_string()));
                w.wake.wake();
            }
        }
    }

    pub fn send_input_json(&self, json: &str) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SendInput(json.to_string()));
                w.wake.wake();
            }
        }
    }

    pub fn request_keyframe(&self) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::RequestKeyframe);
                w.wake.wake();
            }
        }
    }

    pub fn send_file(&self, path: PathBuf) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SendFile(path));
                w.wake.wake();
            }
        }
    }

    pub fn cancel_file(&self, transfer_id: u64) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::CancelFile(transfer_id));
                w.wake.wake();
            }
        }
    }

    pub fn send_audio(&self, data: &[u8]) {
        if let Ok(slot) = self.worker.lock() {
            if let Some(w) = slot.as_ref() {
                let _ = w.cmd_tx.send(EngineCmd::SendAudio(data.to_vec()));
                w.wake.wake();
            }
        }
    }
}

impl Drop for TailDeskEngine {
    fn drop(&mut self) {
        self.stop_host();
    }
}

struct ClientOfferSetup {
    rtc: Rtc,
    socket: UdpSocket,
    local_addr: SocketAddr,
    pending: SdpPendingOffer,
    video_mid: Mid,
    ch_ctrl: ChannelId,
    ch_input: ChannelId,
    ch_files: ChannelId,
    ch_audio: ChannelId,
}

fn build_rtc(quality: &QualityConfig) -> Rtc {
    let initial_mbps = (quality.max_bitrate_mbps * 0.5).clamp(quality.min_bitrate_mbps, 16.0);
    Rtc::builder()
        .set_ice_lite(false)
        .clear_codecs()
        .enable_h265(true)
        // Tailscale WireGuard MTU is 1280; keep RTP/DTLS datagrams <= 1200 to prevent fragmentation.
        .set_mtu(1140..=1200)
        .enable_bwe(Some(Bitrate::bps((initial_mbps * 1_000_000.0) as u64)))
        .set_bwe_smoothing(true)
        .set_reordering_size_video(30)
        .set_send_buffer_video(240)
        .set_sctp_max_message_size(64 * 1024)
        .set_sctp_max_buffered_amount(2 * 1024 * 1024)
        .set_stats_interval(Some(Duration::from_millis(500)))
        .build(Instant::now())
}

fn discover_route_local_ip(host: &str, port: u16) -> Option<IpAddr> {
    use std::net::ToSocketAddrs;
    let remote = format!("{host}:{port}").to_socket_addrs().ok()?.next()?;
    let probe = UdpSocket::bind(SocketAddr::from(([0, 0, 0, 0], 0))).ok()?;
    probe.connect(remote).ok()?;
    let local = probe.local_addr().ok()?.ip();
    if local.is_unspecified() {
        None
    } else {
        Some(local)
    }
}

fn bind_udp(bind_ip: Option<IpAddr>) -> Result<(UdpSocket, SocketAddr, Vec<Candidate>), String> {
    let bind_addr = match bind_ip {
        Some(ip) => SocketAddr::new(ip, 0),
        None => SocketAddr::from(([0, 0, 0, 0], 0)),
    };
    let socket = UdpSocket::bind(bind_addr).map_err(|e| format!("bind udp failed: {e}"))?;
    socket
        .set_nonblocking(true)
        .map_err(|e| format!("udp nonblocking failed: {e}"))?;

    // Tune socket buffers and request macOS WMM Interactive Video QoS (AC_VI) over Wi-Fi.
    unsafe {
        let fd = std::os::unix::io::AsRawFd::as_raw_fd(&socket);
        let sz: libc::c_int = 4 * 1024 * 1024;
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            &sz as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            &sz as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        #[cfg(target_os = "macos")]
        {
            const SO_NET_SERVICE_TYPE: libc::c_int = 0x1116;
            const NET_SERVICE_TYPE_VI: libc::c_int = 3; // Interactive Video (WMM AC_VI)
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                SO_NET_SERVICE_TYPE,
                &NET_SERVICE_TYPE_VI as *const _ as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
    }

    let local_addr = socket.local_addr().map_err(|e| e.to_string())?;
    let port = local_addr.port();

    let mut cands = Vec::new();
    match bind_ip {
        Some(ip) => {
            if let Ok(c) = Candidate::host(SocketAddr::new(ip, port), "udp") {
                cands.push(c);
            }
        }
        None => {
            for ip_str in local_ipv4_addresses() {
                if let Ok(ip) = ip_str.parse::<IpAddr>() {
                    if let Ok(c) = Candidate::host(SocketAddr::new(ip, port), "udp") {
                        cands.push(c);
                    }
                }
            }
            if let Ok(c) = Candidate::host(SocketAddr::from(([127, 0, 0, 1], port)), "udp") {
                cands.push(c);
            }
        }
    }
    Ok((socket, local_addr, cands))
}

fn create_client_offer(
    bind_ip: Option<IpAddr>,
    quality: QualityConfig,
) -> Result<(String, ClientOfferSetup), String> {
    let mut rtc = build_rtc(&quality);
    let (socket, local_addr, cands) = bind_udp(bind_ip)?;
    for c in cands {
        rtc.add_local_candidate(c);
    }

    let mut change = rtc.sdp_api();
    let video_mid = change.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    let ch_ctrl = change.add_channel_with_config(ChannelConfig {
        label: CH_CONTROL.into(),
        ordered: true,
        ..Default::default()
    });
    let ch_input = change.add_channel_with_config(ChannelConfig {
        label: CH_INPUT.into(),
        ordered: true,
        ..Default::default()
    });
    let ch_files = change.add_channel_with_config(ChannelConfig {
        label: CH_FILES.into(),
        ordered: true,
        ..Default::default()
    });
    let ch_audio = change.add_channel_with_config(ChannelConfig {
        label: CH_AUDIO.into(),
        ordered: false,
        reliability: Reliability::MaxRetransmits { retransmits: 0 },
        ..Default::default()
    });

    let (offer, pending) = change
        .apply()
        .ok_or_else(|| "failed to generate SDP offer".to_string())?;
    let sdp = offer.to_sdp_string();

    Ok((
        sdp,
        ClientOfferSetup {
            rtc,
            socket,
            local_addr,
            pending,
            video_mid,
            ch_ctrl,
            ch_input,
            ch_files,
            ch_audio,
        },
    ))
}

fn spawn_host_worker(
    offer_sdp: String,
    bind_ip: Option<IpAddr>,
    callbacks: Arc<EngineCallbacks>,
    quality: QualityConfig,
    download_dir: PathBuf,
    initial_displays: Vec<DisplayInfo>,
    next_tid: Arc<AtomicU64>,
) -> Result<(String, ActiveWorker), String> {
    let mut rtc = build_rtc(&quality);
    let (socket, local_addr, cands) = bind_udp(bind_ip)?;
    for c in cands {
        rtc.add_local_candidate(c);
    }

    let offer = SdpOffer::from_sdp_string(&offer_sdp)
        .map_err(|e| format!("invalid SDP offer: {e}"))?;
    let answer = rtc
        .sdp_api()
        .accept_offer(offer)
        .map_err(|e| format!("accept_offer failed: {e}"))?;
    let answer_sdp = answer.to_sdp_string();

    let stop = Arc::new(AtomicBool::new(false));
    let (cmd_tx, cmd_rx) = mpsc::channel();
    let (video_tx, video_rx) = mpsc::sync_channel::<EncodedFrame>(6);
    let wake = Arc::new(WakePipe::new()?);

    let stop_bg = stop.clone();
    let wake_bg = wake.clone();
    let handle = thread::Builder::new()
        .name("taildesk-rtc-host".into())
        .spawn(move || {
            let mut state = SessionLoopState {
                role: "host",
                rtc,
                socket,
                local_addr,
                video_mid: None,
                ch_ctrl: None,
                ch_input: None,
                ch_files: None,
                ch_audio: None,
                audio_open: false,
                callbacks,
                adaptive: AdaptiveBitrateController::new(quality),
                incoming_files: IncomingFiles::new(download_dir),
                outgoing_queue: VecDeque::new(),
                next_tid,
                initial_displays: Some(initial_displays),
                stop: stop_bg,
                wake: wake_bg,
                cmd_rx,
                video_rx,
                stats: SessionStats {
                    role: "host".into(),
                    state: "connecting".into(),
                    rtt_ms: 0.0,
                    bwe_mbps: 0.0,
                    tx_mbps: 0.0,
                    rx_mbps: 0.0,
                    loss_pct: 0.0,
                    target_bitrate_mbps: 0.0,
                    keyframe_requests: 0,
                    frames_sent: 0,
                    frames_received: 0,
                    control_open: false,
                    input_open: false,
                    files_open: false,
                },
                prev_bytes_tx: 0,
                prev_bytes_rx: 0,
                prev_stats_at: Instant::now(),
                video_start_at: None,
                tx_pacer: TxPacer::new(),
            };
            state.run();
        })
        .map_err(|e| format!("spawn host rtc thread failed: {e}"))?;

    Ok((
        answer_sdp,
        ActiveWorker {
            stop,
            cmd_tx,
            video_tx,
            wake,
            handle: Some(handle),
        },
    ))
}

fn spawn_client_worker(
    mut setup: ClientOfferSetup,
    answer_sdp: String,
    callbacks: Arc<EngineCallbacks>,
    quality: QualityConfig,
    download_dir: PathBuf,
    next_tid: Arc<AtomicU64>,
) -> Result<ActiveWorker, String> {
    let answer = str0m::change::SdpAnswer::from_sdp_string(&answer_sdp)
        .map_err(|e| format!("invalid SDP answer: {e}"))?;
    setup
        .rtc
        .sdp_api()
        .accept_answer(setup.pending, answer)
        .map_err(|e| format!("accept_answer failed: {e}"))?;

    let stop = Arc::new(AtomicBool::new(false));
    let (cmd_tx, cmd_rx) = mpsc::channel();
    let (video_tx, video_rx) = mpsc::sync_channel::<EncodedFrame>(2);
    let wake = Arc::new(WakePipe::new()?);

    let stop_bg = stop.clone();
    let wake_bg = wake.clone();
    let handle = thread::Builder::new()
        .name("taildesk-rtc-client".into())
        .spawn(move || {
            let mut state = SessionLoopState {
                role: "client",
                rtc: setup.rtc,
                socket: setup.socket,
                local_addr: setup.local_addr,
                video_mid: Some(setup.video_mid),
                ch_ctrl: Some(setup.ch_ctrl),
                ch_input: Some(setup.ch_input),
                ch_files: Some(setup.ch_files),
                ch_audio: Some(setup.ch_audio),
                audio_open: false,
                callbacks,
                adaptive: AdaptiveBitrateController::new(quality),
                incoming_files: IncomingFiles::new(download_dir),
                outgoing_queue: VecDeque::new(),
                next_tid,
                initial_displays: None,
                stop: stop_bg,
                wake: wake_bg,
                cmd_rx,
                video_rx,
                stats: SessionStats {
                    role: "client".into(),
                    state: "connecting".into(),
                    rtt_ms: 0.0,
                    bwe_mbps: 0.0,
                    tx_mbps: 0.0,
                    rx_mbps: 0.0,
                    loss_pct: 0.0,
                    target_bitrate_mbps: 0.0,
                    keyframe_requests: 0,
                    frames_sent: 0,
                    frames_received: 0,
                    control_open: false,
                    input_open: false,
                    files_open: false,
                },
                prev_bytes_tx: 0,
                prev_bytes_rx: 0,
                prev_stats_at: Instant::now(),
                video_start_at: None,
                tx_pacer: TxPacer::new(),
            };
            state.run();
        })
        .map_err(|e| format!("spawn client rtc thread failed: {e}"))?;

    Ok(ActiveWorker {
        stop,
        cmd_tx,
        video_tx,
        wake,
        handle: Some(handle),
    })
}

struct TxPacer {
    queue: VecDeque<(Vec<u8>, SocketAddr)>,
    tokens: f64,
    last_refill: Instant,
}

impl TxPacer {
    const BURST_BYTES: f64 = 24_000.0;
    const BYPASS_SIZE: usize = 256;
    const MAX_QUEUE: usize = 512;

    fn new() -> Self {
        Self {
            queue: VecDeque::new(),
            tokens: Self::BURST_BYTES,
            last_refill: Instant::now(),
        }
    }

    fn refill(&mut self, rate_bytes_per_sec: f64, now: Instant) {
        let dt = now.saturating_duration_since(self.last_refill).as_secs_f64();
        if dt > 0.0 {
            self.tokens = (self.tokens + dt * rate_bytes_per_sec).min(Self::BURST_BYTES);
            self.last_refill = now;
        }
    }

    fn send_or_enqueue(
        &mut self,
        socket: &UdpSocket,
        enabled: bool,
        rate_bytes_per_sec: f64,
        data: Vec<u8>,
        dest: SocketAddr,
    ) {
        if !enabled || data.len() <= Self::BYPASS_SIZE {
            let _ = socket.send_to(&data, dest);
            return;
        }
        let now = Instant::now();
        self.refill(rate_bytes_per_sec, now);
        if self.queue.is_empty() && self.tokens >= data.len() as f64 {
            self.tokens -= data.len() as f64;
            let _ = socket.send_to(&data, dest);
            return;
        }
        if self.queue.len() >= Self::MAX_QUEUE {
            if let Some((old, old_dest)) = self.queue.pop_front() {
                let _ = socket.send_to(&old, old_dest);
            }
        }
        self.queue.push_back((data, dest));
    }

    fn drain(&mut self, socket: &UdpSocket, enabled: bool, rate_bytes_per_sec: f64) -> Option<Duration> {
        if self.queue.is_empty() {
            return None;
        }
        if !enabled {
            while let Some((pkt, dest)) = self.queue.pop_front() {
                let _ = socket.send_to(&pkt, dest);
            }
            return None;
        }
        let now = Instant::now();
        self.refill(rate_bytes_per_sec, now);
        while let Some((pkt, _)) = self.queue.front() {
            let need = pkt.len() as f64;
            if self.tokens >= need {
                self.tokens -= need;
                let (pkt, dest) = self.queue.pop_front().unwrap();
                let _ = socket.send_to(&pkt, dest);
            } else {
                let wait_s = (need - self.tokens) / rate_bytes_per_sec.max(100_000.0);
                return Some(Duration::from_secs_f64(wait_s.clamp(0.0005, 0.005)));
            }
        }
        None
    }
}

struct SessionLoopState {
    role: &'static str,
    rtc: Rtc,
    socket: UdpSocket,
    local_addr: SocketAddr,
    video_mid: Option<Mid>,
    ch_ctrl: Option<ChannelId>,
    ch_input: Option<ChannelId>,
    ch_files: Option<ChannelId>,
    ch_audio: Option<ChannelId>,
    audio_open: bool,
    callbacks: Arc<EngineCallbacks>,
    adaptive: AdaptiveBitrateController,
    incoming_files: IncomingFiles,
    outgoing_queue: VecDeque<OutgoingFile>,
    next_tid: Arc<AtomicU64>,
    initial_displays: Option<Vec<DisplayInfo>>,
    stop: Arc<AtomicBool>,
    wake: Arc<WakePipe>,
    cmd_rx: Receiver<EngineCmd>,
    video_rx: Receiver<EncodedFrame>,
    stats: SessionStats,
    prev_bytes_tx: u64,
    prev_bytes_rx: u64,
    prev_stats_at: Instant,
    video_start_at: Option<Instant>,
    tx_pacer: TxPacer,
}

impl SessionLoopState {
    fn run(&mut self) {
        let mut recv_buf = vec![0u8; 2048];
        let mut next_timeout = Instant::now() + Duration::from_millis(2);
        let mut sent_initial_displays = false;

        while !self.stop.load(Ordering::Relaxed) && self.rtc.is_alive() {
            // 1. Drain commands from Swift / caller.
            while let Ok(cmd) = self.cmd_rx.try_recv() {
                match cmd {
                    EngineCmd::Stop => {
                        if self.stats.control_open {
                            self.write_text_channel(self.ch_ctrl, r#"{"type":"bye"}"#);
                            // Flush the SCTP bye packet onto UDP before closing socket.
                            for _ in 0..8 {
                                match self.rtc.poll_output() {
                                    Ok(Output::Transmit(t)) => {
                                        let _ = self.socket.send_to(&t.contents, t.destination);
                                    }
                                    Ok(Output::Event(_)) => {}
                                    _ => break,
                                }
                            }
                        }
                        self.rtc.disconnect();
                        self.stop.store(true, Ordering::Relaxed);
                        break;
                    }
                    EngineCmd::SendControl(json) => {
                        self.write_text_channel(self.ch_ctrl, &json);
                    }
                    EngineCmd::SendInput(json) => {
                        self.write_text_channel(self.ch_input, &json);
                    }
                    EngineCmd::SetQuality(cfg) => {
                        let update = self.adaptive.set_config(cfg);
                        self.stats.target_bitrate_mbps = update.target_bitrate_mbps;
                        if let Some(cb) = &self.callbacks.on_bitrate_update {
                            cb(&update);
                        }
                    }
                    EngineCmd::RequestKeyframe => {
                        self.send_pli();
                    }
                    EngineCmd::SetDownloadDir(dir) => {
                        self.incoming_files.set_download_dir(dir);
                    }
                    EngineCmd::CancelFile(tid) => {
                        let mut cancelled_evt: Option<FileEvent> = None;
                        if let Some(pos) = self.outgoing_queue.iter().position(|o| o.transfer_id == tid) {
                            let bad = self.outgoing_queue.remove(pos).unwrap();
                            cancelled_evt = Some(FileEvent::Completed {
                                transfer_id: tid,
                                direction: "send".into(),
                                file_name: bad.file_name,
                                total_bytes: bad.total_bytes,
                                saved_path: None,
                                verified: false,
                                error: Some("已取消".into()),
                            });
                        } else if let Some(evt) = self.incoming_files.cancel(tid) {
                            cancelled_evt = Some(evt);
                        }
                        if let Ok(json) = serde_json::to_string(&ControlMsg::FileCancel { transfer_id: tid }) {
                            self.write_text_channel(self.ch_ctrl, &json);
                        }
                        if let Some(evt) = cancelled_evt {
                            if let Some(cb) = &self.callbacks.on_file_event {
                                cb(&evt);
                            }
                        }
                    }
                    EngineCmd::SendAudio(pcm) => {
                        if self.audio_open {
                            if let Some(id) = self.ch_audio {
                                if let Some(mut ch) = self.rtc.channel(id) {
                                    // Drop stale audio packets instead of building jitter/latency.
                                    if ch.buffered_amount() < 16 * 1024 {
                                        let _ = ch.write(true, &pcm);
                                    }
                                }
                            }
                        }
                    }
                    EngineCmd::SendFile(path) => {
                        let tid = self.next_tid.fetch_add(1, Ordering::Relaxed);
                        match OutgoingFile::open(tid, &path) {
                            Ok(out) => {
                                if let Ok(json) = serde_json::to_string(&out.offer_msg()) {
                                    self.write_text_channel(self.ch_ctrl, &json);
                                }
                                self.outgoing_queue.push_back(out);
                            }
                            Err(err) => {
                                if let Some(cb) = &self.callbacks.on_file_event {
                                    cb(&FileEvent::Completed {
                                        transfer_id: tid,
                                        direction: "send".into(),
                                        file_name: path
                                            .file_name()
                                            .and_then(|s| s.to_str())
                                            .unwrap_or("file")
                                            .into(),
                                        total_bytes: 0,
                                        saved_path: None,
                                        verified: false,
                                        error: Some(err),
                                    });
                                }
                            }
                        }
                    }
                }
            }

            // 2. Host: push any queued encoded HEVC frames into str0m writer.
            if self.role == "host" {
                while let Ok(frame) = self.video_rx.try_recv() {
                    self.write_video_frame(frame);
                }
            }

            // 3. Pump outgoing chunked file transfers with SCTP backpressure.
            self.pump_files();

            // 4. Send initial display list once control channel is open on Host.
            if self.role == "host" && self.stats.control_open && !sent_initial_displays {
                if let Some(displays) = self.initial_displays.take() {
                    let active_id = displays
                        .iter()
                        .find(|d| d.is_primary)
                        .or_else(|| displays.first())
                        .map(|d| d.id)
                        .unwrap_or(0);
                    let msg = ControlMsg::Displays {
                        displays,
                        active_id,
                    };
                    if let Ok(json) = serde_json::to_string(&msg) {
                        self.write_text_channel(self.ch_ctrl, &json);
                    }
                }
                sent_initial_displays = true;
            }

            // 5. Read incoming UDP datagrams (non-blocking, drain larger burst batches cleanly).
            for _ in 0..512 {
                match self.socket.recv_from(&mut recv_buf) {
                    Ok((n, source)) => {
                        if let Ok(contents) = Receive::new(Protocol::Udp, source, self.local_addr, &recv_buf[..n]) {
                            let _ = self.rtc.handle_input(Input::Receive(Instant::now(), contents));
                        }
                    }
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(_) => break,
                }
            }

            // 6. Poll str0m outputs (Transmit, Event, Timeout).
            let pacing_enabled = self.role == "host" && self.adaptive.config().wifi_pacing;
            let pacing_rate_bps = (self.adaptive.current_mbps() * 1.45).clamp(16.0, 65.0) * 1_000_000.0 / 8.0;
            loop {
                match self.rtc.poll_output() {
                    Ok(Output::Transmit(t)) => {
                        self.tx_pacer.send_or_enqueue(
                            &self.socket,
                            pacing_enabled,
                            pacing_rate_bps,
                            t.contents.to_vec(),
                            t.destination,
                        );
                    }
                    Ok(Output::Event(evt)) => {
                        self.handle_event(evt);
                    }
                    Ok(Output::Timeout(t)) => {
                        next_timeout = t;
                        break;
                    }
                    Err(_) => {
                        self.stop.store(true, Ordering::Relaxed);
                        break;
                    }
                }
            }

            let pacing_wait = self.tx_pacer.drain(&self.socket, pacing_enabled, pacing_rate_bps);
            if let Some(wait) = pacing_wait {
                let pace_deadline = Instant::now() + wait;
                if pace_deadline < next_timeout {
                    next_timeout = pace_deadline;
                }
            }

            let now = Instant::now();
            if now >= next_timeout {
                let _ = self.rtc.handle_input(Input::Timeout(now));
                continue;
            }
            // Event-driven wait via libc::poll on UDP socket + wakeup pipe:
            // <100us wakeup on video frames, input events, and RTP packets; 0% CPU when idle.
            let timeout_ms = next_timeout
                .saturating_duration_since(now)
                .as_millis()
                .min(20) as libc::c_int;
            let udp_fd = std::os::unix::io::AsRawFd::as_raw_fd(&self.socket);
            let mut pfds = [
                libc::pollfd {
                    fd: udp_fd,
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: self.wake.read_fd,
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            unsafe {
                libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, timeout_ms);
            }
            if (pfds[1].revents & libc::POLLIN) != 0 {
                self.wake.drain();
            }
            let now_after = Instant::now();
            if now_after >= next_timeout {
                let _ = self.rtc.handle_input(Input::Timeout(now_after));
            }
        }

        self.stats.state = "disconnected".into();
        self.stats.control_open = false;
        self.stats.input_open = false;
        self.stats.files_open = false;
        if let Some(cb) = &self.callbacks.on_stats {
            cb(&self.stats);
        }
        emit_state(&self.callbacks, "disconnected", "连接已断开");
    }

    fn write_video_frame(&mut self, frame: EncodedFrame) {
        let Some(mid) = self.video_mid else {
            return;
        };
        let Some(writer) = self.rtc.writer(mid) else {
            return;
        };
        // Strictly use H.265 (HEVC) payload type to match VideoToolbox HEVC encoder/decoder.
        let pt = writer
            .payload_params()
            .find(|p| p.spec().codec == str0m::format::Codec::H265)
            .map(|p| p.pt());
        let Some(pt) = pt else {
            return;
        };
        let now = Instant::now();
        let start = *self.video_start_at.get_or_insert(now);
        let rtp_time = if frame.pts_us > 0 {
            MediaTime::new(
                (frame.pts_us * 90) / 1000,
                Frequency::NINETY_KHZ,
            )
        } else {
            let elapsed = now.duration_since(start).as_secs_f64();
            MediaTime::from_seconds(elapsed)
        };
        let _ = writer.write(pt, now, rtp_time, frame.data);
        self.stats.frames_sent += 1;
        let _ = frame.is_keyframe;
    }

    fn send_pli(&mut self) {
        if let Some(mid) = self.video_mid {
            if let Some(mut writer) = self.rtc.writer(mid) {
                let _ = writer.request_keyframe(None, KeyframeRequestKind::Pli);
            }
        }
        if let Ok(json) = serde_json::to_string(&ControlMsg::KeyframeReq) {
            self.write_text_channel(self.ch_ctrl, &json);
        }
    }

    fn write_text_channel(&mut self, ch_id: Option<ChannelId>, text: &str) {
        let Some(id) = ch_id else {
            return;
        };
        if let Some(mut ch) = self.rtc.channel(id) {
            let _ = ch.write(false, text.as_bytes());
        }
    }

    fn pump_files(&mut self) {
        if !self.stats.files_open || self.outgoing_queue.is_empty() {
            return;
        }
        let Some(id) = self.ch_files else {
            return;
        };
        let mut completed_info: Option<(u64, String, u64)> = None;
        loop {
            let buffered = {
                let Some(mut ch) = self.rtc.channel(id) else {
                    break;
                };
                ch.buffered_amount()
            };
            if buffered >= FILE_BUFFER_HIGH_WATER {
                break;
            }
            let Some(front) = self.outgoing_queue.front_mut() else {
                break;
            };
            match front.next_packet() {
                Ok(Some((pkt, evt))) => {
                    if let Some(mut ch) = self.rtc.channel(id) {
                        let _ = ch.write(true, &pkt);
                    }
                    if let Some(e) = evt {
                        if let Some(cb) = &self.callbacks.on_file_event {
                            cb(&e);
                        }
                    }
                    if front.is_done() {
                        completed_info = Some((
                            front.transfer_id,
                            front.file_name.clone(),
                            front.total_bytes,
                        ));
                        self.outgoing_queue.pop_front();
                        break;
                    }
                }
                Ok(None) => {
                    self.outgoing_queue.pop_front();
                    break;
                }
                Err(err) => {
                    let bad = self.outgoing_queue.pop_front().unwrap();
                    if let Some(cb) = &self.callbacks.on_file_event {
                        cb(&FileEvent::Completed {
                            transfer_id: bad.transfer_id,
                            direction: "send".into(),
                            file_name: bad.file_name,
                            total_bytes: bad.total_bytes,
                            saved_path: None,
                            verified: false,
                            error: Some(err),
                        });
                    }
                    break;
                }
            }
        }
        if let Some((tid, name, total)) = completed_info {
            if let Some(cb) = &self.callbacks.on_file_event {
                cb(&FileEvent::Completed {
                    transfer_id: tid,
                    direction: "send".into(),
                    file_name: name,
                    total_bytes: total,
                    saved_path: None,
                    verified: true,
                    error: None,
                });
            }
        }
    }

    fn handle_event(&mut self, evt: Event) {
        match evt {
            Event::Connected => {
                self.stats.state = "connected".into();
                emit_state(&self.callbacks, "connected", "WebRTC 已连接 (DTLS-SRTP)");
                if self.role == "host" {
                    if let Some(cb) = &self.callbacks.on_keyframe_req {
                        cb();
                    }
                }
            }
            Event::MediaAdded(m) => {
                if m.kind == MediaKind::Video {
                    self.video_mid = Some(m.mid);
                    if self.role == "host" {
                        if let Some(cb) = &self.callbacks.on_keyframe_req {
                            cb();
                        }
                    }
                }
            }
            Event::MediaData(md) => {
                if !md.contiguous {
                    self.send_pli();
                    return;
                }
                self.stats.frames_received += 1;
                if let Some(cb) = &self.callbacks.on_video_frame {
                    let is_kf = md.data.len() > 4 && is_hevc_keyframe(&md.data);
                    let pts_us = (md.time.as_seconds() * 1_000_000.0) as u64;
                    cb(&md.data, is_kf, pts_us);
                }
            }
            Event::ChannelOpen(id, label) => {
                match label.as_str() {
                    CH_CONTROL => {
                        self.ch_ctrl = Some(id);
                        self.stats.control_open = true;
                    }
                    CH_INPUT => {
                        self.ch_input = Some(id);
                        self.stats.input_open = true;
                    }
                    CH_FILES => {
                        self.ch_files = Some(id);
                        self.stats.files_open = true;
                        if let Some(mut ch) = self.rtc.channel(id) {
                            ch.set_buffered_amount_low_threshold(FILE_BUFFER_LOW_WATER);
                        }
                    }
                    CH_AUDIO => {
                        self.ch_audio = Some(id);
                        self.audio_open = true;
                    }
                    _ => {}
                }
            }
            Event::ChannelClose(id) => {
                if self.ch_ctrl == Some(id) {
                    self.stats.control_open = false;
                    self.stop.store(true, Ordering::Relaxed);
                } else if self.ch_input == Some(id) {
                    self.stats.input_open = false;
                } else if self.ch_files == Some(id) {
                    self.stats.files_open = false;
                } else if self.ch_audio == Some(id) {
                    self.audio_open = false;
                }
            }
            Event::ChannelBufferedAmountLow(id) => {
                if self.ch_files == Some(id) {
                    self.pump_files();
                }
            }
            Event::ChannelData(cd) => {
                if self.ch_ctrl == Some(cd.id) {
                    if let Ok(text) = std::str::from_utf8(&cd.data) {
                        self.handle_control_message(text);
                    }
                } else if self.ch_input == Some(cd.id) {
                    if let Ok(text) = std::str::from_utf8(&cd.data) {
                        if let Some(cb) = &self.callbacks.on_input_json {
                            cb(text);
                        }
                    }
                } else if self.ch_audio == Some(cd.id) {
                    if let Some(cb) = &self.callbacks.on_audio_frame {
                        cb(&cd.data);
                    }
                } else if self.ch_files == Some(cd.id) {
                    if let Some((tid, idx, body)) = decode_file_chunk(&cd.data) {
                        match self.incoming_files.write_chunk(tid, idx, body) {
                            Ok((evt, ack)) => {
                                if let Some(e) = evt {
                                    if let Some(cb) = &self.callbacks.on_file_event {
                                        cb(&e);
                                    }
                                }
                                if let Some(a) = ack {
                                    if let Ok(json) = serde_json::to_string(&a) {
                                        self.write_text_channel(self.ch_ctrl, &json);
                                    }
                                }
                            }
                            Err(e) => {
                                if let Some(cb) = &self.callbacks.on_file_event {
                                    cb(&FileEvent::Completed {
                                        transfer_id: tid,
                                        direction: "receive".into(),
                                        file_name: "file".into(),
                                        total_bytes: 0,
                                        saved_path: None,
                                        verified: false,
                                        error: Some(e),
                                    });
                                }
                            }
                        }
                    }
                }
            }
            Event::KeyframeRequest(_) => {
                self.stats.keyframe_requests += 1;
                if let Some(cb) = &self.callbacks.on_keyframe_req {
                    cb();
                }
            }
            Event::EgressBitrateEstimate(BweKind::Twcc { estimate, .. }) => {
                let bwe_mbps = estimate.as_f64() / 1_000_000.0;
                self.stats.bwe_mbps = (bwe_mbps * 100.0).round() / 100.0;
                if let Some(update) = self.adaptive.on_bwe(bwe_mbps, Instant::now()) {
                    self.stats.target_bitrate_mbps = update.target_bitrate_mbps;
                    if let Some(cb) = &self.callbacks.on_bitrate_update {
                        cb(&update);
                    }
                }
            }
            Event::PeerStats(ps) => {
                let now = Instant::now();
                let dt = now.duration_since(self.prev_stats_at).as_secs_f64().max(0.05);
                let tx_delta = ps.peer_bytes_tx.saturating_sub(self.prev_bytes_tx);
                let rx_delta = ps.peer_bytes_rx.saturating_sub(self.prev_bytes_rx);
                self.prev_bytes_tx = ps.peer_bytes_tx;
                self.prev_bytes_rx = ps.peer_bytes_rx;
                self.prev_stats_at = now;

                self.stats.tx_mbps = ((tx_delta as f64 * 8.0) / dt / 1_000_000.0 * 100.0).round() / 100.0;
                self.stats.rx_mbps = ((rx_delta as f64 * 8.0) / dt / 1_000_000.0 * 100.0).round() / 100.0;
                if let Some(rtt) = ps.rtt {
                    self.stats.rtt_ms = (rtt.as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
                }
                if let Some(bwe) = ps.bwe_tx {
                    self.stats.bwe_mbps = (bwe.as_f64() / 1_000_000.0 * 100.0).round() / 100.0;
                }
                let loss = if self.role == "host" {
                    ps.egress_loss_fraction
                } else {
                    ps.ingress_loss_fraction
                };
                if let Some(l) = loss {
                    self.stats.loss_pct = (l.max(0.0) as f64 * 10000.0).round() / 100.0;
                }
                if self.role == "host" {
                    let rtt_opt = ps.rtt.map(|d| d.as_secs_f64() * 1000.0);
                    if let Some(update) = self.adaptive.on_stats(rtt_opt, ps.egress_loss_fraction, now) {
                        self.stats.target_bitrate_mbps = update.target_bitrate_mbps;
                        if let Some(cb) = &self.callbacks.on_bitrate_update {
                            cb(&update);
                        }
                    } else {
                        self.stats.target_bitrate_mbps =
                            (self.adaptive.current_mbps() * 100.0).round() / 100.0;
                    }
                }
                if let Some(cb) = &self.callbacks.on_stats {
                    cb(&self.stats);
                }
            }
            Event::Closed => {
                self.stop.store(true, Ordering::Relaxed);
            }
            _ => {}
        }
    }

    fn handle_control_message(&mut self, text: &str) {
        if text.contains("\"type\":\"bye\"") || text.contains("\"type\": \"bye\"") {
            self.stop.store(true, Ordering::Relaxed);
            return;
        }
        if let Ok(msg) = serde_json::from_str::<ControlMsg>(text) {
            match &msg {
                ControlMsg::KeyframeReq => {
                    self.stats.keyframe_requests += 1;
                    if let Some(cb) = &self.callbacks.on_keyframe_req {
                        cb();
                    }
                }
                ControlMsg::QualityConfig { config } => {
                    let update = self.adaptive.set_config(config.clone());
                    self.stats.target_bitrate_mbps = update.target_bitrate_mbps;
                    if let Some(cb) = &self.callbacks.on_bitrate_update {
                        cb(&update);
                    }
                }
                ControlMsg::Ping { ts_ms } => {
                    if let Ok(pong) = serde_json::to_string(&ControlMsg::Pong { ts_ms: *ts_ms }) {
                        self.write_text_channel(self.ch_ctrl, &pong);
                    }
                }
                ControlMsg::FileOffer {
                    transfer_id,
                    file_name,
                    file_size,
                    sha256,
                } => {
                    if let Ok(Some(evt)) = self.incoming_files.register_offer(
                        *transfer_id,
                        file_name.clone(),
                        *file_size,
                        sha256.clone(),
                    ) {
                        if let Some(cb) = &self.callbacks.on_file_event {
                            cb(&evt);
                        }
                    }
                }
                ControlMsg::FileCancel { transfer_id } => {
                    if let Some(pos) = self.outgoing_queue.iter().position(|o| o.transfer_id == *transfer_id) {
                        let bad = self.outgoing_queue.remove(pos).unwrap();
                        if let Some(cb) = &self.callbacks.on_file_event {
                            cb(&FileEvent::Completed {
                                transfer_id: *transfer_id,
                                direction: "send".into(),
                                file_name: bad.file_name,
                                total_bytes: bad.total_bytes,
                                saved_path: None,
                                verified: false,
                                error: Some("对端已取消".into()),
                            });
                        }
                    } else if let Some(evt) = self.incoming_files.cancel(*transfer_id) {
                        if let Some(cb) = &self.callbacks.on_file_event {
                            cb(&evt);
                        }
                    }
                }
                _ => {}
            }
        }
        if let Some(cb) = &self.callbacks.on_control_json {
            cb(text);
        }
    }
}

fn emit_state(cb: &Arc<EngineCallbacks>, state: &str, message: &str) {
    if let Some(f) = &cb.on_state {
        f(state, message);
    }
}

fn is_hevc_keyframe(annex_b: &[u8]) -> bool {
    let mut i = 0;
    while i + 4 < annex_b.len() {
        let (sc_len, found) = if annex_b[i] == 0 && annex_b[i + 1] == 0 && annex_b[i + 2] == 1 {
            (3, true)
        } else if i + 5 < annex_b.len()
            && annex_b[i] == 0
            && annex_b[i + 1] == 0
            && annex_b[i + 2] == 0
            && annex_b[i + 3] == 1
        {
            (4, true)
        } else {
            (1, false)
        };
        if found {
            let nal_type = (annex_b[i + sc_len] >> 1) & 0x3F;
            if (16..=21).contains(&nal_type) || nal_type == 32 || nal_type == 33 {
                return true;
            }
            i += sc_len + 1;
        } else {
            i += 1;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv4Addr;
    use std::sync::mpsc;

    #[test]
    fn webrtc_loopback_h265_and_channels_and_file() {
        let (host_ctrl_tx, host_ctrl_rx) = mpsc::channel::<String>();
        let (host_in_tx, host_in_rx) = mpsc::channel::<String>();
        let (client_video_tx, client_video_rx) = mpsc::channel::<Vec<u8>>();
        let (client_file_tx, client_file_rx) = mpsc::channel::<FileEvent>();
        let (host_conn_tx, host_conn_rx) = mpsc::channel::<()>();
        let (client_conn_tx, client_conn_rx) = mpsc::channel::<()>();

        let dir = std::env::temp_dir().join(format!("taildesk-rtc-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let src_file = dir.join("hello.txt");
        let content = b"TailDesk WebRTC Rust core file transfer test!".repeat(200);
        std::fs::write(&src_file, &content).unwrap();

        let host_cb = Arc::new(EngineCallbacks {
            on_state: Some(Arc::new(move |s, _| {
                if s == "connected" {
                    let _ = host_conn_tx.send(());
                }
            })),
            on_control_json: Some(Arc::new(move |j| {
                let _ = host_ctrl_tx.send(j.to_string());
            })),
            on_input_json: Some(Arc::new(move |j| {
                let _ = host_in_tx.send(j.to_string());
            })),
            ..Default::default()
        });

        let client_cb = Arc::new(EngineCallbacks {
            on_state: Some(Arc::new(move |s, _| {
                if s == "connected" {
                    let _ = client_conn_tx.send(());
                }
            })),
            on_video_frame: Some(Arc::new(move |d, _, _| {
                let _ = client_video_tx.send(d.to_vec());
            })),
            on_file_event: Some(Arc::new(move |e| {
                let _ = client_file_tx.send(e.clone());
            })),
            ..Default::default()
        });

        let q = QualityConfig::default();
        let loopback = Some(IpAddr::V4(Ipv4Addr::LOCALHOST));
        let (offer_sdp, setup) = create_client_offer(loopback, q.clone()).unwrap();
        let (answer_sdp, mut host_w) = spawn_host_worker(
            offer_sdp,
            loopback,
            host_cb,
            q.clone(),
            dir.join("host_dl"),
            vec![],
            Arc::new(AtomicU64::new(1)),
        )
        .unwrap();
        let mut client_w = spawn_client_worker(
            setup,
            answer_sdp,
            client_cb,
            q,
            dir.join("client_dl"),
            Arc::new(AtomicU64::new(100)),
        )
        .unwrap();

        host_conn_rx.recv_timeout(Duration::from_secs(5)).expect("host connected");
        client_conn_rx.recv_timeout(Duration::from_secs(5)).expect("client connected");
        thread::sleep(Duration::from_millis(250));

        // 1. Control & input DataChannel check
        let _ = client_w.cmd_tx.send(EngineCmd::SendControl(r#"{"type":"ping","ts_ms":123}"#.into()));
        let got_ctrl = host_ctrl_rx.recv_timeout(Duration::from_secs(3)).expect("control msg");
        assert!(got_ctrl.contains("ping"));

        let _ = client_w.cmd_tx.send(EngineCmd::SendInput(r#"{"type":"mouse_move","x":0.5,"y":0.5}"#.into()));
        let got_in = host_in_rx.recv_timeout(Duration::from_secs(3)).expect("input msg");
        assert!(got_in.contains("mouse_move"));

        // 2. HEVC Annex-B frame (VPS/SPS/PPS/IDR-like test NALUs)
        let hevc_au = [
            0u8, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, // VPS
            0, 0, 0, 1, 0x42, 0x01, 0x01, 0x01, 0x60, 0x00,   // SPS
            0, 0, 0, 1, 0x44, 0x01, 0xC0, 0x73, 0xC0,         // PPS
            0, 0, 0, 1, 0x26, 0x01, 0xAF, 0x08, 0x42, 0x99,   // IDR_W_RADL
        ];
        let _ = host_w.video_tx.try_send(EncodedFrame {
            data: hevc_au.to_vec(),
            pts_us: 33_333,
            is_keyframe: true,
        });
        let _ = client_video_rx.recv_timeout(Duration::from_secs(3));

        // 3. File transfer over SCTP DataChannel with SHA-256 verification
        let _ = host_w.cmd_tx.send(EngineCmd::SendFile(src_file));
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut verified = false;
        while Instant::now() < deadline {
            if let Ok(evt) = client_file_rx.recv_timeout(Duration::from_millis(200)) {
                if let FileEvent::Completed { verified: v, saved_path, .. } = evt {
                    assert!(v);
                    let got = std::fs::read(saved_path.unwrap()).unwrap();
                    assert_eq!(got, content);
                    verified = true;
                    break;
                }
            }
        }
        assert!(verified, "file transfer must complete and verify SHA-256");

        host_w.shutdown();
        client_w.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
