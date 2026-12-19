use crate::models::{MachineRecord, TailscalePeer};
use serde_json::Value;
use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn default_store_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("TailDesk")
        .join("machines.json")
}

pub fn default_download_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join("Downloads").join("TailDesk")
}

pub fn load_machines(path: &Path) -> Vec<MachineRecord> {
    let Ok(data) = fs::read_to_string(path) else {
        return Vec::new();
    };
    serde_json::from_str(&data).unwrap_or_default()
}

pub fn save_machines(path: &Path, machines: &[MachineRecord]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {e}"))?;
    }
    let json = serde_json::to_string_pretty(machines)
        .map_err(|e| format!("serialize machines failed: {e}"))?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, json).map_err(|e| format!("write tmp failed: {e}"))?;
    fs::rename(&tmp, path).map_err(|e| format!("rename tmp failed: {e}"))?;
    Ok(())
}

/// Discovers peers via `tailscale status --json` when Tailscale CLI is installed.
pub fn discover_tailscale_peers() -> Vec<TailscalePeer> {
    let output = Command::new("tailscale")
        .args(["status", "--json"])
        .output()
        .or_else(|_| {
            Command::new("/Applications/Tailscale.app/Contents/MacOS/Tailscale")
                .args(["status", "--json"])
                .output()
        });
    let Ok(out) = output else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    parse_tailscale_status_json(&String::from_utf8_lossy(&out.stdout))
}

pub fn parse_tailscale_status_json(raw: &str) -> Vec<TailscalePeer> {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let mut peers = Vec::new();

    if let Some(self_node) = val.get("Self") {
        if let Some(p) = extract_peer(self_node, true) {
            peers.push(p);
        }
    }

    if let Some(map) = val.get("Peer").and_then(|v| v.as_object()) {
        for (_key, node) in map {
            if let Some(p) = extract_peer(node, false) {
                peers.push(p);
            }
        }
    }

    peers.sort_by(|a, b| {
        b.is_self
            .cmp(&a.is_self)
            .then_with(|| b.online.cmp(&a.online))
            .then_with(|| a.host_name.to_lowercase().cmp(&b.host_name.to_lowercase()))
    });
    peers
}

fn extract_peer(node: &Value, is_self: bool) -> Option<TailscalePeer> {
    let ips = node.get("TailscaleIPs")?.as_array()?;
    let ipv4 = ips
        .iter()
        .filter_map(|v| v.as_str())
        .find(|s| s.parse::<IpAddr>().map(|ip| ip.is_ipv4()).unwrap_or(false))
        .or_else(|| ips.first().and_then(|v| v.as_str()))?;
    let host_name = node
        .get("HostName")
        .and_then(|v| v.as_str())
        .unwrap_or(ipv4)
        .to_string();
    let dns_name = node
        .get("DNSName")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim_end_matches('.')
        .to_string();
    let os = node
        .get("OS")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let online = is_self
        || node
            .get("Online")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

    Some(TailscalePeer {
        host_name,
        dns_name,
        ip: ipv4.to_string(),
        os,
        online,
        is_self,
    })
}

/// Enumerates active local non-loopback IPv4 addresses via `getifaddrs`.
/// Prioritizes Tailscale CGNAT (`100.64.0.0/10`) first, then LAN private ranges.
pub fn local_ipv4_addresses() -> Vec<String> {
    let mut addrs: Vec<IpAddr> = Vec::new();
    unsafe {
        let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifap) != 0 || ifap.is_null() {
            return Vec::new();
        }
        let mut cur = ifap;
        while !cur.is_null() {
            let ifa = &*cur;
            if !ifa.ifa_addr.is_null() && (ifa.ifa_flags & (libc::IFF_UP as u32)) != 0 {
                let family = (*ifa.ifa_addr).sa_family as i32;
                if family == libc::AF_INET {
                    let sin = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                    let ip = IpAddr::from(u32::from_be(sin.sin_addr.s_addr).to_be_bytes());
                    if !ip.is_loopback() && !ip.is_unspecified() {
                        if !addrs.contains(&ip) {
                            addrs.push(ip);
                        }
                    }
                }
            }
            cur = ifa.ifa_next;
        }
        libc::freeifaddrs(ifap);
    }

    addrs.sort_by_key(|ip| match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            // Tailscale 100.64.0.0/10 first
            if o[0] == 100 && (o[1] & 0xC0) == 64 {
                0
            } else if o[0] == 192 && o[1] == 168 {
                1
            } else if o[0] == 10 {
                2
            } else if o[0] == 172 && (16..=31).contains(&o[1]) {
                3
            } else if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
                // Skip fake-ip proxy TUN (e.g. FlClash 198.18.0.0/15) last
                9
            } else if o[0] == 169 && o[1] == 254 {
                8
            } else {
                4
            }
        }
        IpAddr::V6(_) => 10,
    });

    // Filter out benchmark/fake-ip TUN ranges (198.18.0.0/15) and link-local (169.254.0.0/16)
    addrs
        .into_iter()
        .filter(|ip| match ip {
            IpAddr::V4(v4) => {
                let o = v4.octets();
                !(o[0] == 198 && (o[1] == 18 || o[1] == 19)) && !(o[0] == 169 && o[1] == 254)
            }
            IpAddr::V6(_) => false,
        })
        .map(|ip| ip.to_string())
        .collect()
}

pub fn local_hostname() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    if rc == 0 {
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        let name = String::from_utf8_lossy(&buf[..end]).to_string();
        if !name.is_empty() {
            return name.trim_end_matches(".local").to_string();
        }
    }
    "Mac".to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_tailscale_json_works() {
        let sample = r#"{
            "Self": {
                "HostName": "home-macmini",
                "DNSName": "home-macmini.tail.ts.net.",
                "TailscaleIPs": ["100.92.159.97", "fd7a::1"],
                "OS": "macOS"
            },
            "Peer": {
                "n1": {
                    "HostName": "company-mbp",
                    "DNSName": "company-mbp.tail.ts.net.",
                    "TailscaleIPs": ["100.86.165.54"],
                    "OS": "macOS",
                    "Online": true
                },
                "n2": {
                    "HostName": "old-box",
                    "TailscaleIPs": ["100.64.1.2"],
                    "OS": "linux",
                    "Online": false
                }
            }
        }"#;
        let peers = parse_tailscale_status_json(sample);
        assert_eq!(peers.len(), 3);
        assert!(peers[0].is_self);
        assert_eq!(peers[0].ip, "100.92.159.97");
        assert_eq!(peers[1].host_name, "company-mbp");
        assert!(peers[1].online);
        assert!(!peers[2].online);
    }

    #[test]
    fn save_and_load_machines_roundtrip() {
        let dir = std::env::temp_dir().join(format!("taildesk-store-test-{}", std::process::id()));
        let path = dir.join("machines.json");
        let list = vec![MachineRecord {
            id: "1".into(),
            name: "company-mbp".into(),
            host: "100.86.165.54".into(),
            port: 7788,
            pin: "123456".into(),
            notes: "M2".into(),
            last_connected_at: Some(1700000000),
        }];
        save_machines(&path, &list).unwrap();
        let loaded = load_machines(&path);
        assert_eq!(loaded, list);
        let _ = fs::remove_dir_all(dir);
    }
}
