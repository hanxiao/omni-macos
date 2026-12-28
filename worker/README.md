# omni-profiling worker

Cloudflare Worker (TypeScript, no framework) on D1 and KV: the collector of Omni's benchmark at
`hanxiao.io/omni/profiling`. The app sends a run when its owner shares it; `Tools/site/build.py --refresh`
reads the table.

## Endpoints

- `POST /omni/profiling`: one run of the current suite (`SUITE` in `src/index.ts`; older ones are refused) as JSON, at most
  512 KB: `runId`, `appVersion`, `datasetVersion`, `model`, `status` (`complete` or `partial`), `hardware`, `metrics`, `table`
  (rows of `{g, t, u, c}`) and `report`, the run's whole text. `204` when it is stored, `400` for what will never be taken;
  after `415`, `429`, `503` or no answer the app keeps the report and tries again. A run is stored once by its `runId`. The
  report goes to KV for 30 days. The table joins the public one when the run is complete and its model is `nano` or `small`.
- `GET /omni/profiling`: `updatedAt` and `bench`, one column per chip and model, each cell the median of its runs. Cached for
  two minutes at Cloudflare's edge.

## What it is held against

Anyone can send a run: the app is open source, so nothing in it could prove where one came from. So:

- Every field has a form or a range, and what is stored is built from those fields alone. A table row that the app does not have
  (`ROWS`) is left out: its words would be printed on the site. A new row in `BenchTable.swift` is a new row there.
- One source (an IPv4 address or an IPv6 /64) may send 10 requests a minute and 20 a day, and everybody together 60 a day, so the
  reports kept can never fill the namespace.
- No browser posts for somebody else: only `application/json` is taken, and no preflight is answered.
- `workers.dev` and preview addresses are off. The route is the only way in.
- NOTHING IS PUBLISHED UNREAD. A deploy takes the table that is committed (`Tools/site/bench.json`). `--refresh` names the Macs
  with new runs; look at the diff, and at the report of a run that is not one of ours. A run that is wrong goes with
  `wrangler d1 execute omni-profiling --remote --command "DELETE FROM profiling_runs WHERE id = '<runId>'"`.

`python3 -I worker/test.py` tries all of this on a local copy, and compares the rows with the app's. About 15 seconds.

## Full reports

No endpoint reads a report back. `Tools/bench/fetch-reports.sh [dir]` lists and downloads them all with
`wrangler`, by the login of whoever owns the account.

## Privacy

No address, hostname or name is stored. A report holds the hardware, the running conditions and the measurements, with any path
in it taken out by the app before it is sent. To count, the worker stores a SHA-256 of the sending network and a secret salt, by
day, and deletes it at the next midnight UTC. The salt must be set, or nothing is taken; nobody needs to know it:

```
openssl rand -hex 32 | wrangler secret put RATE_SALT
```

## Prerequisites

A Cloudflare account with Workers and D1 enabled, plus `wrangler` installed (`npm i -g wrangler`)
and authenticated (`wrangler login`).

## Deploy

1. Create the D1 database:

   ```
   wrangler d1 create omni-profiling
   ```

2. Copy the printed `database_id` into `wrangler.toml` (replace `REPLACE_WITH_DATABASE_ID_FROM_WRANGLER_D1_CREATE`).

   And the KV namespace of the full reports (`wrangler kv namespace create omni-bench-reports`), its `id`
   into `wrangler.toml` the same way.

3. Apply the schema to the remote database:

   ```
   wrangler d1 execute omni-profiling --remote --file schema.sql
   ```

4. Deploy the worker:

   ```
   wrangler deploy
   ```

5. The route is in `wrangler.toml`, for the exact address and without a `*`; set your own `zone_id`.

## Migrations

An existing database takes the files in `migrations/` in order (`schema.sql` is the full schema for
a new one):

```
wrangler d1 execute omni-profiling --remote --file migrations/0001_bench_v4.sql
wrangler d1 execute omni-profiling --remote --file migrations/0002_rate_day.sql
wrangler d1 execute omni-profiling --remote --file migrations/0003_drop_rate.sql
```

## Local development

```
wrangler dev --var RATE_SALT:anything
# apply schema to the local D1 instance:
wrangler d1 execute omni-profiling --local --file schema.sql
```
