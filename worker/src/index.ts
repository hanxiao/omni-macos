/**
 * The collector of Omni's benchmark (worker/README.md).
 *
 * POST /omni/profiling  -> one run's table and report (204; 400 refused for good; 415, 429, 503)
 * GET  /omni/profiling  -> the table over all runs (JSON), read by Tools/site/build.py --refresh
 *
 * Anyone can send: the app is open source, so nothing in it could prove that a run came from it. What
 * is sent is therefore held to what the app can produce, counted per source and in all, and reaches
 * the site only through a reviewed commit of Tools/site/bench.json. No address, hostname or name is
 * stored, and a time in a request is ignored.
 */

export interface Env {
  DB: D1Database;
  // The full reports, kept REPORT_DAYS and read with wrangler (Tools/bench/fetch-reports.sh). No endpoint
  // reads them back.
  REPORTS: KVNamespace;
  // Requests a minute from one source, before the database is asked anything.
  BURST: { limit(o: { key: string }): Promise<{ success: boolean }> };
  // Salts the hash of a source's address. A secret: with a known salt the hash of an IPv4 address is
  // undone by trying them all. Without it nothing is taken.
  RATE_SALT?: string;
}

// The suite the table is built from, and the only one taken: a run of another one compares with nothing.
const SUITE = "bench-v12";
const MODELS = ["nano", "small"];

// A report is about 250 KB. The uploads of a day in all, times their largest size, times the days they are
// kept, is 944 MB: under the 1 GB the namespace may hold on the free plan, whatever is sent.
const MAX_BODY_BYTES = 512 * 1024;
const REPORT_DAYS = 30;
const PER_DAY = 60;
const PER_SOURCE_PER_DAY = 20;
const MAX_RUNS_READ = 500;

// Every row the app's table can have (BenchTable.swift; worker/test.py compares the two), by group, with its
// unit. A row that is not here is left out: these words are printed on hanxiao.io.
const every = (unit: string, ...tasks: string[]) => Object.fromEntries(tasks.map((t) => [t, unit]));
const ROWS: Record<string, Record<string, string>> = {
  "Indexing": {
    ...every("tokens/s", "Text indexing"),
    ...every("images/s", "Image indexing"),
    ...every("x real time", "Audio indexing", "Video indexing"),
    ...every("ms", "Save one edit"),
  },
  "Queries": every("ms", "Filename query", "Text query", "Text query, encode", "Text query, search", "Identifier query",
    "Filtered query", "Find similar", "Image query", "Audio query", "Video query"),
  "Search under load": every("ms", "Nothing else running", "While indexing every kind", "While rewriting 5,000 files",
    "While deleting 50,000 files", "While removing a folder", "While removing a kind", "While reclaiming space"),
  "Memory": every("MB", "At rest, model and index loaded", "At rest, mapped from files beside it",
    "Peak, indexing every kind while searching", "Peak, deleting and compacting", "What the setting allows"),
  "GPU and Neural Engine (ANE)": {
    ...every("tokens/s", "Text on the GPU", "Text on the ANE"),
    ...every("images/s", "Images on the GPU", "Images on the ANE"),
    ...every("kJ", "Energy for a million tokens, GPU", "Energy for a million tokens, ANE"),
    ...every("ms", "Search while indexing, GPU", "Search while indexing, ANE"),
    ...every("%", "Another app's frames missed, GPU", "Another app's frames missed, ANE"),
  },
  "Mechanisms": {
    ...every("%", "Layers at a time, search p99 saved", "Layers and shaping, search p99 saved",
      "Layers and shaping, indexing throughput lost", "Slices, longest wait of a search saved",
      "Chunk reuse, time to save an edit saved", "Score bound, query time saved", "Idle fold, query time saved"),
    ...every("x", "One-bit scan speedup, 125k rows", "One-bit scan speedup, 250k rows", "One-bit scan speedup, 500k rows",
      "One-bit scan speedup, 1M rows", "One-bit scan speedup, 2M rows"),
  },
  "Conditions": every("%", "Indexing", "Queries", "Search under load", "Memory", "GPU and Neural Engine (ANE)", "Mechanisms",
    "Whole run"),
};
// cpu, gpu, clk, swp: a Conditions row's other-process CPU and GPU (%), slowest clock (% below the run's
// fastest) and swap read back (MB).
const CELLS = ["p50", "p95", "p99", "max", "value", "op", "cpu", "gpu", "clk", "swp"];

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    if (new URL(request.url).pathname !== "/omni/profiling") return answer(404, "not found");
    if (request.method === "GET") return handleGet(request, env, ctx);
    if (request.method === "POST") return handlePost(request, env);
    return answer(405, "method not allowed", { Allow: "GET, POST" });
  },

  /** Midnight UTC: what was counted yesterday is forgotten. */
  async scheduled(_event: ScheduledEvent, env: Env): Promise<void> {
    await env.DB.prepare("DELETE FROM rate_day WHERE day < ?").bind(today()).run();
  },
};

