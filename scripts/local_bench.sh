#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="$ROOT_DIR/TailDesk.app/Contents/MacOS/TailDesk"
NETEM_BIN="$ROOT_DIR/benchmarks/tl-netem"

# Optional TAILDESK_BENCH_FPS overrides the saved rate for both test processes only.
if [[ -n "${TAILDESK_BENCH_FPS:-}" && ! "$TAILDESK_BENCH_FPS" =~ ^(30|60|90|120)$ ]]; then
  echo "Expected TAILDESK_BENCH_FPS=30, 60, 90 or 120" >&2
  exit 2
fi
SCENE="${1:-code}"
PROFILE="${2:-wifi}"
DURATION="${3:-8}"
OUT_JSON="${4:-/tmp/taildesk_local_bench_${SCENE}_${PROFILE}.json}"
TRACE_CSV="${5:-}"

HOST_PORT=17799
NETEM_PORT=17800

if [[ ! -x "$NETEM_BIN" ]]; then
  echo "Building tl-netem..."
  swiftc -O -parse-as-library "$ROOT_DIR/benchmarks/tl_netem.swift" -o "$NETEM_BIN"
fi

bench_dir="$(mktemp -d)"
cleanup() {
  [[ -n "${CLIENT_PID:-}" ]] && kill "$CLIENT_PID" 2>/dev/null || true
  [[ -n "${NETEM_PID:-}" ]] && kill "$NETEM_PID" 2>/dev/null || true
  [[ -n "${HOST_PID:-}" ]] && kill "$HOST_PID" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$bench_dir"
}
trap cleanup EXIT

rm -f "$OUT_JSON"
if [[ -n "$TRACE_CSV" ]]; then
  mkdir -p "$(dirname "$TRACE_CSV")"
  rm -f "$TRACE_CSV"
fi

# 1. Start deterministic single-window dev-host
TAILDESK_STAGE_TIMING=1 TAILDESK_TRACE="$TRACE_CSV" TAILDESK_BENCH_PRINT_PUBLIC_KEY=1 \
  "$APP_BIN" --dev-host "$HOST_PORT" --scene "$SCENE" >"$bench_dir/host.pub" 2>/tmp/td_bench_host.log &
HOST_PID=$!

# Wait for host /health
for _ in $(seq 1 40); do
  if curl -sf "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.15
done

# Only accept the public key written by our own child, not a /health response.
if ! kill -0 "$HOST_PID" 2>/dev/null || ! IFS= read -r host_key < "$bench_dir/host.pub" || [[ -z "$host_key" ]]; then
  echo "ERROR: Failed to get dev-host identity. Rebuild TailDesk before benchmarking." >&2
  exit 1
fi

# 2. Start tl-netem link emulator
"$NETEM_BIN" --listen "$NETEM_PORT" --target "127.0.0.1:${HOST_PORT}" --profile "$PROFILE" \
  --stats-file "${OUT_JSON}.netem.json" >/tmp/td_bench_netem.log 2>&1 &
NETEM_PID=$!
sleep 0.3

# 3. Start automated bench client (connects via tl-netem, collects Metal presentedTime stage timing, exits cleanly)
TAILDESK_STAGE_TIMING=1 TAILDESK_BENCH_HOST_PID="$HOST_PID" TAILDESK_BENCH_HOST_PUBLIC_KEY="$host_key" \
  "$APP_BIN" --bench-connect "127.0.0.1:${NETEM_PORT}" --bench-duration "$DURATION" --bench-out "$bench_dir/result.json" \
  >/tmp/td_bench_client.log 2>&1 &
CLIENT_PID=$!

# Never report partial timing when the scene or relay died during sampling.
check_producers() {
  if ! kill -0 "$HOST_PID" 2>/dev/null || ! kill -0 "$NETEM_PID" 2>/dev/null; then
    echo "ERROR: Bench host or network emulator exited early (see /tmp/td_bench_{host,netem}.log)" >&2
    exit 1
  fi
}

# Wait up to duration + 15s for client to exit cleanly
DEADLINE=$(( $(date +%s) + DURATION + 15 ))
while kill -0 "$CLIENT_PID" 2>/dev/null; do
  check_producers
  if [[ $(date +%s) -ge $DEADLINE ]]; then
    echo "ERROR: Bench client timed out" >&2
    exit 1
  fi
  sleep 0.25
done
wait "$CLIENT_PID"
check_producers

if [[ -f "$bench_dir/result.json" ]]; then
  mv "$bench_dir/result.json" "$OUT_JSON"
  cat "$OUT_JSON"
  # A successful handshake and an all-zero summary used to mask a blocked
  # VideoToolbox callback. Require an actual Metal presentation after warmup.
  frames=$(plutil -extract frames raw -o - "$OUT_JSON")
  if [[ ! "$frames" =~ ^[1-9][0-9]*$ ]]; then
    if [[ "$(plutil -extract viewer_visible raw -o - "$OUT_JSON")" == false ]]; then
      echo "Bench viewer is not visible. Unlock the Mac and keep the viewer on screen." >&2
    fi
    echo "ERROR: No video frames presented after warmup (see /tmp/td_bench_{host,client}.log)" >&2
    exit 1
  fi
else
  echo "ERROR: Missing output JSON $OUT_JSON" >&2
  cat /tmp/td_bench_host.log /tmp/td_bench_client.log >&2
  exit 1
fi
