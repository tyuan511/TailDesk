use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use taildesk_core::models::QualityConfig;
use taildesk_core::rtc_engine::{EngineCallbacks, TailDeskEngine};

// Real-world head-to-head link emulator benchmark for Rust str0m 0.26.0 WebRTC.
// A transparent HTTP + dual-socket UDP middlebox rewrites SDP host candidate ports so
// ICE, DTLS-SRTP, TWCC BWE, RTX/NACK, SCTP, and tx_pacer run 100% unmodified through
// an exact emulated bottleneck (token bucket, finite/bufferbloat queue, competing UDP flow,
// propagation RTT, packet loss, burst wipeout, jitter, and periodic Wi-Fi 98ms stalls).

fn now_ns() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() as u64
}

fn pct(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

#[derive(Clone)]
struct LinkProfile {
    /// Dynamic bottleneck rate schedule: `(at_ms, mbps)`
    rate_schedule: Vec<(u64, f64)>,
    /// Bottleneck queue limit in bytes (e.g. 200 KB shallow tail-drop vs 2 MB bufferbloat)
    queue_bytes: usize,
    /// One-way propagation delay in ms (RTT = 2 * one_way_ms)
    one_way_ms: u64,
    /// Random drop probability (%)
    loss_pct: f64,
    /// Optional burst loss: every `burst_every_pkts`, drop `burst_len` consecutive packets
    burst_every_pkts: u64,
    burst_len: u64,
    /// Optional periodic Wi-Fi beacon stall: `(period_ms, duration_ms)`
    stall: Option<(u64, u64)>,
    /// Optional competing bulk UDP flow sharing the exact same bottleneck queue: `(start_ms, end_ms, mbps)`
    competing_flow: Option<(u64, u64, f64)>,
}

struct QueuedPkt {
    data: Vec<u8>,
    ready_at: Instant,
    is_competing: bool,
}

#[derive(Default)]
struct LinkStats {
    fwd_pkts: AtomicU64,
    drop_q_pkts: AtomicU64,
    drop_loss_pkts: AtomicU64,
    competing_sent_bytes: AtomicU64,
}

struct LinkEmulator {
    stop: Arc<AtomicBool>,
    stats: Arc<LinkStats>,
    sig_port: u16,
    _threads: Vec<thread::JoinHandle<()>>,
}

fn rate_at(schedule: &[(u64, f64)], elapsed_ms: u64) -> f64 {
    let mut r = schedule.first().map(|x| x.1).unwrap_or(1000.0);
    for &(t, mbps) in schedule {
        if elapsed_ms >= t {
            r = mbps;
        }
    }
    r
}

fn rewrite_sdp_port(sdp: &str, new_port: u16) -> (String, Option<u16>) {
    let mut orig_port = None;
    let mut out = String::with_capacity(sdp.len() + 32);
    for line in sdp.split("\r\n") {
        if line.starts_with("a=candidate:") {
            let parts: Vec<&str> = line.split(' ').collect();
            if parts.len() >= 6 {
                if let Ok(p) = parts[5].parse::<u16>() {
                    orig_port = Some(p);
                    let mut np = parts.clone();
                    let pstr = new_port.to_string();
                    np[5] = &pstr;
                    out.push_str(&np.join(" "));
                    out.push_str("\r\n");
                    continue;
                }
            }
        }
        out.push_str(line);
        out.push_str("\r\n");
    }
    // Trim trailing extra CRLF if original didn't end with one
    if !sdp.ends_with("\r\n") && out.ends_with("\r\n") {
        out.truncate(out.len() - 2);
    }
    (out, orig_port)
}

fn read_http_message(stream: &mut TcpStream) -> Option<(String, Vec<u8>)> {
    let mut buf = Vec::with_capacity(8192);
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
    }
    let header_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut content_len = 0usize;
    for line in header_str.lines() {
        let lower = line.to_ascii_lowercase();
        if let Some(v) = lower.strip_prefix("content-length:") {
            content_len = v.trim().parse().unwrap_or(0);
        }
    }
    while buf.len() < header_end + content_len {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let body = buf[header_end..(header_end + content_len).min(buf.len())].to_vec();
    Some((header_str, body))
}

fn start_link_emulator(real_host_sig_port: u16, profile: LinkProfile, start_gate: Arc<AtomicBool>) -> LinkEmulator {
    let stop = Arc::new(AtomicBool::new(false));
    let stats = Arc::new(LinkStats::default());

    let sock_for_host = UdpSocket::bind("127.0.0.1:0").unwrap();
    let sock_for_client = UdpSocket::bind("127.0.0.1:0").unwrap();
    sock_for_host.set_nonblocking(true).unwrap();
    sock_for_client.set_nonblocking(true).unwrap();
    let relay_host_port = sock_for_host.local_addr().unwrap().port();
    let relay_client_port = sock_for_client.local_addr().unwrap().port();

    let host_addr: Arc<Mutex<Option<SocketAddr>>> = Arc::new(Mutex::new(None));
    let client_addr: Arc<Mutex<Option<SocketAddr>>> = Arc::new(Mutex::new(None));

    // HTTP /offer proxy rewrites candidate ports so ICE traverses our emulator sockets transparently.
    let sig_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let sig_port = sig_listener.local_addr().unwrap().port();

    let host_addr_sig = host_addr.clone();
    let client_addr_sig = client_addr.clone();
    let stop_sig = stop.clone();
    sig_listener.set_nonblocking(true).unwrap();
    let t_sig = thread::spawn(move || {
        while !stop_sig.load(Ordering::Relaxed) {
            match sig_listener.accept() {
                Ok((mut cli, _)) => {
                    cli.set_nonblocking(false).ok();
                    if let Some((hdr, body)) = read_http_message(&mut cli) {
                        let first_line = hdr.lines().next().unwrap_or("");
                        let mut upstream = match TcpStream::connect(("127.0.0.1", real_host_sig_port)) {
                            Ok(s) => s,
                            Err(_) => continue,
                        };
                        let mut new_body = body.clone();
                        if first_line.starts_with("POST /offer") {
                            if let Ok(mut v) = serde_json::from_slice::<serde_json::Value>(&body) {
                                if let Some(sdp) = v.get("offer_sdp").and_then(|x| x.as_str()) {
                                    let (rewritten, orig_p) = rewrite_sdp_port(sdp, relay_host_port);
                                    if let Some(p) = orig_p {
                                        *client_addr_sig.lock().unwrap() = Some(format!("127.0.0.1:{p}").parse().unwrap());
                                    }
                                    v["offer_sdp"] = serde_json::Value::String(rewritten);
                                    new_body = serde_json::to_vec(&v).unwrap();
                                }
                            }
                        }
                        let mut req_hdr = String::new();
                        for line in hdr.lines() {
                            if line.is_empty() {
                                continue;
                            }
                            if line.to_ascii_lowercase().starts_with("content-length:") {
                                req_hdr.push_str(&format!("Content-Length: {}\r\n", new_body.len()));
                            } else {
                                req_hdr.push_str(line);
                                req_hdr.push_str("\r\n");
                            }
                        }
                        req_hdr.push_str("\r\n");
                        let _ = upstream.write_all(req_hdr.as_bytes());
                        let _ = upstream.write_all(&new_body);
                        let _ = upstream.flush();

                        if let Some((rhdr, rbody)) = read_http_message(&mut upstream) {
                            let mut out_body = rbody.clone();
                            if first_line.starts_with("POST /offer") {
                                if let Ok(mut v) = serde_json::from_slice::<serde_json::Value>(&rbody) {
                                    if let Some(sdp) = v.get("answer_sdp").and_then(|x| x.as_str()) {
                                        let (rewritten, orig_p) = rewrite_sdp_port(sdp, relay_client_port);
                                        if let Some(p) = orig_p {
                                            *host_addr_sig.lock().unwrap() = Some(format!("127.0.0.1:{p}").parse().unwrap());
                                        }
                                        v["answer_sdp"] = serde_json::Value::String(rewritten);
                                        out_body = serde_json::to_vec(&v).unwrap();
                                    }
                                }
                            }
                            let mut resp_hdr = String::new();
                            for line in rhdr.lines() {
                                if line.is_empty() {
                                    continue;
                                }
                                if line.to_ascii_lowercase().starts_with("content-length:") {
                                    resp_hdr.push_str(&format!("Content-Length: {}\r\n", out_body.len()));
                                } else {
                                    resp_hdr.push_str(line);
                                    resp_hdr.push_str("\r\n");
                                }
                            }
                            resp_hdr.push_str("\r\n");
                            let _ = cli.write_all(resp_hdr.as_bytes());
                            let _ = cli.write_all(&out_body);
                            let _ = cli.flush();
                        }
                    }
                }
                Err(_) => thread::sleep(Duration::from_millis(2)),
            }
        }
    });

    // Shared UDP forwarding loop with exact bottleneck queue, delay, loss, stall & competing flow.
    let stop_udp = stop.clone();
    let stats_udp = stats.clone();
    let t_udp = thread::spawn(move || {
        let mut h2c_q: VecDeque<QueuedPkt> = VecDeque::with_capacity(2048);
        let mut h2c_q_bytes: usize = 0;
        let mut c2h_q: VecDeque<QueuedPkt> = VecDeque::with_capacity(512);
        let mut buf = [0u8; 2048];
        let mut rng: u64 = 0xD1B54A32D192ED03;
        let mut rand_pct = || -> f64 {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            (rng % 10_000) as f64 / 100.0
        };
        let mut h2c_pkt_idx: u64 = 0;
        let mut burst_rem: u64 = 0;
        let mut next_tx_h2c = Instant::now();
        let mut gate_started: Option<Instant> = None;
        let mut competing_acc_bytes: f64 = 0.0;
        let mut last_tick = Instant::now();

        while !stop_udp.load(Ordering::Relaxed) {
            let now = Instant::now();
            let dt_s = now.duration_since(last_tick).as_secs_f64().min(0.05);
            last_tick = now;

            let active = start_gate.load(Ordering::Relaxed);
            if active && gate_started.is_none() {
                gate_started = Some(now);
            }
            let elapsed_ms = gate_started.map(|g| now.duration_since(g).as_millis() as u64).unwrap_or(0);
            let cur_mbps = if active { rate_at(&profile.rate_schedule, elapsed_ms) } else { 1000.0 };
            let delay = if active { Duration::from_millis(profile.one_way_ms) } else { Duration::ZERO };

            // Inject competing bulk UDP flow into the exact same bottleneck queue!
            if active {
                if let Some((cs, ce, cmbps)) = profile.competing_flow {
                    if elapsed_ms >= cs && elapsed_ms < ce {
                        competing_acc_bytes += (cmbps * 1_000_000.0 / 8.0) * dt_s;
                        while competing_acc_bytes >= 1200.0 {
                            competing_acc_bytes -= 1200.0;
                            if h2c_q_bytes + 1200 <= profile.queue_bytes {
                                h2c_q.push_back(QueuedPkt {
                                    data: Vec::new(),
                                    ready_at: now + delay,
                                    is_competing: true,
                                });
                                h2c_q_bytes += 1200;
                                stats_udp.competing_sent_bytes.fetch_add(1200, Ordering::Relaxed);
                            }
                        }
                    }
                }
            }

            // Drain host -> client socket
            loop {
                match sock_for_host.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        *host_addr.lock().unwrap() = Some(src);
                        if active {
                            h2c_pkt_idx += 1;
                            let mut drop_it = false;
                            if burst_rem > 0 {
                                burst_rem -= 1;
                                drop_it = true;
                            } else if profile.burst_every_pkts > 0 && h2c_pkt_idx % profile.burst_every_pkts == 0 {
                                burst_rem = profile.burst_len.saturating_sub(1);
                                drop_it = true;
                            } else if profile.loss_pct > 0.0 && rand_pct() < profile.loss_pct {
                                drop_it = true;
                            }
                            if drop_it {
                                stats_udp.drop_loss_pkts.fetch_add(1, Ordering::Relaxed);
                                continue;
                            }
                            if h2c_q_bytes + n > profile.queue_bytes {
                                stats_udp.drop_q_pkts.fetch_add(1, Ordering::Relaxed);
                                continue;
                            }
                        }
                        h2c_q.push_back(QueuedPkt {
                            data: buf[..n].to_vec(),
                            ready_at: now + delay,
                            is_competing: false,
                        });
                        h2c_q_bytes += n;
                    }
                    Err(_) => break,
                }
            }

            // Drain client -> host socket (symmetric propagation delay)
            loop {
                match sock_for_client.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        *client_addr.lock().unwrap() = Some(src);
                        c2h_q.push_back(QueuedPkt {
                            data: buf[..n].to_vec(),
                            ready_at: now + delay,
                            is_competing: false,
                        });
                    }
                    Err(_) => break,
                }
            }

            // Emit client -> host
            let h_dst = *host_addr.lock().unwrap();
            while let Some(front) = c2h_q.front() {
                if front.ready_at <= now {
                    let pkt = c2h_q.pop_front().unwrap();
                    if let Some(dst) = h_dst {
                        let _ = sock_for_host.send_to(&pkt.data, dst);
                    }
                } else {
                    break;
                }
            }

            // Check periodic Wi-Fi beacon stall on host -> client
            let stalled = if active {
                if let Some((period, dur)) = profile.stall {
                    elapsed_ms > 0 && (elapsed_ms % period) < dur
                } else {
                    false
                }
            } else {
                false
            };

            // Emit host -> client paced by bottleneck link rate
            let c_dst = *client_addr.lock().unwrap();
            if !stalled {
                while let Some(front) = h2c_q.front() {
                    if front.ready_at <= now && next_tx_h2c <= now {
                        let pkt = h2c_q.pop_front().unwrap();
                        let pkt_len = if pkt.is_competing { 1200 } else { pkt.data.len() };
                        h2c_q_bytes = h2c_q_bytes.saturating_sub(pkt_len);
                        let ser_ns = ((pkt_len as f64 * 8.0) / (cur_mbps * 1_000_000.0) * 1e9) as u64;
                        let base = if next_tx_h2c + Duration::from_millis(5) < now { now } else { next_tx_h2c };
                        next_tx_h2c = base + Duration::from_nanos(ser_ns);
                        if !pkt.is_competing {
                            if let Some(dst) = c_dst {
                                let _ = sock_for_client.send_to(&pkt.data, dst);
                                stats_udp.fwd_pkts.fetch_add(1, Ordering::Relaxed);
                            }
                        }
                    } else {
                        break;
                    }
                }
            }

            thread::sleep(Duration::from_micros(250));
        }
    });

    LinkEmulator {
        stop,
        stats,
        sig_port,
        _threads: vec![t_sig, t_udp],
    }
}

