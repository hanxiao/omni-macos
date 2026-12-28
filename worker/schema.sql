-- One row per complete run of the benchmark. No address, hostname or name is stored.
-- Rows of profiling-v1, profiling-v2 and bench-v4 to v10 are from before bench-v12 and are not read.

CREATE TABLE IF NOT EXISTS profiling_runs (
  id              TEXT PRIMARY KEY,      -- runId (uuid v4), used for dedup via INSERT OR IGNORE
  created_at      INTEGER NOT NULL,      -- server-set epoch ms (worker runtime clock; client time ignored)
  app_version     TEXT,
  dataset_ver     TEXT NOT NULL,         -- the dataset the run used (bench-v12)
  -- hardware
  chip            TEXT,
  hw_model        TEXT,
  release_year    INTEGER,               -- nullable
  macos_version   TEXT,
  mem_bytes       INTEGER,
  vram_bytes      INTEGER,               -- nullable
  cpu_cores       INTEGER,
  disk_internal   INTEGER,               -- 0/1 or NULL (stored as bool)
  disk_fs         TEXT,                  -- nullable
  -- metrics
  files           INTEGER,
  scanned         INTEGER,
  failed          INTEGER,
  seconds         REAL,
  files_per_sec   REAL,
  tokens          INTEGER,
  tokens_per_sec  REAL,
  error_rate      REAL,
  peak_vram_delta INTEGER,
  -- bench-v4.. (the table benchmark) only
  model           TEXT,                  -- embedding model the run used: nano | small
  bench_table     TEXT                   -- JSON [{g, t, u, c: {p50, p95, p99, max, value, op}}]
);

CREATE INDEX IF NOT EXISTS idx_profiling_chip       ON profiling_runs (chip);
CREATE INDEX IF NOT EXISTS idx_profiling_created_at ON profiling_runs (created_at);
CREATE INDEX IF NOT EXISTS idx_profiling_dataset    ON profiling_runs (dataset_ver, created_at);

-- Uploads counted by source and by day, forgotten the next (the worker's cron). No address is stored.
CREATE TABLE IF NOT EXISTS rate_day (
  source TEXT NOT NULL,              -- SHA-256 of the sending network and RATE_SALT; `all` for everybody's
  day    INTEGER NOT NULL,           -- floor(epoch_ms / 86400000)
  count  INTEGER NOT NULL,
  PRIMARY KEY (source, day)
);
