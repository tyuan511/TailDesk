use crate::models::{BitrateUpdate, QualityConfig, QualityPreset};
use std::time::{Duration, Instant};

/// Wi-Fi-aware adaptive bitrate controller.
/// Combines WebRTC TWCC BWE with loss & RTT spike hysteresis so occasional
/// 100ms Wi-Fi beacon bursts do not trigger harsh QP oscillation.
pub struct AdaptiveBitrateController {
    config: QualityConfig,
    current_mbps: f64,
    last_emit: Instant,
    last_bwe_mbps: f64,
    last_loss_pct: f64,
    last_rtt_ms: f64,
    smoothed_rtt_ms: f64,
    congested_streak: u32,
    clean_streak: u32,
}

impl AdaptiveBitrateController {
    pub fn new(config: QualityConfig) -> Self {
        let initial = match config.preset {
            QualityPreset::Auto => (config.max_bitrate_mbps * 0.6).clamp(config.min_bitrate_mbps, 24.0),
            QualityPreset::Sharp => (config.max_bitrate_mbps * 0.75).clamp(config.min_bitrate_mbps, 36.0),
            QualityPreset::Balanced => (config.max_bitrate_mbps * 0.7).clamp(config.min_bitrate_mbps, 20.0),
            QualityPreset::LowLatency => (config.max_bitrate_mbps * 0.7).clamp(config.min_bitrate_mbps, 12.0),
        };
        Self {
            config,
            current_mbps: initial,
            last_emit: Instant::now() - Duration::from_secs(10),
            last_bwe_mbps: initial,
            last_loss_pct: 0.0,
            last_rtt_ms: 0.0,
            smoothed_rtt_ms: 0.0,
            congested_streak: 0,
            clean_streak: 0,
        }
    }

    pub fn config(&self) -> &QualityConfig {
        &self.config
    }

    pub fn current_mbps(&self) -> f64 {
        self.current_mbps
    }

    pub fn set_config(&mut self, config: QualityConfig) -> BitrateUpdate {
        self.config = config;
        self.current_mbps = self
            .current_mbps
            .clamp(self.config.min_bitrate_mbps, self.config.max_bitrate_mbps);
        self.congested_streak = 0;
        self.clean_streak = 0;
        self.last_emit = Instant::now();
        self.build_update("preset_changed")
    }

    pub fn on_bwe(&mut self, bwe_mbps: f64, now: Instant) -> Option<BitrateUpdate> {
        if bwe_mbps <= 0.1 || !bwe_mbps.is_finite() {
            return None;
        }
        self.last_bwe_mbps = bwe_mbps;
        // Only apply BWE cap/probe directly; loss backoff is triggered once per stats report.
        let prev_loss = self.last_loss_pct;
        if prev_loss > 2.5 {
            self.last_loss_pct = 0.0;
        }
        let res = self.evaluate(now, "twcc_bwe");
        self.last_loss_pct = prev_loss;
        res
    }

    pub fn on_stats(&mut self, rtt_ms: Option<f64>, loss_fraction: Option<f32>, now: Instant) -> Option<BitrateUpdate> {
        if let Some(rtt) = rtt_ms {
            if rtt > 0.0 && rtt.is_finite() {
                self.last_rtt_ms = rtt;
                if self.smoothed_rtt_ms == 0.0 {
                    self.smoothed_rtt_ms = rtt;
                } else {
                    self.smoothed_rtt_ms = self.smoothed_rtt_ms * 0.8 + rtt * 0.2;
                }
            }
        }
        if let Some(loss) = loss_fraction {
            if loss.is_finite() {
                self.last_loss_pct = (loss.max(0.0) * 100.0) as f64;
            }
        }
        self.evaluate(now, "stats_feedback")
    }