impl Drop for LinkEmulator {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        thread::sleep(Duration::from_millis(10));
    }
}

fn build_frame(seq: u32, payload_bytes: usize, is_kf: bool, send_ns: u64) -> Vec<u8> {
    let mut buf = Vec::with_capacity(payload_bytes + 64);
    if is_kf {
        buf.extend_from_slice(&[0, 0, 0, 1, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF]);
        buf.extend_from_slice(&[0, 0, 0, 1, 0x42, 0x01, 0x01, 0x01, 0x60, 0x00]);
        buf.extend_from_slice(&[0, 0, 0, 1, 0x44, 0x01, 0xC0, 0x73, 0xC0]);
        buf.extend_from_slice(&[0, 0, 0, 1, 0x26, 0x01]);
    } else {
        buf.extend_from_slice(&[0, 0, 0, 1, 0x02, 0x01]);
    }
    let body_len = payload_bytes.saturating_sub(buf.len()).max(32);
    let start = buf.len();
    buf.resize(start + body_len, 0x5A);
    buf[start..start + 4].copy_from_slice(b"TDB!");
    for (i, b) in seq.to_le_bytes().iter().enumerate() {
        buf[start + 4 + i * 2] = 0x80 | (b & 0x0F);
        buf[start + 4 + i * 2 + 1] = 0x80 | ((b >> 4) & 0x0F);
    }
    let tail = start + 12;
    for (i, b) in send_ns.to_le_bytes().iter().enumerate() {
        buf[tail + i * 2] = 0x80 | (b & 0x0F);
        buf[tail + i * 2 + 1] = 0x80 | ((b >> 4) & 0x0F);
    }
    buf
}

