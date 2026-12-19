use crate::models::{ControlMsg, FileEvent};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;

pub const FILE_CHUNK_MAGIC: [u8; 2] = *b"TD";
pub const FILE_CHUNK_HEADER_LEN: usize = 2 + 8 + 4 + 4;
pub const FILE_CHUNK_SIZE: usize = 48 * 1024; // Fits comfortably inside SCTP max message size (64KB)

/// Encodes one binary file chunk packet for the `"files"` WebRTC DataChannel.
pub fn encode_file_chunk(transfer_id: u64, chunk_index: u32, payload: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(FILE_CHUNK_HEADER_LEN + payload.len());
    buf.extend_from_slice(&FILE_CHUNK_MAGIC);
    buf.extend_from_slice(&transfer_id.to_be_bytes());
    buf.extend_from_slice(&chunk_index.to_be_bytes());
    buf.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    buf.extend_from_slice(payload);
    buf
}

/// Decodes one binary file chunk packet.
pub fn decode_file_chunk(data: &[u8]) -> Option<(u64, u32, &[u8])> {
    if data.len() < FILE_CHUNK_HEADER_LEN || data[0..2] != FILE_CHUNK_MAGIC {
        return None;
    }
    let transfer_id = u64::from_be_bytes(data[2..10].try_into().ok()?);
    let chunk_index = u32::from_be_bytes(data[10..14].try_into().ok()?);
    let payload_len = u32::from_be_bytes(data[14..18].try_into().ok()?) as usize;
    if data.len() < FILE_CHUNK_HEADER_LEN + payload_len {
        return None;
    }
    Some((
        transfer_id,
        chunk_index,
        &data[FILE_CHUNK_HEADER_LEN..FILE_CHUNK_HEADER_LEN + payload_len],
    ))
}

pub struct OutgoingFile {
    pub transfer_id: u64,
    pub file_name: String,
    pub total_bytes: u64,
    pub sent_bytes: u64,
    pub next_chunk_index: u32,
    pub sha256_hex: String,
    pub started_at: Instant,
    file: File,
    done: bool,
    last_progress_at: Instant,
}

impl OutgoingFile {
    pub fn open(transfer_id: u64, path: &Path) -> Result<Self, String> {
        let meta = fs::metadata(path).map_err(|e| format!("stat failed: {e}"))?;
        if !meta.is_file() {
            return Err("只能传输普通文件".to_string());
        }
        let file_name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("file.bin")
            .to_string();

        // Compute SHA-256 upfront so receiver verifies integrity atomically.
        let mut f_hash = File::open(path).map_err(|e| format!("open failed: {e}"))?;
        let mut hasher = Sha256::new();
        let mut buf = vec![0u8; 128 * 1024];
        loop {
            let n = f_hash.read(&mut buf).map_err(|e| format!("read failed: {e}"))?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        let sha256_hex = hex::encode(hasher.finalize());
        let file = File::open(path).map_err(|e| format!("re-open failed: {e}"))?;
        let now = Instant::now();

        Ok(Self {
            transfer_id,
            file_name,
            total_bytes: meta.len(),
            sent_bytes: 0,
            next_chunk_index: 0,
            sha256_hex,
            started_at: now,
            file,
            done: false,
            last_progress_at: now,
        })
    }

    pub fn offer_msg(&self) -> ControlMsg {
        ControlMsg::FileOffer {
            transfer_id: self.transfer_id,
            file_name: self.file_name.clone(),
            file_size: self.total_bytes,
            sha256: self.sha256_hex.clone(),
        }
    }

    pub fn next_packet(&mut self) -> Result<Option<(Vec<u8>, Option<FileEvent>)>, String> {
        if self.done {
            return Ok(None);
        }
        let mut buf = vec![0u8; FILE_CHUNK_SIZE];
        let n = self.file.read(&mut buf).map_err(|e| format!("read chunk failed: {e}"))?;
        if n == 0 {
            self.done = true;
            return Ok(None);
        }
        let idx = self.next_chunk_index;
        self.next_chunk_index += 1;
        self.sent_bytes += n as u64;
        let pkt = encode_file_chunk(self.transfer_id, idx, &buf[..n]);
        let now = Instant::now();
        let mut evt = None;
        if self.sent_bytes >= self.total_bytes || now.duration_since(self.last_progress_at).as_millis() >= 120 {
            self.last_progress_at = now;
            let dt = now.duration_since(self.started_at).as_secs_f64().max(0.001);
            let mbps = (self.sent_bytes as f64 * 8.0) / dt / 1_000_000.0;
            evt = Some(FileEvent::Progress {
                transfer_id: self.transfer_id,
                direction: "send".to_string(),
                file_name: self.file_name.clone(),
                transferred_bytes: self.sent_bytes,
                total_bytes: self.total_bytes,
                speed_mbps: (mbps * 100.0).round() / 100.0,
            });
        }
        if self.sent_bytes >= self.total_bytes {
            self.done = true;
        }
        Ok(Some((pkt, evt)))
    }

    pub fn is_done(&self) -> bool {
        self.done
    }
}

struct IncomingEntry {
    file_name: String,
    expected_size: u64,
    expected_sha256: String,
    received_bytes: u64,
    target_path: PathBuf,
    tmp_path: PathBuf,
    file: File,
    hasher: Sha256,
    started_at: Instant,
    last_progress_at: Instant,
}

pub struct IncomingFiles {
    download_dir: PathBuf,
    entries: HashMap<u64, IncomingEntry>,
}

impl IncomingFiles {
    pub fn new(download_dir: PathBuf) -> Self {
        Self {
            download_dir,
            entries: HashMap::new(),
        }
    }