    fn evaluate(&mut self, now: Instant, source: &str) -> Option<BitrateUpdate> {
        // Enforce rate-limit on encoder reconfiguration except on sharp drops.
        let elapsed = now.duration_since(self.last_emit);
        let prev = self.current_mbps;
        let min_b = self.config.min_bitrate_mbps.max(0.8);
        let max_b = self.config.max_bitrate_mbps.max(min_b);

        // Mild Wi-Fi jitter (<=1.5% loss or single 100ms spike) should not collapse quality.
        let heavy_loss = self.last_loss_pct > 2.5;
        let moderate_loss = self.last_loss_pct > 0.8;
        let severe_rtt = self.smoothed_rtt_ms > 180.0;

        let mut target = self.current_mbps;
        let mut reason = source;

        if heavy_loss || severe_rtt {
            self.congested_streak += 1;
            self.clean_streak = 0;
            let factor = if self.last_loss_pct > 6.0 { 0.72 } else { 0.84 };
            target = (target * factor).min(self.last_bwe_mbps.max(min_b) * 0.92);
            reason = if heavy_loss { "loss_backoff" } else { "rtt_backoff" };
        } else if self.config.preset == QualityPreset::Auto || self.config.preset == QualityPreset::Balanced {
            if moderate_loss {
                self.congested_streak += 1;
                self.clean_streak = 0;
                target = target * 0.95;
                reason = "mild_loss_trim";
            } else {
                self.congested_streak = 0;
                self.clean_streak += 1;
                // Trust TWCC BWE with headroom, ramp gently on clean intervals.
                let bwe_cap = (self.last_bwe_mbps * 0.88).clamp(min_b, max_b);
                if target > bwe_cap * 1.12 {
                    target = target * 0.90 + bwe_cap * 0.10;
                    reason = "bwe_cap";
                } else if self.clean_streak >= 2 {
                    let step = (target * 0.10).clamp(0.5, 3.0);
                    target = (target + step).min(bwe_cap.max(target));
                    // Also probe slightly upward toward max_b when loss is ~0.
                    if self.last_loss_pct < 0.25 && self.smoothed_rtt_ms < 85.0 {
                        target = (self.current_mbps + step).min(max_b);
                    }
                    reason = "probe_up";
                }
            }
        } else if self.config.preset == QualityPreset::Sharp {
            // Sharp favors keeping high bitrate unless real congestion persists.
            if self.last_loss_pct < 1.0 && self.smoothed_rtt_ms < 120.0 {
                target = (target + 2.0).min(max_b);
                reason = "sharp_hold";
            }
        } else {
            // LowLatency caps tighter to keep queues empty.
            let bwe_cap = (self.last_bwe_mbps * 0.80).clamp(min_b, max_b);
            target = (target + 0.8).min(bwe_cap);
            reason = "low_latency_cap";
        }

        target = target.clamp(min_b, max_b);
        let delta_ratio = (target - prev).abs() / prev.max(1.0);
        let urgent_drop = target < prev * 0.88;

        if (delta_ratio >= 0.06 && elapsed >= Duration::from_millis(600)) || (urgent_drop && elapsed >= Duration::from_millis(250)) {
            self.current_mbps = target;
            self.last_emit = now;
            Some(self.build_update(reason))
        } else {
            None
        }
    }

    fn build_update(&self, reason: &str) -> BitrateUpdate {
        // Dynamically step down FPS/scale only when bitrate is heavily constrained.
        let (fps, scale) = if self.config.preset == QualityPreset::Auto {
            if self.current_mbps < 3.5 {
                (self.config.target_fps.min(30), (self.config.scale * 0.75).max(0.5))
            } else if self.current_mbps < 6.0 {
                (self.config.target_fps.min(45), (self.config.scale * 0.85).max(0.65))
            } else {
                (self.config.target_fps, self.config.scale)
            }
        } else {
            (self.config.target_fps, self.config.scale)
        };

        BitrateUpdate {
            target_bitrate_mbps: (self.current_mbps * 100.0).round() / 100.0,
            target_fps: fps,
            scale,
            bwe_mbps: (self.last_bwe_mbps * 100.0).round() / 100.0,
            loss_pct: (self.last_loss_pct * 100.0).round() / 100.0,
            rtt_ms: (self.last_rtt_ms * 10.0).round() / 10.0,
            reason: reason.to_string(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adaptive_backs_off_on_heavy_loss_and_recovers() {
        let mut ctrl = AdaptiveBitrateController::new(QualityConfig::apply_preset(QualityPreset::Auto));
        let start = ctrl.current_mbps();
        let t0 = Instant::now();
        let u1 = ctrl
            .on_stats(Some(45.0), Some(0.05), t0 + Duration::from_secs(1))
            .expect("should back off on 5% loss");
        assert!(u1.target_bitrate_mbps < start);
        assert_eq!(u1.reason, "loss_backoff");

        let _ = ctrl.on_bwe(35.0, t0 + Duration::from_secs(2));
        let _ = ctrl.on_stats(Some(15.0), Some(0.0), t0 + Duration::from_secs(3));
        let u2 = ctrl
            .on_stats(Some(14.0), Some(0.0), t0 + Duration::from_secs(4))
            .expect("should ramp back up");
        assert!(u2.target_bitrate_mbps > u1.target_bitrate_mbps);
    }
}
