#!/usr/bin/env bash
set -eo pipefail

PERRY_BIN="./jp-geocoder"
NODE_ENTRY="src/server.ts"

PERRY_PORT=3001
NODE_PORT=3002

REQUESTS_PER_ADDR=100 # 50 addresses * 100 requests = 5,000 total requests
CONCURRENCY=50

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

# Portable URL encoding loop (compatible with Bash 3.2+)
ENCODED_ADDRS=()
while IFS= read -r line; do
  ENCODED_ADDRS+=("$line")
done < <(node -e '
  for (const addr of process.argv.slice(1)) {
    console.log(encodeURIComponent(addr));
  }
' "${ADDRESSES[@]}")

echo "Loaded ${#ENCODED_ADDRS[@]} distinct Japanese addresses."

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

  local start_ns ready_ns end_ns attempts=0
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
      "http://127.0.0.1:${port}/geocode?address=${ENCODED_ADDRS}" || true)

    if [[ "$http_code" == "200" ]]; then
      break
    elif [[ "$http_code" != "000" ]]; then
      echo "ERROR: ${name} returned HTTP ${http_code}:" >&2
      cat "/tmp/bench_resp_${port}.json" >&2
      exit 1
    fi

    attempts=$((attempts + 1))
    if (( attempts > 1000 )); then
      echo "ERROR: Timed out waiting for ${name} on port ${port}." >&2
      exit 1
    fi
    sleep 0.005
  done

  ready_ns=$(date +%s%N)

  for encoded in "${ENCODED_ADDRS[@]:1}"; do
    curl -sf "http://127.0.0.1:${port}/geocode?address=${encoded}" > /dev/null
  done

  end_ns=$(date +%s%N)
  local cold_ms=$(( (ready_ns - start_ns) / 1000000 ))
  local warm_ms=$(( (end_ns - ready_ns) / 1000000 ))

  echo "${name} -> Cold start: ${cold_ms} ms | 49-address dictionary warm-up: ${warm_ms} ms (PID: ${pid})" >&2
  echo "$pid"
}

get_rss_mb() {
  local pid=$1
  local rss_kb
  rss_kb=$(ps -o rss= -p "$pid" | tr -d ' ')
  awk -v kb="$rss_kb" 'BEGIN { printf "%.2f MB", kb / 1024 }'
}

run_ab_50() {
  local label=$1
  local port=$2
  local pid=$3

  echo ""
  echo "=========================================="
  echo " Benchmarking ${label} (50 Addresses, Port ${port})"
  echo "=========================================="
  echo "Pre-load RSS (with 50 city chunks cached): $(get_rss_mb "$pid")"

  local total_reqs=0
  local total_failed=0
  local total_time_sec=0
  local sum_mean_ms=0
  local max_p99=0

  for encoded in "${ENCODED_ADDRS[@]}"; do
    local out
    out=$(ab -k -n "$REQUESTS_PER_ADDR" -c "$CONCURRENCY" \
      "http://127.0.0.1:${port}/geocode?address=${encoded}" 2>&1 || true)

    local time_taken failed mean_ms p99_ms
    time_taken=$(printf '%s\n' "$out" | awk '/^Time taken for tests:/ {print $5}')
    failed=$(printf '%s\n' "$out" | awk '/^Failed requests:/ {print $3}')
    mean_ms=$(printf '%s\n' "$out" | awk '/^Time per request:/ && !/across all/ {print $4}')
    p99_ms=$(printf '%s\n' "$out" | awk '/^[[:space:]]*99%/ {print $2}')

    if [[ -z "$time_taken" ]]; then
      echo "WARNING: ab failed for URL: http://127.0.0.1:${port}/geocode?address=${encoded}" >&2
      printf '%s\n' "$out" | head -n 5 >&2
      continue
    fi

    total_reqs=$((total_reqs + REQUESTS_PER_ADDR))
    [[ "$failed" =~ ^[0-9]+$ ]] && total_failed=$((total_failed + failed))
    total_time_sec=$(awk -v a="$total_time_sec" -v b="$time_taken" 'BEGIN { print a + b }')
    sum_mean_ms=$(awk -v a="$sum_mean_ms" -v b="$mean_ms" 'BEGIN { print a + b }')

    if [[ "$p99_ms" =~ ^[0-9]+$ ]] && (( p99_ms > max_p99 )); then
      max_p99=$p99_ms
    fi
  done

  local count=${#ENCODED_ADDRS[@]}
  local agg_rps avg_latency
  agg_rps=$(awk -v reqs="$total_reqs" -v sec="$total_time_sec" 'BEGIN { if (sec > 0) printf "%.2f", reqs / sec; else print "0.00" }')
  avg_latency=$(awk -v sum="$sum_mean_ms" -v n="$count" 'BEGIN { if (n > 0) printf "%.3f", sum / n; else print "0.000" }')

  echo "Total requests:         ${total_reqs} (${count} distinct addresses x ${REQUESTS_PER_ADDR})"
  echo "Failed requests:        ${total_failed}"
  echo "Aggregate throughput:   ${agg_rps} [#/sec]"
  echo "Mean latency (c=${CONCURRENCY}):    ${avg_latency} [ms]"
  echo "Worst-case p99 latency: ${max_p99} [ms]"
  echo "Post-load RSS:          $(get_rss_mb "$pid")"
}

echo "=== Starting Servers & Warming 50-Address Dictionaries ==="
PERRY_PID=$(start_and_warm "Perry Native" "$PERRY_PORT" "$PERRY_BIN" "$PERRY_PORT")
NODE_PID=$(start_and_warm "Node.js     " "$NODE_PORT" node "$NODE_ENTRY" "$NODE_PORT")

run_ab_50 "Perry Native" "$PERRY_PORT" "$PERRY_PID"
run_ab_50 "Node.js" "$NODE_PORT" "$NODE_PID"

