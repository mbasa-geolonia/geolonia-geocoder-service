# jp-geocoder

A small REST service that geocodes Japanese addresses, one at a time or in batches. It uses Geolonia's
[`@geolonia/normalize-japanese-addresses`](https://github.com/geolonia/normalize-japanese-addresses)
to normalize each address and return its coordinates.

The same TypeScript source (`src/server.ts`) runs in two ways:

- **Node.js**, running the TypeScript file directly.
- **A native binary**, compiled with Perry.

Benchmark scripts start both versions side by side and compare their performance.

## Features

- `GET /geocode?address=...` geocodes one address.
- `POST /geocode/batch` geocodes up to 500 addresses in one request. Addresses in a batch are processed concurrently.
- An in-memory LRU cache (10,000 entries) is shared by both endpoints.
- Each item in a batch is handled separately, so one bad address does not fail the whole batch.

## Requirements

- Node.js 22.18 or later. The service runs `src/server.ts` directly, using Node's built-in TypeScript type stripping.
- Perry, to build the native binary.
- `ab` (ApacheBench) and `curl`, for the benchmarks.
- Network access to `japanese-addresses-v2.geoloniamaps.com`. The geocoder downloads address dictionaries from this host when it first needs them.

## Setup

```sh
npm install
```

## Running

### With Node.js

```sh
node src/server.ts --port 3002
# or: sh node_run.sh
```

### As a native binary (Perry)

Compile the server into a single executable, then run it:

```sh
perry compile src/server.ts -o jp-geocoder
./jp-geocoder 3001
# or: sh perry_run.sh   (compiles, then runs on the default port 3000)
```

The Perry settings are in the `perry` section of `package.json`:

```json
"perry": {
  "allowJsRuntime": true,
  "allowedHosts": ["japanese-addresses-v2.geoloniamaps.com"]
}
```

`allowedHosts` lists the hosts the binary may fetch from. The geocoder's dictionary host must be on it.

### Port

The port is chosen in this order:

1. `--port <n>`, `-p <n>`, `--port=<n>`, or a bare number argument
2. The `PORT` environment variable
3. `3000`

## API

### `GET /geocode`

| Query parameter | Required | Description               |
| --------------- | -------- | ------------------------- |
| `address`       | yes      | The address to geocode.   |

```sh
curl "http://localhost:3000/geocode?address=東京都杉並区阿佐谷南1-15-1"
```

Response:

```json
{
  "query": "東京都杉並区阿佐谷南1-15-1",
  "normalized": {
    "pref": "東京都",
    "city": "杉並区",
    "town": "阿佐谷南一丁目",
    "addr": "15-1",
    "other": "",
    "level": 3
  },
  "geocode": { "lat": 35.70, "lng": 139.63, "level": 3 }
}
```

The values above show the shape of the response; they are not exact output. `geocode` is `null` when the address
cannot be placed on the map. For the meaning of `level`, see the
[normalize-japanese-addresses documentation](https://github.com/geolonia/normalize-japanese-addresses).

### `POST /geocode/batch`

The body can be either an object with an `addresses` array or a plain JSON array of strings. It can hold at most
500 addresses and be at most 1 MB.

```sh
curl -X POST http://localhost:3000/geocode/batch \
  -H "Content-Type: application/json" \
  -d '{"addresses": ["東京都杉並区阿佐谷南1-15-1", "大阪府大阪市北区梅田3-1-1"]}'
```

Response:

```json
{
  "count": 2,
  "results": [
    { "query": "東京都杉並区阿佐谷南1-15-1", "normalized": { ... }, "geocode": { ... } },
    { "query": "大阪府大阪市北区梅田3-1-1", "normalized": { ... }, "geocode": { ... } }
  ]
}
```

Results are returned in the same order as the input. When an item fails, its entry is `{ "query": "...", "error": "..." }`
and the other items are still returned.

### Errors

| Status | When                                                                              |
| ------ | --------------------------------------------------------------------------------- |
| 400    | `address` is missing, the JSON is invalid, or the batch is empty or too large.    |
| 404    | Unknown path or method.                                                           |
| 502    | Geocoding a single address failed (for example, the dictionary could not be fetched). |

## Benchmarks

Each benchmark script starts the Perry binary on port **3001** and the Node.js server on port **3002**. It warms
both up, runs ApacheBench against each with keep-alive and a concurrency of 50, and stops both servers when it
finishes. Build the binary first (`perry compile src/server.ts -o jp-geocoder`).

| Script                 | What it measures |
| ---------------------- | ---------------- |
| `benchmark_single.sh`  | 5,000 `GET /geocode` requests for one address. Reports cold start plus first lookup, requests per second, latency percentiles, and memory (RSS) before and after the load. |
| `benchmark.sh`         | 50 different addresses across Japan, 100 requests each (5,000 in total). Reports cold start, the time to warm 49 more dictionaries, total throughput, mean and worst p99 latency, and RSS. |
| `benchmark_batch.sh`   | 1,000 `POST /geocode/batch` requests of 50 addresses each (50,000 geocodes). Reports server boot time, the first (uncached) batch time, batches and addresses per second, p50/p95/p99 latency, transfer rate, and RSS. |

```sh
./benchmark_single.sh
./benchmark.sh
./benchmark_batch.sh
```

The first request for a city downloads its dictionary over the network, so cold-start and warm-up times depend on
your connection. The load tests run after warm-up, so they mostly measure the cached path of each runtime.

## Project layout

```
.
├── src/server.ts          # The REST service (shared by Node.js and Perry)
├── package.json           # Dependencies and Perry settings
├── node_run.sh            # Run with Node.js on port 3002
├── perry_run.sh           # Compile with Perry and run the binary
├── benchmark_single.sh    # Single-address benchmark
├── benchmark.sh           # 50-address benchmark
└── benchmark_batch.sh     # Batch endpoint benchmark
```
