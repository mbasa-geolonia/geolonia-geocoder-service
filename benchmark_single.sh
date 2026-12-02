#!/usr/bin/env bash
set -euo pipefail

PERRY_BIN="./jp-geocoder"
NODE_ENTRY="src/server.ts" # Change to "src/server.ts" if using Node 22.18+ direct execution

PERRY_PORT=3001
NODE_PORT=3002

REQUESTS=5000
CONCURRENCY=50

# URL-encoded "東京都杉並区阿佐谷南1-15-1"
ENCODED_ADDR="%E6%9D%B1%E4%BA%AC%E9%83%BD%E6%9D%89%E4%B8%A6%E5%8C%BA%E9%98%BF%E4%BD%90%E8%B0%B7%E5%8D%971-15-1"

if ! command -v ab &> /dev/null; then
  echo "Error: 'ab' (ApacheBench) is not installed. Install apache2-utils (Debian/Ubuntu) or httpd-tools (Fedora/RHEL)."
  exit 1
fi

cleanup() {
  echo ""
  echo "Cleaning up background processes..."
  [[ -n "${PERRY_PID:-}" ]] && kill "$PERRY_PID" 2>/dev/null || true
  [[ -n "${NODE_PID:-}" ]] && kill "$NODE_PID" 2>/dev/null || true
}
trap cleanup EXIT

start_and_warm() {
  local name=$1
  local port=$2
  shift 2
  local cmd=("$@")
  local log_file="/tmp/bench_${port}.log"

  local start_ns end_ns elapsed_ms attempts=0
  start_ns=$(date +%s%N)
  "${cmd[@]}" > "$log_file" 2>&1 &
  local pid=$!

  while true; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "ERROR: ${name} exited unexpectedly. Log:" >&2
      cat "$log_file" >&2
      exit 1
    fi

    local http_code
    http_code=$(curl -s -o "/tmp/bench_resp_${port}.json" -w "%{http_code}" \
      "http://127.0.0.1:${port}/geocode?address=${ENCODED_ADDR}" || true)

    if [[ "$http_code" == "200" ]]; then
      break
    elif [[ "$http_code" != "000" ]]; then
      echo "ERROR: ${name} returned HTTP ${http_code}:" >&2
      cat "/tmp/bench_resp_${port}.json" >&2
      exit 1
    fi

    attempts=$((attempts + 1))
    if (( attempts > 1000 )); then
      echo "ERROR: Timed out waiting for ${name} on port ${port}. Log:" >&2
      cat "$log_file" >&2
      exit 1
    fi
    sleep 0.005
  done

  end_ns=$(date +%s%N)
  elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
  echo "${name} cold start + cache warm-up: ${elapsed_ms} ms (PID: ${pid})" >&2
  echo "$pid"
}

get_rss_mb() {
  local pid=$1
  local rss_kb
  rss_kb=$(ps -o rss= -p "$pid" | tr -d ' ')
  awk "BEGIN { printf \"%.2f MB\", ${rss_kb}/1024 }"
}

run_ab() {
  local label=$1
  local port=$2
  local pid=$3

  echo ""
  echo "=========================================="
  echo " Benchmarking ${label} (Port ${port})"
  echo "=========================================="
  echo "Pre-load RSS: $(get_rss_mb "$pid")"

  # -k enables HTTP Keep-Alive so ephemeral ports don't exhaust during rapid local tests
  ab -k -n "$REQUESTS" -c "$CONCURRENCY" \
    "http://127.0.0.1:${port}/geocode?address=${ENCODED_ADDR}" | \
    grep -E "Requests per second:|Time per request:|Transfer rate:|Failed requests:|50%|95%|99%"

  echo "Post-load RSS: $(get_rss_mb "$pid")"
}

echo "=== Starting Servers & Warming Caches ==="
PERRY_PID=$(start_and_warm "Perry Native" "$PERRY_PORT" "$PERRY_BIN" "$PERRY_PORT")
NODE_PID=$(start_and_warm "Node.js     " "$NODE_PORT" node "$NODE_ENTRY" "$NODE_PORT")

run_ab "Perry Native" "$PERRY_PORT" "$PERRY_PID"
run_ab "Node.js" "$NODE_PORT" "$NODE_PID"