    pub fn set_download_dir(&mut self, dir: PathBuf) {
        self.download_dir = dir;
    }

    pub fn cancel(&mut self, transfer_id: u64) -> Option<FileEvent> {
        let entry = self.entries.remove(&transfer_id)?;
        drop(entry.file);
        let _ = fs::remove_file(&entry.tmp_path);
        Some(FileEvent::Completed {
            transfer_id,
            direction: "receive".to_string(),
            file_name: entry.file_name,
            total_bytes: entry.expected_size,
            saved_path: None,
            verified: false,
            error: Some("已取消".to_string()),
        })
    }

    pub fn register_offer(
        &mut self,
        transfer_id: u64,
        file_name: String,
        file_size: u64,
        sha256: String,
    ) -> Result<Option<FileEvent>, String> {
        fs::create_dir_all(&self.download_dir)
            .map_err(|e| format!("create download dir failed: {e}"))?;
        let safe_name = sanitize_file_name(&file_name);
        let target_path = unique_path(&self.download_dir, &safe_name);
        let tmp_path = target_path.with_extension(format!(
            "{}.taildesk.part",
            target_path
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("bin")
        ));
        let file = File::create(&tmp_path).map_err(|e| format!("create part file failed: {e}"))?;
        let now = Instant::now();
        self.entries.insert(
            transfer_id,
            IncomingEntry {
                file_name: safe_name.clone(),
                expected_size: file_size,
                expected_sha256: sha256,
                received_bytes: 0,
                target_path,
                tmp_path,
                file,
                hasher: Sha256::new(),
                started_at: now,
                last_progress_at: now,
            },
        );
        // Zero-byte file completes immediately.
        if file_size == 0 {
            let (evt, _) = self.finish(transfer_id)?;
            return Ok(Some(evt));
        }
        Ok(None)
    }

    pub fn write_chunk(
        &mut self,
        transfer_id: u64,
        _chunk_index: u32,
        payload: &[u8],
    ) -> Result<(Option<FileEvent>, Option<ControlMsg>), String> {
        let Some(entry) = self.entries.get_mut(&transfer_id) else {
            return Ok((None, None));
        };
        entry
            .file
            .write_all(payload)
            .map_err(|e| format!("write chunk failed: {e}"))?;
        entry.hasher.update(payload);
        entry.received_bytes += payload.len() as u64;

        if entry.received_bytes >= entry.expected_size {
            let (evt, ack) = self.finish(transfer_id)?;
            return Ok((Some(evt), Some(ack)));
        }

        let now = Instant::now();
        if now.duration_since(entry.last_progress_at).as_millis() >= 120 {
            entry.last_progress_at = now;
            let dt = now.duration_since(entry.started_at).as_secs_f64().max(0.001);
            let mbps = (entry.received_bytes as f64 * 8.0) / dt / 1_000_000.0;
            return Ok((
                Some(FileEvent::Progress {
                    transfer_id,
                    direction: "receive".to_string(),
                    file_name: entry.file_name.clone(),
                    transferred_bytes: entry.received_bytes,
                    total_bytes: entry.expected_size,
                    speed_mbps: (mbps * 100.0).round() / 100.0,
                }),
                None,
            ));
        }

        Ok((None, None))
    }