const today = () => Math.floor(Date.now() / 86_400_000);

function answer(status: number, error: string, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify({ error }), {
    status,
    headers: { "Content-Type": "application/json", "X-Content-Type-Options": "nosniff", ...headers },
  });
}

// ---------------------------------------------------------------------------
// POST
// ---------------------------------------------------------------------------

/** One row of the table: group, task, unit, cells. */
interface Row { g: string; t: string; u: string; c: Record<string, number> }

interface Run {
  id: string;
  app: string;
  model: string;
  chip: string;
  hw: string | null;
  os: string;
  year: number | null;
  mem: number;
  vram: number | null;
  cores: number | null;
  diskInternal: number | null;
  diskFS: string | null;
  metrics: number[];
  table: Row[];
  complete: boolean;
  report: string;
}

// The app keeps a report and sends it again after any answer but 204 and 400.
async function handlePost(request: Request, env: Env): Promise<Response> {
  // Another site's page can make its visitors' browsers send only the simple types without asking, and nothing
  // here answers a preflight: no browser posts for somebody else.
  if (!/^application\/json\b/i.test(request.headers.get("Content-Type") ?? "")) return answer(415, "not json");
  if (Number(request.headers.get("Content-Length") ?? 0) > MAX_BODY_BYTES) return answer(400, "payload too large");
  if (!env.RATE_SALT) return answer(503, "not configured");

  const later = () => answer(429, "too many reports, try again later", { "Retry-After": "3600" });
  const source = await sha256(network(request.headers.get("CF-Connecting-IP") ?? "") + env.RATE_SALT);
  if (!(await env.BURST.limit({ key: source })).success) return later();
  if (!(await count(env, source, PER_SOURCE_PER_DAY))) return later();

  const raw = await readUpTo(request, MAX_BODY_BYTES);
  if (raw === null) return answer(400, "payload too large");
  let run: Run;
  try {
    run = checked(parsed(raw));
  } catch (e) {
    if (e instanceof Refused) return answer(400, e.message);
    throw e;   // a fault of this worker's own is a 500, and the app keeps the report
  }
  if (!(await count(env, "all", PER_DAY))) return later();

  // By run: sent again, it takes its own place.
  await env.REPORTS.put(`${SUITE}/${run.id}`, run.report, {
    expirationTtl: REPORT_DAYS * 86_400,
    metadata: {
      at: Date.now(), chip: run.chip, hw: run.hw, mem: run.mem, os: run.os, app: run.app, model: run.model,
      status: run.complete ? "complete" : "partial",
    },
  });
  // A run with a case that failed, or on weights without a name, is for whoever reads the report.
  if (run.complete && MODELS.includes(run.model)) {
    await env.DB.prepare(
      `INSERT OR IGNORE INTO profiling_runs (
         id, created_at, app_version, dataset_ver, model, bench_table,
         chip, hw_model, release_year, macos_version, mem_bytes, vram_bytes, cpu_cores, disk_internal, disk_fs,
         files, scanned, failed, seconds, files_per_sec, tokens, tokens_per_sec, error_rate, peak_vram_delta
       ) VALUES (?,?,?,?,?,?, ?,?,?,?,?,?,?,?,?, ?,?,?,?,?,?,?,?,?)`
    )
      .bind(run.id, Date.now(), run.app, SUITE, run.model, JSON.stringify(run.table),
        run.chip, run.hw, run.year, run.os, run.mem, run.vram, run.cores, run.diskInternal, run.diskFS,
        ...run.metrics)
      .run();
  }
  return new Response(null, { status: 204 });
}

/** The network an address is in: an IPv6 customer has at least a /64 to send from, so that counts as one. */
function network(ip: string): string {
  if (!ip.includes(":")) return ip;
  return [...ip.split("::")[0].split(":"), "0", "0", "0"].slice(0, 4).join(":");
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** One more today from `source`, unless it has had its `limit`: then nothing is written. */
async function count(env: Env, source: string, limit: number): Promise<boolean> {
  const row = await env.DB.prepare(
    `INSERT INTO rate_day (source, day, count) VALUES (?, ?, 1)
     ON CONFLICT (source, day) DO UPDATE SET count = count + 1 WHERE count < ?
     RETURNING count`
  )
    .bind(source, today(), limit)
    .first();
  return row !== null;
}

/** The body as text, or null once it is longer than `max` bytes, whatever its headers said. */
async function readUpTo(request: Request, max: number): Promise<string | null> {
  if (!request.body) return "";
  const reader = request.body.getReader();
  const decoder = new TextDecoder();
  let text = "", bytes = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return text + decoder.decode();
    bytes += value.byteLength;
    if (bytes > max) {
      await reader.cancel();
      return null;
    }
    text += decoder.decode(value, { stream: true });
  }
}

