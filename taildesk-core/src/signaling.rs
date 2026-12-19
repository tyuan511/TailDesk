use crate::models::{AnswerResponse, DisplayInfo, HealthResponse, OfferRequest};
use crate::store::local_hostname;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub type OfferHandler = Arc<dyn Fn(OfferRequest, Option<std::net::IpAddr>) -> AnswerResponse + Send + Sync + 'static>;

pub struct SignalingServer {
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    pub port: u16,
}

impl SignalingServer {
    pub fn start(
        bind_addr: &str,
        port: u16,
        pin_required: bool,
        device_id: Arc<Mutex<String>>,
        trusted_ids: Arc<Mutex<Vec<String>>>,
        displays: Arc<Mutex<Vec<DisplayInfo>>>,
        on_offer: OfferHandler,
    ) -> Result<Self, String> {
        let listener = TcpListener::bind((bind_addr, port))
            .map_err(|e| format!("bind signaling {bind_addr}:{port} failed: {e}"))?;
        let actual_port = listener
            .local_addr()
            .map_err(|e| format!("local_addr failed: {e}"))?
            .port();
        listener
            .set_nonblocking(true)
            .map_err(|e| format!("set_nonblocking failed: {e}"))?;

        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = stop.clone();

        let handle = thread::Builder::new()
            .name("taildesk-signaling".into())
            .spawn(move || {
                while !stop_bg.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((stream, _addr)) => {
                            let disp = displays.clone();
                            let dev_id = device_id.clone();
                            let trusted = trusted_ids.clone();
                            let handler = on_offer.clone();
                            thread::spawn(move || {
                                handle_http(stream, pin_required, dev_id, trusted, disp, handler);
                            });
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(25));
                        }
                        Err(_) => {
                            thread::sleep(Duration::from_millis(50));
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn signaling thread failed: {e}"))?;

        Ok(Self {
            stop,
            handle: Some(handle),
            port: actual_port,
        })
    }

    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

impl Drop for SignalingServer {
    fn drop(&mut self) {
        self.stop();
    }
}

fn handle_http(
    mut stream: TcpStream,
    pin_required: bool,
    device_id: Arc<Mutex<String>>,
    trusted_ids: Arc<Mutex<Vec<String>>>,
    displays: Arc<Mutex<Vec<DisplayInfo>>>,
    on_offer: OfferHandler,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let Some((method, path, query, body)) = read_http_request(&mut stream) else {
        return;
    };

    match (method.as_str(), path.as_str()) {
        ("GET", "/health") => {
            let cid = query_param(&query, "client_id").unwrap_or_default();
            let is_trusted = !cid.is_empty()
                && trusted_ids
                    .lock()
                    .map(|list| list.iter().any(|id| id == &cid))
                    .unwrap_or(false);
            let resp = HealthResponse {
                ok: true,
                name: local_hostname(),
                version: env!("CARGO_PKG_VERSION").to_string(),
                arch: std::env::consts::ARCH.to_string(),
                displays: displays.lock().map(|d| d.clone()).unwrap_or_default(),
                pin_required: pin_required && !is_trusted,
                device_id: device_id.lock().map(|s| s.clone()).unwrap_or_default(),
            };
            let json = serde_json::to_string(&resp).unwrap_or_else(|_| "{}".into());
            write_http_json(&mut stream, 200, "OK", &json);
        }
        ("POST", "/offer") => {
            let req: OfferRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    let err = AnswerResponse {
                        ok: false,
                        answer_sdp: String::new(),
                        error: Some(format!("invalid JSON: {e}")),
                    };
                    let json = serde_json::to_string(&err).unwrap_or_else(|_| "{}".into());
                    write_http_json(&mut stream, 400, "Bad Request", &json);
                    return;
                }
            };
            let local_ip = stream.local_addr().ok().map(|a| a.ip()).filter(|ip| !ip.is_unspecified());
            let ans = on_offer(req, local_ip);
            let status = if ans.ok {
                (200, "OK")
            } else {
                (403, "Forbidden")
            };
            let json = serde_json::to_string(&ans).unwrap_or_else(|_| "{}".into());
            write_http_json(&mut stream, status.0, status.1, &json);
        }
        _ => {
            write_http_json(&mut stream, 404, "Not Found", r#"{"ok":false,"error":"not found"}"#);
        }
    }
}

fn read_http_request(stream: &mut TcpStream) -> Option<(String, String, String, Vec<u8>)> {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_bytes(&buf, b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 256 * 1024 {
            return None;
        }
    }

    let head = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut lines = head.lines();
    let req_line = lines.next()?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next()?.to_string();
    let raw_target = parts.next()?;
    let (path, query) = match raw_target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (raw_target.to_string(), String::new()),
    };

    let mut content_len = 0usize;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_len = v.trim().parse().unwrap_or(0);
            }
        }
    }
    if content_len > 2 * 1024 * 1024 {
        return None;
    }

    let mut body = buf[header_end..].to_vec();
    while body.len() < content_len {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);
    Some((method, path, query, body))
}

fn query_param(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(v.to_string());
            }
        }
    }
    None
}

fn write_http_json(stream: &mut TcpStream, code: u16, reason: &str, body: &str) {
    let resp = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

pub fn post_offer(host: &str, port: u16, req: &OfferRequest) -> Result<AnswerResponse, String> {
    let addr = format!("{host}:{port}")
        .to_socket_addrs()
        .map_err(|e| format!("resolve {host}:{port} failed: {e}"))?
        .next()
        .ok_or_else(|| format!("cannot resolve {host}:{port}"))?;

    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(5))
        .map_err(|e| format!("connect {host}:{port} failed: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(8)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let body = serde_json::to_string(req).map_err(|e| format!("encode offer failed: {e}"))?;
    let http = format!(
        "POST /offer HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream
        .write_all(http.as_bytes())
        .map_err(|e| format!("send offer failed: {e}"))?;
    stream.flush().ok();

    let mut raw = Vec::new();
    stream
        .read_to_end(&mut raw)
        .map_err(|e| format!("read answer failed: {e}"))?;
    let Some(pos) = find_bytes(&raw, b"\r\n\r\n") else {
        return Err("invalid HTTP answer".to_string());
    };
    let ans: AnswerResponse =
        serde_json::from_slice(&raw[pos + 4..]).map_err(|e| format!("parse answer failed: {e}"))?;
    Ok(ans)
}

pub fn get_health_for_client(host: &str, port: u16, client_id: &str) -> Result<HealthResponse, String> {
    let addr = format!("{host}:{port}")
        .to_socket_addrs()
        .map_err(|e| format!("resolve {host}:{port} failed: {e}"))?
        .next()
        .ok_or_else(|| format!("cannot resolve {host}:{port}"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(1))
        .map_err(|e| format!("connect failed: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(1200)));
    let path = if client_id.is_empty() {
        "/health".to_string()
    } else {
        format!("/health?client_id={client_id}")
    };
    let http = format!(
        "GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(http.as_bytes()).map_err(|e| e.to_string())?;
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).map_err(|e| e.to_string())?;
    let pos = find_bytes(&raw, b"\r\n\r\n").ok_or_else(|| "bad HTTP response".to_string())?;
    serde_json::from_slice(&raw[pos + 4..]).map_err(|e| e.to_string())
}

pub fn get_health(host: &str, port: u16) -> Result<HealthResponse, String> {
    get_health_for_client(host, port, "")
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}