    fn finish(&mut self, transfer_id: u64) -> Result<(FileEvent, ControlMsg), String> {
        let mut entry = self
            .entries
            .remove(&transfer_id)
            .ok_or_else(|| "unknown transfer".to_string())?;
        entry.file.flush().map_err(|e| format!("flush failed: {e}"))?;
        drop(entry.file);

        let digest = hex::encode(entry.hasher.finalize());
        let verified = entry.expected_sha256.is_empty()
            || digest.eq_ignore_ascii_case(&entry.expected_sha256);

        if verified {
            fs::rename(&entry.tmp_path, &entry.target_path)
                .map_err(|e| format!("rename final failed: {e}"))?;
            let saved = entry.target_path.to_string_lossy().to_string();
            Ok((
                FileEvent::Completed {
                    transfer_id,
                    direction: "receive".to_string(),
                    file_name: entry.file_name,
                    total_bytes: entry.received_bytes,
                    saved_path: Some(saved.clone()),
                    verified: true,
                    error: None,
                },
                ControlMsg::FileComplete {
                    transfer_id,
                    sha256: digest,
                    ok: true,
                    saved_path: Some(saved),
                    error: None,
                },
            ))
        } else {
            let _ = fs::remove_file(&entry.tmp_path);
            let err = format!("SHA-256 校验失败: got {digest}");
            Ok((
                FileEvent::Completed {
                    transfer_id,
                    direction: "receive".to_string(),
                    file_name: entry.file_name,
                    total_bytes: entry.received_bytes,
                    saved_path: None,
                    verified: false,
                    error: Some(err.clone()),
                },
                ControlMsg::FileComplete {
                    transfer_id,
                    sha256: digest,
                    ok: false,
                    saved_path: None,
                    error: Some(err),
                },
            ))
        }
    }
}

fn sanitize_file_name(name: &str) -> String {
    let base = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("file.bin");
    let cleaned: String = base
        .chars()
        .map(|c| if c == '/' || c == '\\' || c == '\0' { '_' } else { c })
        .collect();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        "file.bin".to_string()
    } else {
        cleaned
    }
}

fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let p = dir.join(name);
    if !p.exists() {
        return p;
    }
    let stem = Path::new(name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let ext = Path::new(name).extension().and_then(|s| s.to_str());
    for i in 1..1000 {
        let candidate = match ext {
            Some(e) => dir.join(format!("{stem} ({i}).{e}")),
            None => dir.join(format!("{stem} ({i})")),
        };
        if !candidate.exists() {
            return candidate;
        }
    }
    dir.join(format!("{stem}-{}", Instant::now().elapsed().as_nanos()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn file_transfer_chunk_and_sha256_roundtrip() {
        let dir = std::env::temp_dir().join(format!("taildesk-file-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let src = dir.join("sample.bin");
        let payload: Vec<u8> = (0..(FILE_CHUNK_SIZE * 2 + 1234))
            .map(|i| (i % 251) as u8)
            .collect();
        fs::write(&src, &payload).unwrap();

        let mut sender = OutgoingFile::open(42, &src).unwrap();
        let recv_dir = dir.join("recv");
        let mut recv = IncomingFiles::new(recv_dir.clone());
        match sender.offer_msg() {
            ControlMsg::FileOffer {
                transfer_id,
                file_name,
                file_size,
                sha256,
            } => {
                recv.register_offer(transfer_id, file_name, file_size, sha256)
                    .unwrap();
            }
            _ => unreachable!(),
        }

        let mut completed = None;
        while let Some((pkt, _)) = sender.next_packet().unwrap() {
            let (tid, idx, body) = decode_file_chunk(&pkt).unwrap();
            let (evt, ack) = recv.write_chunk(tid, idx, body).unwrap();
            if ack.is_some() {
                completed = evt;
            }
        }
        match completed.unwrap() {
            FileEvent::Completed {
                verified,
                saved_path,
                ..
            } => {
                assert!(verified);
                let got = fs::read(saved_path.unwrap()).unwrap();
                assert_eq!(got, payload);
            }
            _ => panic!("expected completed event"),
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
