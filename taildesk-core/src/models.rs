use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MachineRecord {
    pub id: String,
    pub name: String,
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub last_connected_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TailscalePeer {
    pub host_name: String,
    pub dns_name: String,
    pub ip: String,
    pub os: String,
    pub online: bool,
    pub is_self: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DisplayInfo {
    pub id: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub backing_scale: f64,
    pub refresh_rate: f64,
    pub is_primary: bool,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum QualityPreset {
    Auto,
    Sharp,
    Balanced,
    LowLatency,
}

impl Default for QualityPreset {
    fn default() -> Self {
        Self::Auto
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QualityConfig {
    pub preset: QualityPreset,
    pub max_bitrate_mbps: f64,
    pub min_bitrate_mbps: f64,
    pub target_fps: u32,
    /// 0.5 ..= 1.0 resolution scale relative to logical/native capture size.
    pub scale: f64,
    /// Request 4:4:4 chroma if hardware supports it (runtime probed on macOS).
    pub prefer_444: bool,
    /// Request 10-bit HEVC Main10 if hardware supports it.
    pub prefer_10bit: bool,
    /// Static screen low-QP sharpening boost.
    pub static_sharp: bool,
    /// Capture physical Retina pixels (backingScaleFactor) instead of 1x logical points.
    #[serde(default)]
    pub hidpi: bool,
    /// Lightweight UDP token-bucket pacing on large video bursts (smooths ~100ms Wi-Fi spikes).
    #[serde(default = "default_true")]
    pub wifi_pacing: bool,
}

fn default_true() -> bool {
    true
}

impl Default for QualityConfig {
    fn default() -> Self {
        Self {
            preset: QualityPreset::Auto,
            max_bitrate_mbps: 30.0,
            min_bitrate_mbps: 3.0,
            target_fps: 60,
            scale: 1.0,
            prefer_444: false,
            prefer_10bit: false,
            static_sharp: true,
            hidpi: false,
            wifi_pacing: true,
        }
    }
}

impl QualityConfig {
    pub fn apply_preset(preset: QualityPreset) -> Self {
        match preset {
            QualityPreset::Auto => Self {
                preset,
                max_bitrate_mbps: 40.0,
                min_bitrate_mbps: 4.0,
                target_fps: 60,
                scale: 1.0,
                prefer_444: false,
                prefer_10bit: false,
                static_sharp: true,
                hidpi: true,
                wifi_pacing: true,
            },
            QualityPreset::Sharp => Self {
                preset,
                max_bitrate_mbps: 50.0,
                min_bitrate_mbps: 10.0,
                target_fps: 60,
                scale: 1.0,
                prefer_444: false,
                prefer_10bit: true,
                static_sharp: true,
                hidpi: true,
                wifi_pacing: true,
            },
            QualityPreset::Balanced => Self {
                preset,
                max_bitrate_mbps: 28.0,
                min_bitrate_mbps: 5.0,
                target_fps: 60,
                scale: 1.0,
                prefer_444: false,
                prefer_10bit: false,
                static_sharp: true,
                hidpi: true,
                wifi_pacing: true,
            },
            QualityPreset::LowLatency => Self {
                preset,
                max_bitrate_mbps: 16.0,
                min_bitrate_mbps: 3.0,
                target_fps: 60,
                scale: 0.75,
                prefer_444: false,
                prefer_10bit: false,
                static_sharp: false,
                hidpi: false,
                wifi_pacing: false,
            },
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BitrateUpdate {
    pub target_bitrate_mbps: f64,
    pub target_fps: u32,
    pub scale: f64,
    pub bwe_mbps: f64,
    pub loss_pct: f64,
    pub rtt_ms: f64,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlMsg {
    Displays {
        displays: Vec<DisplayInfo>,
        active_id: u32,
    },
    SelectDisplay {
        display_id: u32,
    },
    QualityConfig {
        config: QualityConfig,
    },
    KeyframeReq,
    Ping {
        ts_ms: u64,
    },
    Pong {
        ts_ms: u64,
    },
    CodecInfo {
        codec: String,
        chroma: String,
        bit_depth: u32,
        width: u32,
        height: u32,
    },
    FileOffer {
        transfer_id: u64,
        file_name: String,
        file_size: u64,
        sha256: String,
    },
    FileComplete {
        transfer_id: u64,
        sha256: String,
        ok: bool,
        saved_path: Option<String>,
        error: Option<String>,
    },
    FileCancel {
        transfer_id: u64,
    },
    Message {
        text: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum FileEvent {
    Progress {
        transfer_id: u64,
        direction: String, // "send" | "receive"
        file_name: String,
        transferred_bytes: u64,
        total_bytes: u64,
        speed_mbps: f64,
    },
    Completed {
        transfer_id: u64,
        direction: String,
        file_name: String,
        total_bytes: u64,
        saved_path: Option<String>,
        verified: bool,
        error: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionStats {
    pub role: String,
    pub state: String,
    pub rtt_ms: f64,
    pub bwe_mbps: f64,
    pub tx_mbps: f64,
    pub rx_mbps: f64,
    pub loss_pct: f64,
    pub target_bitrate_mbps: f64,
    pub keyframe_requests: u64,
    pub frames_sent: u64,
    pub frames_received: u64,
    pub control_open: bool,
    pub input_open: bool,
    pub files_open: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HealthResponse {
    pub ok: bool,
    pub name: String,
    pub version: String,
    pub arch: String,
    pub displays: Vec<DisplayInfo>,
    pub pin_required: bool,
    #[serde(default)]
    pub device_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfferRequest {
    pub offer_sdp: String,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub client_name: String,
    #[serde(default)]
    pub client_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AnswerResponse {
    pub ok: bool,
    #[serde(default)]
    pub answer_sdp: String,
    #[serde(default)]
    pub error: Option<String>,
}
