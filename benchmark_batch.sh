#!/usr/bin/env bash
set -eo pipefail

PERRY_BIN="./jp-geocoder"
NODE_ENTRY="src/server.ts"

PERRY_PORT=3001
NODE_PORT=3002

BATCH_REQUESTS=1000 # 1,000 batch requests x 50 addresses = 50,000 total geocodes
CONCURRENCY=50
PAYLOAD_FILE="/tmp/geocode_batch_50.json"

# 50 distinct Japanese addresses across Tokyo (including Suginami) and major cities
ADDRESSES=(
  "東京都杉並区阿佐谷南1-15-1"
  "東京都杉並区高円寺南4-27-17"
  "東京都杉並区荻窪5-27-8"
  "東京都杉並区西荻南3-14-7"
  "東京都杉並区浜田山3-30-1"
  "東京都新宿区西新宿2-8-1"
  "東京都渋谷区道玄坂2-10-12"
  "東京都渋谷区神宮前1-19-11"
  "東京都港区六本木6-10-1"
  "東京都港区芝公園4-2-8"
  "東京都千代田区丸の内1-9-1"
  "東京都千代田区外神田1-15-16"
  "東京都中央区銀座4-6-16"
  "東京都中央区日本橋1-4-1"
  "東京都台東区浅草2-3-1"
  "東京都台東区上野公園7-20"
  "東京都墨田区押上1-1-2"
  "東京都江東区豊洲2-2-1"
  "東京都品川区大崎1-11-1"
  "東京都目黒区自由が丘1-29-1"
  "東京都世田谷区三軒茶屋2-11-20"
  "東京都世田谷区二子玉川2-21-1"
  "東京都中野区中野5-52-15"
  "東京都豊島区南池袋1-28-1"
  "東京都北区王子1-11-1"
  "東京都武蔵野市吉祥寺本町1-15-1"
  "東京都三鷹市下連雀3-35-1"
  "東京都立川市曙町2-1-1"
  "東京都八王子市旭町1-1"
  "東京都町田市原町田6-12-20"
  "神奈川県横浜市中区日本大通1"
  "神奈川県横浜市西区みなとみらい2-2-1"
  "神奈川県川崎市川崎区駅前本町26-1"
  "埼玉県さいたま市大宮区錦町630"
  "千葉県千葉市中央区千葉港1-1"
  "千葉県浦安市舞浜1-1"
  "北海道札幌市中央区北一条西2丁目"
  "宮城県仙台市青葉区国分町3-7-1"
  "愛知県名古屋市中区三の丸3-1-1"
  "愛知県名古屋市中村区名駅1-1-4"
  "京都府京都市中京区寺町通御池上る上本能寺前町488"
  "京都府京都市下京区烏丸通塩小路下る東塩小路町901"
  "大阪府大阪市北区梅田3-1-1"
  "大阪府大阪市中央区難波5-1-60"
  "大阪府大阪市浪速区恵美須東1-18-6"
  "兵庫県神戸市中央区加納町6-5-1"
  "広島県広島市中区基町10-52"
  "福岡県福岡市博多区博多駅中央街1-1"
  "福岡県福岡市中央区天神1-8-1"
  "沖縄県那覇市泉崎1-2-2"
)

if ! command -v ab &> /dev/null; then
  echo "Error: 'ab' (ApacheBench) is not installed."
  exit 1
fi

# Generate JSON batch payload file using Node
node -e '
  const fs = require("node:fs");
  const [outPath, ...addresses] = process.argv.slice(1);
  fs.writeFileSync(outPath, JSON.stringify({ addresses }));
' "$PAYLOAD_FILE" "${ADDRESSES[@]}"

