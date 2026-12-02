import { createServer, IncomingMessage, ServerResponse } from 'node:http';
import { normalize } from '@geolonia/normalize-japanese-addresses';

const MAX_CACHE_ENTRIES = 10_000;
const MAX_BATCH_SIZE = 500;
const MAX_BODY_BYTES = 1_048_576; // 1 MB payload limit

interface GeocodeResponseItem {
  query: string;
  normalized: {
    pref: string;
    city: string;
    town: string;
    addr: string;
    other: string;
    level: number;
  };
  geocode: {
    lat: number;
    lng: number;
    level: number;
  } | null;
}

interface BatchErrorItem {
  query: string;
  error: string;
}

// Store parsed objects in the LRU cache so both single and batch endpoints share it
const resultCache = new Map<string, GeocodeResponseItem>();
// Store pre-serialized JSON strings for the single-address GET endpoint fast path
const serializedCache = new Map<string, string>();

function getCachedItem(address: string): GeocodeResponseItem | undefined {
  const cached = resultCache.get(address);
  if (cached !== undefined) {
    resultCache.delete(address);
    resultCache.set(address, cached);
  }
  return cached;
}

function getCachedJson(address: string): string | undefined {
  const cached = serializedCache.get(address);
  if (cached !== undefined) {
    serializedCache.delete(address);
    serializedCache.set(address, cached);
  }
  return cached;
}

function setCachedItem(address: string, item: GeocodeResponseItem, serialized?: string): void {
  if (resultCache.has(address)) {
    resultCache.delete(address);
    serializedCache.delete(address);
  } else if (resultCache.size >= MAX_CACHE_ENTRIES) {
    const oldestKey = resultCache.keys().next().value;
    if (oldestKey !== undefined) {
      resultCache.delete(oldestKey);
      serializedCache.delete(oldestKey);
    }
  }
  resultCache.set(address, item);
  serializedCache.set(address, serialized ?? JSON.stringify(item));
}

async function geocodeSingle(address: string): Promise<GeocodeResponseItem> {
  const cached = getCachedItem(address);
  if (cached !== undefined) {
    return cached;
  }

  const result = await normalize(address);
  const item: GeocodeResponseItem = {
    query: address,
    normalized: {
      pref: result.pref,
      city: result.city,
      town: result.town,
      addr: result.addr,
      other: result.other,
      level: result.level,
    },
    geocode: result.point ?? null,
  };

  setCachedItem(address, item);
  return item;
}

function resolvePort(args: string[]): number {
  let rawPort: string | undefined;

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--port' || arg === '-p') {
      rawPort = args[i + 1];
      break;
    }
    if (arg.startsWith('--port=')) {
      rawPort = arg.split('=')[1];
      break;
    }
    if (/^\d+$/.test(arg)) {
      rawPort = arg;
      break;
    }
  }

  const port = Number(rawPort ?? process.env.PORT ?? 3000);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    console.error(`Invalid port "${rawPort}". Must be an integer between 1 and 65535.`);
    process.exit(1);
  }
  return port;
}

const PORT = resolvePort(process.argv.slice(1));

function sendRawJson(res: ServerResponse, statusCode: number, jsonString: string): void {
  res.writeHead(statusCode, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(jsonString);
}

function readRequestBody(req: IncomingMessage, maxBytes: number): Promise<string> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let totalBytes = 0;

    req.on('data', (chunk: Buffer | string) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      totalBytes += buf.length;
      if (totalBytes > maxBytes) {
        req.destroy();
        reject(new Error(`Request body exceeds limit of ${maxBytes} bytes`));
        return;
      }
      chunks.push(buf);
    });

    req.on('end', () => {
      resolve(Buffer.concat(chunks).toString('utf-8'));
    });

    req.on('error', (err) => {
      reject(err);
    });
  });
}

const server = createServer(async (req: IncomingMessage, res: ServerResponse) => {
  if (!req.url) {
    sendRawJson(res, 400, '{"error":"Invalid request URL"}');
    return;
  }

  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);

  // 1. Single address lookup: GET /geocode?address=...
  if (req.method === 'GET' && url.pathname === '/geocode') {
    const address = url.searchParams.get('address')?.trim();

    if (!address) {
      sendRawJson(res, 400, '{"error":"Missing required query parameter: address"}');
      return;
    }

    const cachedJson = getCachedJson(address);
    if (cachedJson !== undefined) {
      sendRawJson(res, 200, cachedJson);
      return;
    }

    try {
      const item = await geocodeSingle(address);
      const jsonPayload = getCachedJson(address) ?? JSON.stringify(item);
      sendRawJson(res, 200, jsonPayload);
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Unknown normalization error';
      sendRawJson(
        res,
        502,
        JSON.stringify({
          error: 'Failed to geocode address',
          details: message,
        })
      );
    }
    return;
  }

  // 2. Batch address lookup: POST /geocode/batch
  if (req.method === 'POST' && url.pathname === '/geocode/batch') {
    let parsedBody: unknown;
    try {
      const rawBody = await readRequestBody(req, MAX_BODY_BYTES);
      parsedBody = JSON.parse(rawBody);
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Invalid JSON payload';
      sendRawJson(res, 400, JSON.stringify({ error: message }));
      return;
    }

    // Accept either { "addresses": ["..."] } or a raw JSON array ["..."]
    const rawList = Array.isArray(parsedBody)
      ? parsedBody
      : typeof parsedBody === 'object' &&
          parsedBody !== null &&
          Array.isArray((parsedBody as { addresses?: unknown }).addresses)
        ? (parsedBody as { addresses: unknown[] }).addresses
        : null;

    if (!rawList) {
      sendRawJson(
        res,
        400,
        '{"error":"Expected JSON array of strings or { \\"addresses\\": [...] }"}'
      );
      return;
    }

    if (rawList.length === 0) {
      sendRawJson(res, 400, '{"error":"Address list cannot be empty"}');
      return;
    }

    if (rawList.length > MAX_BATCH_SIZE) {
      sendRawJson(
        res,
        400,
        JSON.stringify({ error: `Batch size exceeds maximum of ${MAX_BATCH_SIZE} addresses` })
      );
      return;
    }

    const results: (GeocodeResponseItem | BatchErrorItem)[] = new Array(rawList.length);

    // Process concurrently; per-item try/catch prevents one failed fetch from aborting the batch
    await Promise.all(
      rawList.map(async (entry, idx) => {
        if (typeof entry !== 'string' || !entry.trim()) {
          results[idx] = {
            query: String(entry ?? ''),
            error: 'Address must be a non-empty string',
          };
          return;
        }

        const address = entry.trim();
        try {
          results[idx] = await geocodeSingle(address);
        } catch (err) {
          results[idx] = {
            query: address,
            error: err instanceof Error ? err.message : 'Unknown normalization error',
          };
        }
      })
    );

    sendRawJson(
      res,
      200,
      JSON.stringify({
        count: results.length,
        results,
      })
    );
    return;
  }

  sendRawJson(
    res,
    404,
    '{"error":"Not Found. Use GET /geocode?address=... or POST /geocode/batch"}'
  );
});

server.listen(PORT, () => {
  console.log(`Geocoding REST service listening on http://localhost:${PORT}`);
});