fn extract_ts(data: &[u8]) -> Option<u64> {
    let pos = data.windows(4).position(|w| w == b"TDB!")?;
    if pos + 28 > data.len() {
        return None;
    }
    let mut ts_b = [0u8; 8];
    for i in 0..8 {
        ts_b[i] = (data[pos + 12 + i * 2] & 0x0F) | ((data[pos + 12 + i * 2 + 1] & 0x0F) << 4);
    }
    Some(u64::from_le_bytes(ts_b))
}

fn run_scenario(
    name: &str,
    duration_ms: u64,
    fps: u64,
    use_abr: bool,
    with_file_bytes: usize,
    with_audio: bool,
    with_input_hz: u64,
    profile: LinkProfile,
) {
    let (h_conn_tx, h_conn_rx) = mpsc::channel::<()>();
    let (c_conn_tx, c_conn_rx) = mpsc::channel::<()>();
    let start_gate = Arc::new(AtomicBool::new(false));

    let v_lats: Arc<Mutex<Vec<f64>>> = Arc::new(Mutex::new(Vec::with_capacity(2048)));
    let in_lats: Arc<Mutex<Vec<f64>>> = Arc::new(Mutex::new(Vec::with_capacity(2048)));
    let audio_gaps: Arc<Mutex<Vec<f64>>> = Arc::new(Mutex::new(Vec::new()));
    let audio_rx_cnt = Arc::new(AtomicU64::new(0));
    let last_audio_ns = Arc::new(AtomicU64::new(0));
    let rx_bytes = Arc::new(AtomicU64::new(0));
    let rx_frames = Arc::new(AtomicU64::new(0));
    let cur_target_bps = Arc::new(AtomicU64::new(24_000_000));
    let abr_updates = Arc::new(AtomicU64::new(0));
    let file_done_ms = Arc::new(AtomicU64::new(0));
    let file_t0_ns = Arc::new(AtomicU64::new(0));

    let v_lats_cb = v_lats.clone();
    let rx_b_cb = rx_bytes.clone();
    let rx_f_cb = rx_frames.clone();
    let in_lats_cb = in_lats.clone();
    let target_cb = cur_target_bps.clone();
    let abr_cb = abr_updates.clone();
    let ag_cb = audio_gaps.clone();
    let ac_cb = audio_rx_cnt.clone();
    let la_cb = last_audio_ns.clone();
    let fd_cb = file_done_ms.clone();
    let ft0_cb = file_t0_ns.clone();

    let host = TailDeskEngine::new(EngineCallbacks {
        on_state: Some(Arc::new(move |s, _| {
            if s == "connected" {
                let _ = h_conn_tx.send(());
            }
        })),
        on_input_json: Some(Arc::new(move |j| {
            if let Some(pos) = j.find("\"t\":") {
                let rest = &j[pos + 4..];
                let end = rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len());
                if let Ok(t0) = rest[..end].parse::<u64>() {
                    let lat = now_ns().saturating_sub(t0) as f64 / 1_000_000.0;
                    in_lats_cb.lock().unwrap().push(lat);
                }
            }
        })),
        on_bitrate_update: Some(Arc::new(move |u| {
            abr_cb.fetch_add(1, Ordering::Relaxed);
            if use_abr {
                target_cb.store((u.target_bitrate_mbps * 1_000_000.0) as u64, Ordering::Relaxed);
            }
        })),
        ..Default::default()
    });

    let client = TailDeskEngine::new(EngineCallbacks {
        on_state: Some(Arc::new(move |s, _| {
            if s == "connected" {
                let _ = c_conn_tx.send(());
            }
        })),
        on_video_frame: Some(Arc::new(move |data, _, _| {
            let t = now_ns();
            if let Some(send_ns) = extract_ts(data) {
                v_lats_cb.lock().unwrap().push(t.saturating_sub(send_ns) as f64 / 1_000_000.0);
            }
            rx_b_cb.fetch_add(data.len() as u64, Ordering::Relaxed);
            rx_f_cb.fetch_add(1, Ordering::Relaxed);
        })),
        on_audio_frame: Some(Arc::new(move |_| {
            let t = now_ns();
            ac_cb.fetch_add(1, Ordering::Relaxed);
            let prev = la_cb.swap(t, Ordering::Relaxed);
            if prev > 0 {
                ag_cb.lock().unwrap().push(t.saturating_sub(prev) as f64 / 1_000_000.0);
            }
        })),
        on_file_event: Some(Arc::new(move |ev| {
            let j = serde_json::to_string(ev).unwrap_or_default();
            if j.contains("\"completed\"") && j.contains("\"recv\"") {
                let t0 = ft0_cb.load(Ordering::Relaxed);
                if t0 > 0 {
                    fd_cb.store(now_ns().saturating_sub(t0) / 1_000_000, Ordering::Relaxed);
                }
            }
        })),
        ..Default::default()
    });

    let tmp_dir = std::env::temp_dir().join(format!("td_rw_{}", now_ns()));
    std::fs::create_dir_all(&tmp_dir).ok();
    client.set_download_dir(tmp_dir.clone());

    let mut q = QualityConfig::default();
    q.wifi_pacing = true;
    q.min_bitrate_mbps = 4.0;
    q.max_bitrate_mbps = 36.0;
    q.target_fps = fps as u32;
    host.set_quality(q.clone());
    client.set_quality(q);

    let real_port = host.start_host("127.0.0.1", 0, "").expect("start host");
    let emu = start_link_emulator(real_port, profile, start_gate.clone());
    client.connect_client("127.0.0.1", emu.sig_port, "").expect("connect via emulator");

    h_conn_rx.recv_timeout(Duration::from_secs(5)).expect("host connected");
    c_conn_rx.recv_timeout(Duration::from_secs(5)).expect("client connected");
    thread::sleep(Duration::from_millis(200));

    // Warm up
    for i in 0..8u32 {
        let f = build_frame(i, if i == 0 { 160_000 } else { 30_000 }, i == 0, now_ns());
        host.send_hevc_frame(&f, i as u64 * 16_666, i == 0);
        thread::sleep(Duration::from_millis(16));
    }
    thread::sleep(Duration::from_millis(100));
    v_lats.lock().unwrap().clear();
    in_lats.lock().unwrap().clear();
    audio_gaps.lock().unwrap().clear();
    audio_rx_cnt.store(0, Ordering::Relaxed);
    last_audio_ns.store(0, Ordering::Relaxed);
    rx_bytes.store(0, Ordering::Relaxed);
    rx_frames.store(0, Ordering::Relaxed);

    start_gate.store(true, Ordering::Relaxed);
    let stop_gen = Arc::new(AtomicBool::new(false));

    // Spawn input probe thread
    let in_handle = if with_input_hz > 0 {
        let sg = stop_gen.clone();
        let c_ptr = &client as *const TailDeskEngine as usize;
        // Safe: join before client drops
        Some(thread::spawn(move || {
            let cli = unsafe { &*(c_ptr as *const TailDeskEngine) };
            let iv = Duration::from_secs_f64(1.0 / with_input_hz as f64);
            while !sg.load(Ordering::Relaxed) {
                let t0 = now_ns();
                cli.send_input_json(&format!(r#"{{"type":"m","t":{t0}}}"#));
                thread::sleep(iv);
            }
        }))
    } else {
        None
    };

    // Spawn audio sender thread (50Hz, 20ms stereo PCM frames = 1920 bytes or compact)
    let mut audio_sent = 0u64;
    let audio_cnt = Arc::new(AtomicU64::new(0));
    let audio_handle = if with_audio {
        let sg = stop_gen.clone();
        let ac = audio_cnt.clone();
        let h_ptr = &host as *const TailDeskEngine as usize;
        Some(thread::spawn(move || {
            let hst = unsafe { &*(h_ptr as *const TailDeskEngine) };
            let pkt = vec![0x11u8; 960];
            while !sg.load(Ordering::Relaxed) {
                hst.send_audio(&pkt);
                ac.fetch_add(1, Ordering::Relaxed);
                thread::sleep(Duration::from_millis(20));
            }
        }))
    } else {
        None
    };

    // Optional concurrent file transfer
    if with_file_bytes > 0 {
        let fpath = tmp_dir.join("bench_4mb.bin");
        let fdata = vec![0xABu8; with_file_bytes];
        std::fs::write(&fpath, &fdata).unwrap();
        file_t0_ns.store(now_ns(), Ordering::Relaxed);
        host.send_file(fpath);
    }

    let t_start = Instant::now();
    let frame_iv = Duration::from_secs_f64(1.0 / fps as f64);
    let mut sent_frames = 0u64;
    let mut i = 0u64;
    while t_start.elapsed() < Duration::from_millis(duration_ms) {
        let fs = Instant::now();
        let is_kf = i % (fps * 2) == 0;
        let bps = cur_target_bps.load(Ordering::Relaxed) as f64;
        let avg_p_bytes = ((bps / 8.0) / fps as f64).clamp(6_000.0, 90_000.0) as usize;
        let sz = if is_kf { (avg_p_bytes * 4).clamp(60_000, 260_000) } else { avg_p_bytes };
        let data = build_frame(i as u32, sz, is_kf, now_ns());
        host.send_hevc_frame(&data, (i + 10) * (1_000_000 / fps), is_kf);
        sent_frames += 1;
        i += 1;
        let el = fs.elapsed();
        if el < frame_iv {
            thread::sleep(frame_iv - el);
        }
    }

    stop_gen.store(true, Ordering::Relaxed);
    if let Some(h) = in_handle {
        h.join().ok();
    }
    if let Some(h) = audio_handle {
        audio_sent = audio_cnt.load(Ordering::Relaxed);
        h.join().ok();
    }
    thread::sleep(Duration::from_millis(400));

    let mut vl = v_lats.lock().unwrap().clone();
    vl.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let mut il = in_lats.lock().unwrap().clone();
    il.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let ag = audio_gaps.lock().unwrap().clone();
    let max_ag = ag.iter().cloned().fold(0.0f64, f64::max);

    let rf = rx_frames.load(Ordering::Relaxed);
    let rb = rx_bytes.load(Ordering::Relaxed);
    let goodput = (rb as f64 * 8.0) / ((duration_ms as f64 / 1000.0) * 1_000_000.0);
    let drop_pct = (1.0 - rf as f64 / sent_frames.max(1) as f64) * 100.0;
    let q_drop = emu.stats.drop_q_pkts.load(Ordering::Relaxed);
    let l_drop = emu.stats.drop_loss_pkts.load(Ordering::Relaxed);
    let final_target = cur_target_bps.load(Ordering::Relaxed) as f64 / 1_000_000.0;
    let a_rx = audio_rx_cnt.load(Ordering::Relaxed);
    let f_ms = file_done_ms.load(Ordering::Relaxed);

    println!(
        "{:<26} | rx={:3}/{:3} ({:4.1}% drop) | p50={:6.1} p95={:6.1} p99={:6.1}ms | {:.1}Mbps (abr={:.1}M/{}u) | qDrop={} lDrop={} | in_p50={:5.1} p99={:5.1} max={:5.1}ms{}{}",
        name,
        rf,
        sent_frames,
        drop_pct,
        pct(&vl, 0.50),
        pct(&vl, 0.95),
        pct(&vl, 0.99),
        goodput,
        final_target,
        abr_updates.load(Ordering::Relaxed),
        q_drop,
        l_drop,
        pct(&il, 0.50),
        pct(&il, 0.99),
        il.last().copied().unwrap_or(0.0),
        if with_audio { format!(" | aud={}/{} maxGap={:.0}ms", a_rx, audio_sent, max_ag) } else { String::new() },
        if with_file_bytes > 0 {
            if f_ms > 0 {
                format!(" | file={:.1}Mbps ({}ms)", (with_file_bytes as f64 * 8.0) / (f_ms as f64 / 1000.0) / 1e6, f_ms)
            } else {
                " | file=INCOMPLETE".to_string()
            }
        } else {
            String::new()
        },
    );

    client.disconnect();
    host.stop_host();
    drop(emu);
    std::fs::remove_dir_all(&tmp_dir).ok();
    thread::sleep(Duration::from_millis(80));
}

fn main() {
    println!("=== Real-World Link Emulator Benchmark: Rust str0m 0.26.0 WebRTC ===");

    // 1. Router Bufferbloat + Bandwidth Drop (40M -> 12M -> 35M, 2 MB deep queue)
    run_scenario("1_bufferbloat_40_12_35M", 9000, 60, true, 0, false, 50, LinkProfile {
        rate_schedule: vec![(0, 40.0), (2500, 12.0), (6000, 35.0)],
        queue_bytes: 2 * 1024 * 1024,
        one_way_ms: 4,
        loss_pct: 0.0,
        burst_every_pkts: 0,
        burst_len: 0,
        stall: None,
        competing_flow: None,
    });

    // 2. Shallow Tail-Drop Queue + Competing 15 Mbps Bulk Flow on 30 Mbps link
    run_scenario("2_competing_15M_on_30M", 8000, 60, true, 0, false, 50, LinkProfile {
        rate_schedule: vec![(0, 30.0)],
        queue_bytes: 180 * 1024,
        one_way_ms: 4,
        loss_pct: 0.0,
        burst_every_pkts: 0,
        burst_len: 0,
        stall: None,
        competing_flow: Some((2000, 6000, 15.0)),
    });

    // 3. Cross-City WAN: 60ms RTT + 1.5% random loss
    run_scenario("3_wan_60msRTT_1.5pct", 7000, 60, true, 0, false, 50, LinkProfile {
        rate_schedule: vec![(0, 35.0)],
        queue_bytes: 512 * 1024,
        one_way_ms: 30,
        loss_pct: 1.5,
        burst_every_pkts: 0,
        burst_len: 0,
        stall: None,
        competing_flow: None,
    });

    // 4. Cross-City High-RTT WAN: 120ms RTT + 1.5% random loss
    run_scenario("4_wan_120msRTT_1.5pct", 7000, 60, true, 0, false, 50, LinkProfile {
        rate_schedule: vec![(0, 35.0)],
        queue_bytes: 512 * 1024,
        one_way_ms: 60,
        loss_pct: 1.5,
        burst_every_pkts: 0,
        burst_len: 0,
        stall: None,
        competing_flow: None,
    });

    // 5. Concurrent 4 MB File Transfer + 60fps Video + 100Hz Input on 28 Mbps link
    run_scenario("5_file4MB+video+input_28M", 7000, 60, true, 4 * 1024 * 1024, false, 100, LinkProfile {
        rate_schedule: vec![(0, 28.0)],
        queue_bytes: 400 * 1024,
        one_way_ms: 5,
        loss_pct: 0.2,
        burst_every_pkts: 0,
        burst_len: 0,
        stall: None,
        competing_flow: None,
    });

    // 6. Real AX6000 5GHz Wi-Fi Soak: 32 Mbps ceiling, 98ms stall/1.5s, 4-pkt burst/250 pkts, audio + input
    run_scenario("6_wifi_ax6000_soak_12s", 12000, 60, true, 0, true, 50, LinkProfile {
        rate_schedule: vec![(0, 32.0)],
        queue_bytes: 300 * 1024,
        one_way_ms: 4,
        loss_pct: 0.5,
        burst_every_pkts: 250,
        burst_len: 4,
        stall: Some((1500, 98)),
        competing_flow: None,
    });
}