BATCH_SIZE=${#ADDRESSES[@]}
echo "Generated batch payload (${PAYLOAD_FILE}) with ${BATCH_SIZE} addresses ($(wc -c < "$PAYLOAD_FILE" | tr -d ' ') bytes)."

cleanup() {
  echo ""
  echo "Cleaning up background processes..."
  [[ -n "${PERRY_PID:-}" ]] && kill "$PERRY_PID" 2>/dev/null || true
  [[ -n "${NODE_PID:-}" ]] && kill "$NODE_PID" 2>/dev/null || true
  rm -f "$PAYLOAD_FILE"
}
trap cleanup EXIT

start_and_warm_batch() {
  local name=$1
  local port=$2
  shift 2
  local cmd=("$@")
  local log_file="/tmp/bench_batch_${port}.log"

  local start_ns ready_ns end_ns attempts=0
  start_ns=$(date +%s%N)
  "${cmd[@]}" > "$log_file" 2>&1 &
  local pid=$!

  # Poll /geocode with an empty query (expect HTTP 400) just to measure pure process startup time
  while true; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "ERROR: ${name} exited unexpectedly. Log:" >&2
      cat "$log_file" >&2
      exit 1
    fi

    local status_code
    status_code=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${port}/geocode" || true)
    if [[ "$status_code" == "400" ]]; then
      break
    fi

    attempts=$((attempts + 1))
    if (( attempts > 1000 )); then
      echo "ERROR: Timed out waiting for ${name} on port ${port}." >&2
      exit 1
    fi
    sleep 0.005
  done

  ready_ns=$(date +%s%N)

  # Send the first 50-address batch request to warm up all 50 municipal dictionaries + result cache
  local batch_code
  batch_code=$(curl -s -o "/tmp/bench_batch_resp_${port}.json" -w "%{http_code}" \
    -X POST "http://127.0.0.1:${port}/geocode/batch" \
    -H "Content-Type: application/json" \
    --data-binary "@${PAYLOAD_FILE}" || true)

  if [[ "$batch_code" != "200" ]]; then
    echo "ERROR: ${name} batch warm-up returned HTTP ${batch_code}:" >&2
    cat "/tmp/bench_batch_resp_${port}.json" >&2
    exit 1
  fi

  end_ns=$(date +%s%N)
  local boot_ms=$(( (ready_ns - start_ns) / 1000000 ))
  local first_batch_ms=$(( (end_ns - ready_ns) / 1000000 ))

  echo "${name} -> Server boot: ${boot_ms} ms | Cold 50-address parallel batch: ${first_batch_ms} ms (PID: ${pid})" >&2
  echo "$pid"
}

get_rss_mb() {
  local pid=$1
  local rss_kb
  rss_kb=$(ps -o rss= -p "$pid" | tr -d ' ')
  awk -v kb="$rss_kb" 'BEGIN { printf "%.2f MB", kb / 1024 }'
}

run_ab_batch() {
  local label=$1
  local port=$2
  local pid=$3

  echo ""
  echo "============================================================"
  echo " Benchmarking ${label} - POST /geocode/batch (Port ${port})"
  echo "============================================================"
  echo "Pre-load RSS:           $(get_rss_mb "$pid")"

  local out
  out=$(ab -k -n "$BATCH_REQUESTS" -c "$CONCURRENCY" \
    -p "$PAYLOAD_FILE" \
    -T "application/json" \
    "http://127.0.0.1:${port}/geocode/batch" 2>&1 || true)

  local rps failed mean_ms p50_ms p95_ms p99_ms transfer_kb
  rps=$(printf '%s\n' "$out" | awk '/^Requests per second:/ {print $4}')
  failed=$(printf '%s\n' "$out" | awk '/^Failed requests:/ {print $3}')
  mean_ms=$(printf '%s\n' "$out" | awk '/^Time per request:/ && !/across all/ {print $4}')
  transfer_kb=$(printf '%s\n' "$out" | awk '/^Transfer rate:/ {print $3}')
  p50_ms=$(printf '%s\n' "$out" | awk '/^[[:space:]]*50%/ {print $2}')
  p95_ms=$(printf '%s\n' "$out" | awk '/^[[:space:]]*95%/ {print $2}')
  p99_ms=$(printf '%s\n' "$out" | awk '/^[[:space:]]*99%/ {print $2}')

  if [[ -z "$rps" ]]; then
    echo "ERROR: ab failed to complete batch benchmark:" >&2
    printf '%s\n' "$out" >&2
    return
  fi

  local addr_per_sec
  addr_per_sec=$(awk -v r="$rps" -v b="$BATCH_SIZE" 'BEGIN { printf "%.2f", r * b }')

  echo "Batch requests:         ${BATCH_REQUESTS} (${BATCH_SIZE} addresses/batch = $((BATCH_REQUESTS * BATCH_SIZE)) geocodes)"
  echo "Failed requests:        ${failed}"
  echo "Batch throughput:       ${rps} [batches/sec]"
  echo "Effective geocodes/sec: ${addr_per_sec} [addresses/sec]"
  echo "Mean batch latency:     ${mean_ms} [ms] (c=${CONCURRENCY})"
  echo "Latency percentiles:    p50=${p50_ms}ms | p95=${p95_ms}ms | p99=${p99_ms}ms"
  echo "Transfer rate:          ${transfer_kb} [Kbytes/sec]"
  echo "Post-load RSS:          $(get_rss_mb "$pid")"
}

echo "=== Starting Servers & Running Cold 50-Address Batch ==="
PERRY_PID=$(start_and_warm_batch "Perry Native" "$PERRY_PORT" "$PERRY_BIN" "$PERRY_PORT")
NODE_PID=$(start_and_warm_batch "Node.js     " "$NODE_PORT" node "$NODE_ENTRY" "$NODE_PORT")

run_ab_batch "Perry Native" "$PERRY_PORT" "$PERRY_PID"
run_ab_batch "Node.js" "$NODE_PORT" "$NODE_PID"

