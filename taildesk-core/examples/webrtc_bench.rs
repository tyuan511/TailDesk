use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use taildesk_core::models::QualityConfig;
use taildesk_core::rtc_engine::{EngineCallbacks, TailDeskEngine};

fn now_ns() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos() as u64
}

fn cpu_time_ms() -> f64 {
    unsafe {
        let mut u: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut u);
        let user = u.ru_utime.tv_sec as f64 * 1000.0 + u.ru_utime.tv_usec as f64 / 1000.0;
        let sys = u.ru_stime.tv_sec as f64 * 1000.0 + u.ru_stime.tv_usec as f64 / 1000.0;
        user + sys
    }
}

fn build_hevc_frame(seq: u32, payload_bytes: usize, is_keyframe: bool, send_ns: u64) -> Vec<u8> {
    let mut buf = Vec::with_capacity(payload_bytes + 64);
    if is_keyframe {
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

fn extract_meta(data: &[u8]) -> Option<(u32, u64)> {
    let pos = data.windows(4).position(|w| w == b"TDB!")?;
    if pos + 28 > data.len() {
        return None;
    }
    let mut seq_b = [0u8; 4];
    for i in 0..4 {
        let lo = data[pos + 4 + i * 2] & 0x0F;
        let hi = data[pos + 4 + i * 2 + 1] & 0x0F;
        seq_b[i] = lo | (hi << 4);
    }
    let mut ts_b = [0u8; 8];
    for i in 0..8 {
        let lo = data[pos + 12 + i * 2] & 0x0F;
        let hi = data[pos + 12 + i * 2 + 1] & 0x0F;
        ts_b[i] = lo | (hi << 4);
    }
    Some((u32::from_le_bytes(seq_b), u64::from_le_bytes(ts_b)))
}

fn pct(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_workload(
    label: &str,
    frames: usize,
    fps: u64,
    idr_every: usize,
    idr_bytes: usize,
    p_bytes: usize,
    wifi_pacing: bool,
) {
    let (host_conn_tx, host_conn_rx) = mpsc::channel::<()>();
    let (client_conn_tx, client_conn_rx) = mpsc::channel::<()>();
    let (host_in_tx, host_in_rx) = mpsc::channel::<u64>();

    let lats: Arc<Mutex<Vec<f64>>> = Arc::new(Mutex::new(Vec::with_capacity(frames)));
    let rx_bytes = Arc::new(AtomicU64::new(0));
    let rx_frames = Arc::new(AtomicU64::new(0));
    let last_rx_ns = Arc::new(AtomicU64::new(0));
    let lats_cb = lats.clone();
    let rx_bytes_cb = rx_bytes.clone();
    let rx_frames_cb = rx_frames.clone();
    let last_rx_cb = last_rx_ns.clone();

    let host = TailDeskEngine::new(EngineCallbacks {
        on_state: Some(Arc::new(move |s, _| {
            if s == "connected" {
                let _ = host_conn_tx.send(());
            }
        })),
        on_input_json: Some(Arc::new(move |j| {
            if j.contains("bench_ping") {
                let _ = host_in_tx.send(now_ns());
            }
        })),
        ..Default::default()
    });
    let client = TailDeskEngine::new(EngineCallbacks {
        on_state: Some(Arc::new(move |s, _| {
            if s == "connected" {
                let _ = client_conn_tx.send(());
            }
        })),
        on_video_frame: Some(Arc::new(move |data, _, _| {
            let t = now_ns();
            if let Some((_seq, send_ns)) = extract_meta(data) {
                let lat_ms = t.saturating_sub(send_ns) as f64 / 1_000_000.0;
                lats_cb.lock().unwrap().push(lat_ms);
            }
            rx_bytes_cb.fetch_add(data.len() as u64, Ordering::Relaxed);
            rx_frames_cb.fetch_add(1, Ordering::Relaxed);
            last_rx_cb.store(t, Ordering::Relaxed);
        })),
        ..Default::default()
    });

    let mut q = QualityConfig::default();
    q.wifi_pacing = wifi_pacing;
    q.max_bitrate_mbps = 100.0;
    q.min_bitrate_mbps = 4.0;
    q.target_fps = if fps == 0 { 120 } else { fps as u32 };
    host.set_quality(q.clone());
    client.set_quality(q);

    let port = host.start_host("127.0.0.1", 0, "").expect("start host");
    client.connect_client("127.0.0.1", port, "").expect("connect client");

    host_conn_rx.recv_timeout(Duration::from_secs(5)).expect("host connected");
    client_conn_rx.recv_timeout(Duration::from_secs(5)).expect("client connected");
    thread::sleep(Duration::from_millis(250));

    // Warm up
    for i in 0..10u32 {
        let f = build_hevc_frame(i, p_bytes, i == 0, now_ns());
        host.send_hevc_frame(&f, i as u64 * 16_666, i == 0);
        thread::sleep(Duration::from_millis(8));
    }
    thread::sleep(Duration::from_millis(120));
    lats.lock().unwrap().clear();
    rx_bytes.store(0, Ordering::Relaxed);
    rx_frames.store(0, Ordering::Relaxed);

    let cpu0 = cpu_time_ms();
    let wall0_ns = now_ns();
    let wall0 = Instant::now();
    let mut sent_bytes: u64 = 0;
    let mut sent_pkts_est: u64 = 0;
    let interval = if fps > 0 {
        Duration::from_secs_f64(1.0 / fps as f64)
    } else {
        Duration::ZERO
    };

    for i in 0..frames {
        let is_kf = idr_every > 0 && i % idr_every == 0;
        let sz = if is_kf { idr_bytes } else { p_bytes };
        let frame_start = Instant::now();
        let data = build_hevc_frame(i as u32, sz, is_kf, now_ns());
        sent_bytes += data.len() as u64;
        sent_pkts_est += (data.len() as u64 + 1139) / 1140;
        host.send_hevc_frame(
            &data,
            (i as u64 + 10) * if fps > 0 { 1_000_000 / fps } else { 8_333 },
            is_kf,
        );
        if !interval.is_zero() {
            let elapsed = frame_start.elapsed();
            if elapsed < interval {
                thread::sleep(interval - elapsed);
            }
        }
    }

    let send_wall_ms = wall0.elapsed().as_secs_f64() * 1000.0;
    thread::sleep(Duration::from_millis(350));
    let cpu_ms = cpu_time_ms() - cpu0;

    let mut v = lats.lock().unwrap().clone();
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let rx_f = rx_frames.load(Ordering::Relaxed);
    let rx_b = rx_bytes.load(Ordering::Relaxed);
    let end_ns = last_rx_ns.load(Ordering::Relaxed);
    let eff_ms = if end_ns > wall0_ns {
        (end_ns - wall0_ns) as f64 / 1_000_000.0
    } else {
        send_wall_ms.max(1.0)
    };
    let goodput_mbps = (rx_b as f64 * 8.0) / ((eff_ms / 1000.0) * 1_000_000.0);
    // IP(20)+UDP(8)+RTP(12)+ext(12)+SRTP(10)+FU-A(3) ≈ 65 B/packet
    let overhead_pct = ((sent_pkts_est * 65) as f64 / sent_bytes.max(1) as f64) * 100.0;

    // Input channel one-way latency probe
    let mut input_lats = Vec::with_capacity(100);
    for _ in 0..100 {
        let t0 = now_ns();
        client.send_input_json(r#"{"type":"bench_ping"}"#);
        if let Ok(t1) = host_in_rx.recv_timeout(Duration::from_millis(200)) {
            input_lats.push(t1.saturating_sub(t0) as f64 / 1_000_000.0);
        }
    }
    input_lats.sort_by(|a, b| a.partial_cmp(b).unwrap());

    println!(
        "{:<24} | rx={:3}/{:3} ({:4.1}% drop) | p50={:5.2}ms p95={:5.2}ms p99={:5.2}ms max={:5.2}ms | cpu/f={:5.3}ms ({:5.1}%) | goodput={:6.1} Mbps | ovh~{:4.2}% | in_p50={:5.2}ms p99={:5.2}ms",
        label,
        rx_f,
        frames,
        (1.0 - rx_f as f64 / frames as f64) * 100.0,
        pct(&v, 0.50),
        pct(&v, 0.95),
        pct(&v, 0.99),
        v.last().copied().unwrap_or(0.0),
        cpu_ms / rx_f.max(1) as f64,
        (cpu_ms / send_wall_ms.max(1.0)) * 100.0,
        goodput_mbps,
        overhead_pct,
        pct(&input_lats, 0.50),
        pct(&input_lats, 0.99),
    );

    client.disconnect();
    host.stop_host();
    thread::sleep(Duration::from_millis(60));
}

fn main() {
    println!("=== TailDesk Baseline: Rust str0m 0.26.0 WebRTC (DTLS-SRTP + ICE + SCTP) ===");
    run_workload("A_60fps_desktop_nopace", 300, 60, 60, 220_000, 35_000, false);
    run_workload("A_60fps_desktop_paced",  300, 60, 60, 220_000, 35_000, true);
    run_workload("B_120fps_motion_nopace", 300, 120, 60, 260_000, 65_000, false);
    run_workload("C_burst_200x64KB_raw",   200, 0,   0,  64_000,  64_000, false);
}