class Refused extends Error {}

function parsed(raw: string): unknown {
  try {
    return JSON.parse(raw);
  } catch {
    throw new Refused("invalid json");
  }
}

/** What is stored, field by field, from what was sent. Throws Refused with what was wrong. */
function checked(b: any): Run {
  const need = (ok: boolean, what: string) => { if (!ok) throw new Refused(what); };
  const text = (x: unknown, form: RegExp, what: string): string => {
    need(typeof x === "string" && form.test(x), `${what} invalid`);
    return x as string;
  };
  const number = (x: unknown, lo: number, hi: number, what: string): number => {
    need(typeof x === "number" && x >= lo && x <= hi, `${what} out of range`);
    return x as number;
  };
  const maybe = <T>(x: unknown, read: () => T): T | null => (x === null || x === undefined ? null : read());
  const object = (x: unknown, what: string): any => {
    need(typeof x === "object" && x !== null && !Array.isArray(x), `${what} missing`);
    return x;
  };

  object(b, "report");
  need(b.datasetVersion === SUITE, "unsupported datasetVersion");
  const h = object(b.hardware, "hardware"), m = object(b.metrics, "metrics");
  const id = text(b.runId, /^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$/, "runId");
  need(b.status === "complete" || b.status === "partial", "status invalid");

  need(Array.isArray(b.table) && b.table.length > 0 && b.table.length <= 96, "table invalid");
  const table: Row[] = [], seen = new Set<string>();
  for (const r of b.table) {
    object(r, "table row");
    need(typeof r.g === "string" && typeof r.t === "string", "table row text invalid");
    const units = Object.hasOwn(ROWS, r.g) ? ROWS[r.g] : {};
    if (!Object.hasOwn(units, r.t)) continue;
    need(!seen.has(`${r.g}/${r.t}`), "table row duplicated");
    seen.add(`${r.g}/${r.t}`);
    const c: Record<string, number> = {};
    for (const [k, v] of Object.entries(object(r.c, "table cells"))) {
      need(CELLS.includes(k), "table cell invalid");
      c[k] = Math.round(number(v, -1e9, 1e9, "table cell") * 100) / 100;
    }
    need(Object.keys(c).length > 0, "table cells empty");
    table.push({ g: r.g, t: r.t, u: units[r.t], c });
  }
  need(table.length > 0, "table invalid");

  // Shown in a terminal by whoever fetches it, so nothing that moves a cursor.
  const report = text(b.report, /^[^\u0000-\u0008\u000b-\u001f\u007f-\u009f]+$/, "report");
  need(report.includes(`\nexport.suite=${SUITE}\n`) && report.includes(`\nrun.id=${id}\n`), "report invalid");

  const files = 200_000, big = 1e15;
  return {
    id, table, report,
    complete: b.status === "complete",
    app: text(b.appVersion, /^\d{1,3}(\.\d{1,3}){1,3}$/, "appVersion"),
    model: text(b.model, /^[a-z]{1,12}$/, "model"),
    chip: text(h.chip, /^Apple [A-Z]\d{1,2}( [A-Z][a-z]{1,9})?$/, "chip"),
    hw: maybe(h.hwModel, () => text(h.hwModel, /^[A-Za-z]{3,12}\d{1,2},\d{1,2}$/, "hwModel")),
    os: text(h.macosVersion, /^\d{1,2}(\.\d{1,3}){1,2}$/, "macosVersion"),
    year: maybe(h.releaseYear, () => Math.trunc(number(h.releaseYear, 2020, 2100, "releaseYear"))),
    mem: Math.trunc(number(h.memoryBytes, 2 ** 32, 2 ** 42, "memoryBytes")),
    vram: maybe(h.vramBytes, () => Math.trunc(number(h.vramBytes, 0, 2 ** 42, "vramBytes"))),
    cores: maybe(h.cpuCores, () => Math.trunc(number(h.cpuCores, 1, 1024, "cpuCores"))),
    diskInternal: maybe(h.diskInternal, () => (h.diskInternal ? 1 : 0)),
    diskFS: maybe(h.diskFileSystem, () => text(h.diskFileSystem, /^[A-Za-z0-9_+-]{1,16}$/, "diskFileSystem")),
    metrics: [
      Math.trunc(number(m.files, 0, files, "files")),
      Math.trunc(number(m.scanned, 0, files, "scanned")),
      Math.trunc(number(m.failed, 0, files, "failed")),
      number(m.seconds, 0, 86_400, "seconds"),
      number(m.filesPerSec, 0, 1e9, "filesPerSec"),
      Math.trunc(number(m.tokens, 0, big, "tokens")),
      number(m.tokensPerSec, 0, 1e9, "tokensPerSec"),
      number(m.errorRate, 0, 1, "errorRate"),
      Math.trunc(number(m.peakVramDeltaBytes, 0, big, "peakVramDeltaBytes")),
    ],
  };
}

// ---------------------------------------------------------------------------
// GET
// ---------------------------------------------------------------------------

/** The table, from Cloudflare's cache for two minutes: asking again and again costs the database nothing. */
async function handleGet(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const key = new Request(new URL("/omni/profiling", request.url).toString());
  const kept = await caches.default.match(key);
  if (kept) return kept;
  const response = new Response(JSON.stringify({ updatedAt: Date.now(), bench: await aggregate(env) }), {
    headers: {
      "Content-Type": "application/json",
      "X-Content-Type-Options": "nosniff",
      "Cache-Control": "public, max-age=120",
    },
  });
  ctx.waitUntil(caches.default.put(key, response.clone()));
  return response;
}

interface RunRow {
  chip: string;
  model: string;
  release_year: number | null;
  mem_bytes: number | null;
  vram_bytes: number | null;
  cpu_cores: number | null;
  app_version: string | null;
  macos_version: string | null;
  bench_table: string;
}

/**
 * One column per (chip, model): every cell is the median over that machine's runs. Rows keep the
 * order of the newest run's table, then any row only older runs had. Machines are ordered by text
 * indexing throughput, fastest first.
 */
async function aggregate(env: Env) {
  const { results: runs } = await env.DB.prepare(
    `SELECT chip, model, release_year, mem_bytes, vram_bytes, cpu_cores, app_version, macos_version, bench_table
       FROM profiling_runs
      WHERE dataset_ver = ? AND bench_table IS NOT NULL AND model IN (${MODELS.map(() => "?").join(",")})
      ORDER BY created_at DESC LIMIT ?`
  )
    .bind(SUITE, ...MODELS, MAX_RUNS_READ)
    .all<RunRow>();

  const rows: { g: string; t: string; u: string; kind: "latency" | "value" | "conditions" }[] = [];
  const rowSeen = new Set<string>();
  const machines = new Map<string, { meta: RunRow[]; cells: Map<string, Map<string, number[]>> }>();
  for (const r of runs) {
    const key = `${r.chip}/${r.model}`;
    let m = machines.get(key);
    if (!m) machines.set(key, (m = { meta: [], cells: new Map() }));
    m.meta.push(r);
    for (const row of JSON.parse(r.bench_table) as Row[]) {
      const id = `${row.g}/${row.t}`;
      if (!rowSeen.has(id)) {
        rowSeen.add(id);
        const kind = row.g === "Conditions" ? "conditions" : "value" in row.c ? "value" : "latency";
        rows.push({ g: row.g, t: row.t, u: row.u, kind });
      }
      let cell = m.cells.get(id);
      if (!cell) m.cells.set(id, (cell = new Map()));
      for (const [k, v] of Object.entries(row.c)) {
        const list = cell.get(k);
        if (list) list.push(v);
        else cell.set(k, [v]);
      }
    }
  }

  const newest = <T>(xs: (T | null)[]): T | null => xs.find((x) => x !== null) ?? null;
  const versions = (xs: (string | null)[]) => [...new Set(xs.filter((x) => x !== null))].sort((a, b) => compareVersions(b, a));
  const out = [...machines.values()].map(({ meta, cells }) => ({
    chip: meta[0].chip,
    model: meta[0].model,
    releaseYear: newest(meta.map((r) => r.release_year)),
    memoryBytes: newest(meta.map((r) => r.mem_bytes)),
    vramBytes: newest(meta.map((r) => r.vram_bytes)),
    cpuCores: newest(meta.map((r) => r.cpu_cores)),
    runs: meta.length,
    appVersions: versions(meta.map((r) => r.app_version)),
    macosVersions: [...new Set(meta.map((r) => r.macos_version))],
    cells: Object.fromEntries([...cells].map(([id, cell]) =>
      [id, Object.fromEntries([...cell].map(([k, list]) => [k, Math.round(median(list) * 100) / 100]))])) as Record<string, Record<string, number>>,
  }));
  const speed = (x: (typeof out)[number]) => x.cells["Indexing/Text indexing"]?.value ?? 0;
  out.sort((a, b) => speed(b) - speed(a));
  return { datasetVersion: SUITE, runs: runs.length, latestVersion: versions(runs.map((r) => r.app_version))[0] ?? null, rows, machines: out };
}

function median(xs: number[]): number {
  const s = [...xs].sort((a, b) => a - b), mid = Math.floor(s.length / 2);
  return s.length % 2 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}

/** Dotted versions by number: "0.1.29" after "0.1.9". */
function compareVersions(a: string, b: string): number {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) - (y[i] ?? 0);
  return 0;
}
